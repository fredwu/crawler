defmodule Crawler.Export.Filesystem do
  @moduledoc false
  # Bounded, exclusive filesystem staging under an isolated directory.
  #
  # The caller supplies an existing, user-owned root directory without group/other
  # write access. Read access, such as mode 0755, is allowed. Every ancestor must
  # be a real directory owned by the current user or root. Shared writable
  # ancestors require the sticky bit. The caller must ensure no ACL grants extra
  # write access to parents or inherited access to private stage and claim
  # directories. This isolated-ownership policy excludes hostile concurrent local
  # modification; pathname checks do not provide directory-handle or no-follow
  # guarantees.
  #
  # `spawn_acquisition/4` claims a fresh managed destination across OS VMs. Keep
  # the reported receipt privately for `recover/1` after the entire owning VM has
  # stopped. Recovery is an explicit capability operation, never a PID/age-based
  # takeover. It only cleans up; it cannot resume writing. Unknown, incomplete, or
  # changed ownership records fail closed and can require manual inspection.
  #
  # `reserve/4` reserves bytes and a file slot before a producer materializes
  # data. `write/3` consumes that reservation exactly once. `stage/6` reserves and
  # writes in one deadline-bounded call and reports the result to the acquiring
  # owner before it replies, so completion reaches the owner even if the caller is
  # gone. `link/6` stages an archive file as a hard link to an already staged file
  # whose identity, size, and SHA-256 digest are unchanged, and falls back to a
  # copy when the filesystem refuses the link. `discard/3` removes a staged,
  # unpublished file and refunds its budget. Original sources, metadata, and
  # archive files all count against the disk budget. Reservations are not
  # filesystem preallocation; IO failures (including ENOSPC) remain explicit
  # errors. Journal bytes have their own fixed bound. A failed write poisons
  # publication until the owner aborts.
  #
  # The current user ID is cached once per VM and recorded in the receipt; writes
  # and preparation reuse it.
  #
  # `prepare/2` seals reservations and writes, validates paths, and journals
  # rename intent in the filesystem worker. Run preparation outside Store. The
  # returned opaque immutable handle captures the selected owner, paths,
  # identities, and a single-use atomic gate. `:owner` defaults to the acquiring
  # process. IO workers may call `abort/1` to abandon staging; only the selected
  # owner may promote or cancel a prepared handle. These handles are capabilities
  # within a trusted VM. `prepared_for?/2` checks the exact recovery receipt and
  # an unused sealed gate locally in that owner, without IO or changing the gate.
  # It does not validate current paths; promotion still performs the fixed final
  # path checks.
  #
  # `promote/1` executes in that selected owner, with no filesystem-worker call.
  # Its fixed raw identity checks and direct OTP `:prim_file.rename/2` do not
  # queue work in the file server. Store must call it inside the authoritative
  # commit callback that checks revocation and transitions to ready. `cancel/1`
  # locally closes a prepared handle without IO; the owner then calls
  # `terminate_owned/3`. No process other than the selected owner can use a
  # prepared handle, including after owner death. An OS rename syscall already
  # issued cannot be cancelled. Owner death during that syscall leaves bounded
  # recovery state instead of racing cleanup against the syscall. Recovery after
  # VM termination resolves placement; a `:promoted` recovery result never
  # establishes Store readiness.
  #
  # Completed managed claims remain outside the archive and prevent both managed
  # overwrite and standalone intrusion, including nested roots. The private claim
  # registry uses native filesystem names so aliases on case-insensitive and
  # Unicode-normalizing filesystems contend on the same directory entry. The empty
  # registry stays in place to avoid races removing a registry used by another VM.
  #
  # `acquire_file/3` claims one standalone file, so its receipt can be retained
  # before publication. It uses the same claim, exclusive staging, budgets, and
  # cleanup for atomic standalone file replacement, and its promotion is a
  # per-file result, never archive readiness. Caller-supplied artifact paths must
  # already exclude credentials; generated staging and recovery IDs are random.
  # This module accepts no URL identity.
  #
  # The guarantees cover process/VM failure, not power-loss durability, so no
  # write is fsynced. Exclusive creates, journaled identities, and generated
  # staging names provide the process/VM-failure atomicity. Cleanup never
  # recursively scans a root: it reads at most the bounded journal and visits
  # recorded entries. A crash before an entry is journaled can leave a private
  # orphan; the claim stays locked rather than deleting an unidentified file.

  use GenServer

  alias Crawler.Export.Filesystem.Gate
  alias Crawler.Export.Filesystem.Journal
  alias Crawler.Export.Filesystem.Policy
  alias Crawler.Export.Filesystem.Registry

  # One bounded read while a staged file is verified or copied.
  @verify_bytes 65_536
  @uid_cache_key {__MODULE__, :current_uid}
  @opaque prepared ::
            {:crawler_filesystem_prepared,
             (:promote | :cancel | {:identity, term()} -> :ok | {:error, term()} | boolean())}

  @doc """
  Spawns one dormant managed-filesystem actor, monitored by the calling owner.

  Record its PID, monitor, and nonce before sending
  `{:crawler_filesystem_activate, nonce, self()}`. No filesystem IO occurs before
  that activation. The actor reports its actual setup result directly to the owner
  as `{:crawler_filesystem_acquired, nonce, actor_pid, result}`. On success, the
  same actor serves the existing filesystem API. Other owners are refused.

  Owner death before activation stops the dormant actor without IO. Owner death
  during setup cannot interrupt an IO operation already issued. On retirement,
  retain actor custody until verified DOWN; partial unknown claims remain fail closed.
  No deadline option is accepted; the owner controls activation and retirement.
  """
  @spec spawn_acquisition(binary(), binary(), reference(), keyword()) ::
          {:ok, pid(), reference()} | {:error, term()}
  def spawn_acquisition(root, destination, nonce, opts \\ []) do
    with true <- is_reference(nonce) or {:error, :invalid_nonce},
         :ok <- Policy.name(destination),
         {:ok, owner, limits} <- Policy.options(opts),
         true <- owner == self() or {:error, :not_owner} do
      {pid, monitor} =
        :proc_lib.spawn_opt(
          fn -> acquisition(owner, root, destination, nonce, limits) end,
          [:monitor]
        )

      {:ok, pid, monitor}
    end
  end

  @doc "Claims one standalone file before staging, so its recovery receipt can be retained."
  def acquire_file(root, path, opts \\ []) do
    with :ok <- Policy.relative(path) do
      start_standalone(root, hd(Path.split(path)), path, opts)
    end
  end

  @doc "Reserves a file path and its maximum byte count before producing its contents."
  def reserve(owner, area, path, bytes), do: call(owner, {:reserve, area, path, bytes})

  @doc "Writes one binary to its reserved exclusive file."
  def write(owner, ticket, bytes), do: call(owner, {:write, ticket, bytes})

  @doc """
  Reserves and writes one staged file within `timeout` milliseconds.

  The actor sends `{:crawler_filesystem_staged, actor, operation, result}` to its
  acquiring owner before it replies. A timed-out caller does not cancel queued work.
  """
  def stage(filesystem, operation, area, path, bytes, timeout),
    do: bounded_call(filesystem, {:stage, operation, area, path, bytes}, timeout)

  @doc false
  def stage_digested(filesystem, operation, area, path, bytes, digest, timeout)
      when is_binary(bytes) and is_binary(digest) and byte_size(digest) == 32 do
    bounded_call(filesystem, {:stage, operation, area, path, {:digested, bytes, digest}}, timeout)
  end

  @doc """
  Stages `to` as a hard link to the staged `from` file, or as a copy when linking fails.

  `from` is `{area, path}` of a file this actor wrote; its identity, size, and
  digest must be unchanged.
  The owner notice and timeout behave as in `stage/6`.
  """
  def link(filesystem, operation, from, to, bytes, timeout),
    do: bounded_call(filesystem, {:link, operation, from, to, bytes}, timeout)

  @doc "Removes one staged file that will not be published and refunds its budget."
  def discard(filesystem, area, path), do: GenServer.cast(filesystem, {:discard, area, path})

  @doc "Seals and validates staging outside the commit owner. No writes are accepted afterward."
  @spec prepare(pid(), timeout()) :: {:ok, prepared()} | {:error, term()}
  def prepare(filesystem, timeout \\ :infinity), do: bounded_call(filesystem, :prepare, timeout)

  @doc """
  Checks whether a sealed, unused handle belongs to this owner and exact recovery receipt.

  Returns false for a closed handle or another owner or receipt. This local query
  does no IO, makes no actor request, and does not change the gate. It does not
  authenticate arbitrary caller-built functions within the trusted VM.
  """
  @spec prepared_for?(term(), term()) :: boolean()
  def prepared_for?(prepared, recovery_receipt),
    do: Gate.prepared_for?(prepared, recovery_receipt)

  @doc "Whether `term` has the shape of a prepared handle. It does not check ownership."
  @spec prepared?(term()) :: boolean()
  def prepared?(term), do: Gate.prepared?(term)

  @doc "Executes only the fixed final checks and rename locally in the selected owner."
  @spec promote(prepared()) :: :ok | {:error, term()}
  def promote(prepared), do: Gate.promote(prepared)

  @doc "Closes a prepared handle locally in the selected owner, without filesystem IO."
  @spec cancel(prepared()) :: :ok | {:error, term()}
  def cancel(prepared), do: Gate.cancel(prepared)

  @doc "Cancels and cleans staging in an IO worker. Never removes a promoted destination."
  def abort(filesystem), do: call(filesystem, :abort)

  @doc false
  def terminate_owned(filesystem, operation, nonce)
      when is_pid(filesystem) and operation in [:finish, :abort] and is_reference(nonce) do
    send(filesystem, {:crawler_filesystem_terminate, self(), nonce, operation})
    :ok
  end

  @doc "Cleans a stopped VM's staging using its exact private recovery receipt."
  def recover(
        %{
          root: _,
          root_id: _,
          destination: _,
          mode: _,
          id: _,
          claim: _,
          claim_id: _,
          stage: _,
          stage_id: _,
          header: _,
          header_id: _,
          journal_id: _,
          limits: %{max_entries: _, max_journal_bytes: _}
        } = receipt
      ) do
    with {:ok, uid} <- current_uid(), do: recover(receipt, uid)
  end

  def recover(_), do: {:error, :invalid_receipt}

  @doc """
  `File.lstat/1` without the file server. Every write checks each ancestor of the
  root, and one process would run those checks for all exports in turn.
  """
  def lstat(path), do: Policy.lstat(path)

  defp recover(receipt, uid) do
    with :ok <- validate_receipt(receipt, uid),
         {:ok, entries} <- Journal.read(receipt) do
      Journal.cleanup(receipt, entries)
    end
  end

  defp start_standalone(root, destination, file_path, opts) do
    with :ok <- Policy.name(destination),
         {:ok, owner, limits} <- Policy.options(opts) do
      case GenServer.start(__MODULE__, {owner, root, destination, file_path, limits}) do
        {:ok, pid} -> {:ok, pid, call(pid, :receipt)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp call(owner, message), do: GenServer.call(owner, message, :infinity)

  defp bounded_call(owner, message, timeout) do
    GenServer.call(owner, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {reason, _} -> {:error, {:filesystem_down, down_reason(reason)}}
  end

  defp down_reason(reason) when reason in [:normal, :shutdown, :killed, :noproc], do: reason
  defp down_reason(_reason), do: :failed

  @impl true
  def init({owner, root, destination, file_path, limits}) do
    case setup(root, destination, :standalone, file_path, limits) do
      {:ok, receipt, journal} ->
        {:ok, initial_state(owner, Process.monitor(owner), receipt, journal)}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp initial_state(owner, monitor, receipt, journal) do
    %{
      owner: owner,
      monitor: monitor,
      receipt: receipt,
      journal: journal,
      tickets: %{},
      # Each path that was reserved, with the file that it has if it is staged.
      paths: %{},
      bytes: 0,
      metadata_bytes: 0,
      files: 0,
      poisoned: false,
      gate: Gate.new(),
      sealed: false
    }
  end

  defp acquisition(owner, root, destination, nonce, limits) do
    [_parent | ancestors] = Process.get(:"$ancestors")
    # enter_loop must retain this owner PID if its registered name is replaced.
    Process.put(:"$ancestors", [owner | ancestors])
    monitor = Process.monitor(owner)
    await_activation(owner, monitor, root, destination, nonce, limits)
  end

  defp await_activation(owner, monitor, root, destination, nonce, limits) do
    receive do
      {:crawler_filesystem_activate, ^nonce, ^owner} ->
        activate_owner(owner, monitor, root, destination, nonce, limits)

      {:crawler_filesystem_activate, _, _} ->
        await_activation(owner, monitor, root, destination, nonce, limits)

      {:DOWN, ^monitor, :process, ^owner, _} ->
        :ok
    end
  end

  defp activate_owner(owner, monitor, root, destination, nonce, limits) do
    if Process.alive?(owner) do
      case setup_classified(root, destination, :managed, nil, limits) do
        {:ok, receipt, journal} ->
          state = initial_state(owner, monitor, receipt, journal)
          send(owner, {:crawler_filesystem_acquired, nonce, self(), {:ok, receipt}})
          :gen_server.enter_loop(__MODULE__, [], state)

        {:error, ownership, reason} ->
          send(owner, {:crawler_filesystem_acquired, nonce, self(), {:error, ownership, reason}})
      end
    end
  end

  @impl true
  def handle_call(:receipt, _from, state), do: {:reply, state.receipt, state}

  def handle_call({:reserve, area, path, bytes}, _from, state) do
    {reply, state} = reservation(state, area, path, bytes)
    {:reply, reply, state}
  end

  def handle_call({:write, ticket, bytes}, _from, state) do
    {reply, state} = write_reserved(state, ticket, bytes, nil)
    {:reply, reply, state}
  end

  def handle_call({:stage, operation, area, path, payload}, _from, state) do
    {bytes, digest} = unpack_stage_payload(payload)

    {reply, state} =
      with {{:ok, ticket}, state} <- reservation(state, area, path, byte_size_or(bytes)),
           {:ok, state} <- written(write_reserved(state, ticket, bytes, digest), ticket),
           do: {{:ok, ticket}, state}

    notify(state, operation, reply)
    {:reply, reply, state}
  end

  def handle_call({:link, operation, {from_area, from_path}, {area, path}, bytes}, _from, state) do
    {reply, state} =
      with {{:ok, source}, state} <- staged_file(state, from_area, from_path, bytes),
           {{:ok, ticket}, state} <- reservation(state, area, path, bytes),
           {:ok, state} <- written(link_reserved(state, ticket, source), ticket),
           do: {{:ok, ticket}, state}

    notify(state, operation, reply)
    {:reply, reply, state}
  end

  def handle_call(:prepare, _from, state) do
    case prepare_state(state) do
      {:ok, handle, journal} ->
        {:reply, {:ok, handle}, %{state | sealed: true, journal: Journal.close(journal)}}

      {:error, reason, journal} ->
        if not state.sealed, do: Gate.mark_failed(state.gate)
        {:reply, {:error, reason}, %{state | poisoned: true, journal: journal}}
    end
  end

  def handle_call(:abort, _from, state) do
    with :ok <- Gate.close(state.gate) do
      state = %{state | journal: Journal.close(state.journal)}
      {:stop, :normal, recover(state.receipt, state.receipt.uid), state}
    else
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_cast({:discard, area, path}, state) do
    {:noreply, discard_staged(state, area, path)}
  end

  @impl true
  def handle_info(
        {:crawler_filesystem_terminate, owner, nonce, operation},
        %{owner: owner} = state
      )
      when is_reference(nonce) and operation in [:finish, :abort] do
    {result, state} = owned_cleanup(state, operation)
    send(owner, {:crawler_filesystem_terminal, self(), nonce, operation, result})
    {:stop, :normal, state}
  end

  def handle_info({:crawler_filesystem_terminate, _, _, _}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state) do
    state = %{state | journal: Journal.close(state.journal)}

    case Gate.close(state.gate) do
      :ok -> recover(state.receipt, state.receipt.uid)
      {:error, :promotion_in_progress} -> :ok
    end

    {:stop, :normal, state}
  end

  def handle_info({:crawler_filesystem_activate, _, _}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Journal.close(state.journal)
    :ok
  end

  defp unpack_stage_payload({:digested, bytes, digest}), do: {bytes, digest}
  defp unpack_stage_payload(bytes), do: {bytes, nil}

  defp prepare_state(state) do
    with :ok <- writable(state),
         true <- map_size(state.tickets) == 0 or {:error, :pending_reservations},
         :ok <- validate_receipt(state.receipt, state.receipt.uid),
         {:ok, entries} <- Journal.read(state.receipt),
         {:ok, paths, journal} <- prepare_destination(state.receipt, state.journal, entries),
         true <- Process.alive?(state.owner) or {:error, :owner_down, journal} do
      Gate.seal(state.gate)
      {:ok, Gate.prepared(state, paths), journal}
    else
      {:error, reason, journal} -> {:error, reason, journal}
      {:error, reason} -> {:error, reason, state.journal}
    end
  end

  defp owned_cleanup(state, operation) do
    allowed =
      if operation == :abort,
        do: Gate.close(state.gate),
        else: if(Gate.terminal?(state.gate), do: :ok, else: {:error, :not_terminal})

    state = %{state | journal: Journal.close(state.journal)}

    result =
      with :ok <- allowed,
           {:ok, outcome} when outcome in [:promoted, :aborted] <-
             recover(state.receipt, state.receipt.uid) do
        {:ok, outcome}
      else
        _ -> {:error, :cleanup_failed}
      end

    {result, state}
  catch
    _, _ -> {{:error, :cleanup_failed}, state}
  end

  defp prepare_destination(%{mode: :managed} = receipt, journal, _entries) do
    source = Policy.area_path(receipt, :archive)
    target = Policy.destination(receipt)

    with :ok <- validate_area(receipt, :archive),
         :ok <- Policy.missing(target),
         :ok <- Journal.check_room(journal),
         {:ok, journal} <- Journal.append(journal, {:promoting, :archive}) do
      {:ok, {source, receipt.area_ids.archive, target, :missing, []}, journal}
    end
  end

  defp prepare_destination(%{mode: :standalone, file_path: path} = receipt, journal, entries) do
    archive = Policy.area_path(receipt, :archive)
    source = Path.join(archive, path)
    target = Path.join(receipt.root, path)
    dir_parts = Enum.drop(Path.split(path), -1)

    with :ok <- validate_area(receipt, :archive),
         :ok <- Journal.source_identity(receipt, path, entries),
         {:ok, journal} <- parents(receipt, journal, :root, dir_parts),
         :ok <- Registry.path_unowned(receipt, :root, target),
         :ok <- Policy.regular_or_missing(target),
         {:ok, source_parents} <- Policy.directory_boundaries(archive, dir_parts),
         {:ok, target_parents} <- Policy.directory_boundaries(receipt.root, dir_parts),
         {:ok, source_id} <- Policy.raw_identity(source),
         {:ok, target_id} <- Policy.expected_target(target),
         :ok <- Journal.check_room(journal),
         {:ok, journal} <- Journal.append(journal, {:promoting, path}) do
      extra = [{archive, receipt.area_ids.archive}] ++ source_parents ++ target_parents
      {:ok, {source, source_id, target, target_id, extra}, journal}
    end
  end

  defp writable(%{sealed: true}), do: {:error, :sealed}
  defp writable(%{poisoned: true}), do: {:error, :failed}
  defp writable(_), do: :ok

  defp reservation(state, area, path, bytes) do
    limits = state.receipt.limits

    result =
      with :ok <- writable(state),
           true <- area in Policy.areas() or {:error, :invalid_area},
           :ok <- Policy.relative(path),
           true <- (is_integer(bytes) and bytes >= 0) or {:error, :invalid_size},
           true <- bytes <= limits.max_file_bytes or {:error, :file_limit},
           true <- state.bytes + bytes <= limits.max_bytes or {:error, :byte_limit},
           true <- state.files < limits.max_files or {:error, :file_count_limit},
           true <-
             area != :metadata or state.metadata_bytes + bytes <= limits.max_metadata_bytes or
               {:error, :metadata_limit},
           false <- is_map_key(state.paths, {area, path}) do
        :ok
      else
        true -> {:error, :eexist}
        error -> error
      end

    apply_reservation(state, result, area, path, bytes)
  end

  defp apply_reservation(state, :ok, area, path, bytes) do
    ticket = make_ref()

    state = %{
      state
      | tickets: Map.put(state.tickets, ticket, {area, path, bytes}),
        paths: Map.put(state.paths, {area, path}, :reserved),
        files: state.files + 1,
        bytes: state.bytes + bytes,
        metadata_bytes: state.metadata_bytes + if(area == :metadata, do: bytes, else: 0)
    }

    {{:ok, ticket}, state}
  end

  defp apply_reservation(state, error, _area, _path, _bytes), do: {error, state}

  defp write_reserved(state, ticket, bytes, precomputed_digest) do
    case Map.pop(state.tickets, ticket) do
      {nil, _} ->
        {{:error, :invalid_reservation}, state}

      {{area, path, size}, tickets} ->
        perform_write(%{state | tickets: tickets}, area, path, size, bytes, precomputed_digest)
    end
  end

  defp perform_write(state, area, path, size, bytes, precomputed_digest) do
    result =
      with :ok <- writable(state),
           true <- (is_binary(bytes) and byte_size(bytes) == size) or {:error, :reservation_size},
           :ok <- write_boundaries(state.receipt, area),
           {:ok, journal} <-
             parents(state.receipt, state.journal, area, Enum.drop(Path.split(path), -1)) do
        create_file(state.receipt, journal, area, path, bytes)
      end

    case result do
      {:ok, id, journal} ->
        digest = write_digest(state.receipt, area, bytes, precomputed_digest)
        record_file(%{state | journal: journal}, area, path, size, {:ok, id, digest})

      {:error, reason, journal} ->
        record_file(%{state | journal: journal}, area, path, size, {:error, reason})

      error ->
        record_file(state, area, path, size, error)
    end
  end

  defp write_digest(_receipt, _area, _bytes, digest)
       when is_binary(digest) and byte_size(digest) == 32,
       do: digest

  defp write_digest(%{mode: :standalone}, :archive, _bytes, _digest), do: nil
  defp write_digest(_receipt, _area, bytes, _digest), do: :crypto.hash(:sha256, bytes)

  defp link_reserved(state, ticket, source) do
    {area, path, size} = Map.fetch!(state.tickets, ticket)
    state = %{state | tickets: Map.delete(state.tickets, ticket)}

    result =
      with :ok <- writable(state),
           :ok <- write_boundaries(state.receipt, area),
           {:ok, journal} <-
             parents(state.receipt, state.journal, area, Enum.drop(Path.split(path), -1)) do
        link_file(state.receipt, journal, area, path, source, size)
      end

    case result do
      {:ok, id, digest, journal} ->
        record_file(%{state | journal: journal}, area, path, size, {:ok, id, digest})

      {:error, reason, journal} ->
        record_file(%{state | journal: journal}, area, path, size, {:error, reason})

      error ->
        record_file(state, area, path, size, error)
    end
  end

  defp record_file(state, area, path, size, {:ok, id, digest}),
    do: {:ok, %{state | paths: %{state.paths | {area, path} => {id, size, digest}}}}

  defp record_file(state, _area, _path, _size, error), do: {error, %{state | poisoned: true}}

  defp written({:ok, state}, _ticket), do: {:ok, state}
  defp written(result, _ticket), do: result

  defp notify(state, operation, reply),
    do: send(state.owner, {:crawler_filesystem_staged, self(), operation, reply})

  defp byte_size_or(bytes) when is_binary(bytes), do: byte_size(bytes)
  defp byte_size_or(_bytes), do: -1

  defp staged_file(state, area, path, bytes) do
    with {id, ^bytes, digest} when is_binary(digest) <- state.paths[{area, path}],
         full = Path.join(Policy.area_path(state.receipt, area), path),
         :ok <- Policy.raw_matches(full, id) do
      {{:ok, {full, id, digest}}, state}
    else
      {:error, _} = error -> {error, state}
      _ -> {{:error, :unstaged_source}, state}
    end
  end

  defp discard_staged(state, area, path) do
    full = Path.join(Policy.area_path(state.receipt, area), path)

    with :ok <- writable(state),
         {id, size, _digest} <- state.paths[{area, path}],
         :ok <- write_boundaries(state.receipt, area),
         :ok <- Journal.remove_matching(full, id) do
      %{
        state
        | paths: %{state.paths | {area, path} => :reserved},
          files: state.files - 1,
          bytes: state.bytes - size,
          metadata_bytes: state.metadata_bytes - if(area == :metadata, do: size, else: 0)
      }
    else
      _ -> state
    end
  end

  defp setup(root, name, mode, file_path, limits) do
    case setup_classified(root, name, mode, file_path, limits) do
      {:error, _ownership, reason} -> {:error, reason}
      result -> result
    end
  end

  defp setup_classified(root, name, mode, file_path, limits) do
    root = Path.expand(root)

    with {:ok, uid} <- current_uid(),
         :ok <- Policy.isolated(root, uid),
         :ok <- Registry.unmanaged(root, uid),
         {:ok, root_id} <- Policy.raw_identity(root),
         :ok <- Registry.fresh_destination(root, name, mode),
         :ok <- Registry.ensure(root, uid),
         {:ok, registry_id} <- Policy.raw_identity(Registry.registry_path(root)),
         claim = Registry.claim_path(root, name),
         :ok <- Registry.claim(claim) do
      finish_setup(root, name, mode, file_path, limits, {uid, root_id, registry_id}, claim)
    else
      {:error, {:incomplete_claim, _} = reason} -> {:error, :partial, reason}
      {:error, reason} -> {:error, :unclaimed, reason}
    end
  end

  defp finish_setup(root, name, mode, file_path, limits, ids, claim) do
    case bootstrap(root, name, mode, file_path, limits, ids, claim) do
      {:ok, _, _} = result -> result
      {:error, reason} -> {:error, :partial, reason}
    end
  end

  defp bootstrap(root, name, mode, file_path, limits, {uid, root_id, registry_id}, claim) do
    id = Policy.random()
    stage = Path.join(root, Policy.prefix() <> id)
    header = :erlang.term_to_binary({1, id, Policy.random(), mode, name, file_path, limits})

    with :ok <- Policy.server_private(claim, uid),
         {:ok, claim_id} <- Policy.raw_identity(claim),
         :ok <- File.mkdir(stage),
         :ok <- File.chmod(stage, 0o700),
         {:ok, stage_id} <- Policy.raw_identity(stage),
         :ok <- File.write(Path.join(claim, "owner"), header, [:exclusive]),
         {:ok, header_id} <- Policy.raw_identity(Path.join(claim, "owner")),
         :ok <- File.write(Path.join(claim, "journal"), "", [:exclusive]),
         {:ok, journal_id} <- Policy.raw_identity(Path.join(claim, "journal")) do
      receipt = %{
        root: root,
        root_id: root_id,
        registry_id: registry_id,
        uid: uid,
        destination: name,
        mode: mode,
        file_path: file_path,
        id: id,
        claim: claim,
        claim_id: claim_id,
        stage: stage,
        stage_id: stage_id,
        header: header,
        header_id: header_id,
        journal_id: journal_id,
        limits: limits
      }

      bootstrap_areas(receipt)
    else
      {:error, reason} -> {:error, {:incomplete_claim, reason}}
    end
  end

  defp bootstrap_areas(receipt) do
    with {:ok, journal} <- Journal.open(receipt) do
      with {:ok, journal} <- make_areas(receipt, journal),
           {:ok, area_ids} <- area_identities(receipt) do
        {:ok, Map.put(receipt, :area_ids, area_ids), journal}
      else
        {:error, reason, journal} ->
          Journal.close(journal)
          {:error, {:setup, reason, receipt}}

        {:error, reason} ->
          Journal.close(journal)
          {:error, {:setup, reason, receipt}}
      end
    else
      {:error, reason} -> {:error, {:setup, reason, receipt}}
    end
  end

  defp make_areas(receipt, journal) do
    Enum.reduce_while(Policy.areas(), {:ok, journal}, fn area, {:ok, journal} ->
      case make_directory(receipt, journal, :stage, Atom.to_string(area)) do
        {:ok, journal} -> {:cont, {:ok, journal}}
        {:error, reason} -> {:halt, {:error, reason, journal}}
      end
    end)
  end

  defp area_identities(receipt) do
    Enum.reduce_while(Policy.areas(), {:ok, %{}}, fn area, {:ok, ids} ->
      case Policy.raw_identity(Policy.area_path(receipt, area)) do
        {:ok, id} -> {:cont, {:ok, Map.put(ids, area, id)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp parents(receipt, journal, area, parts) do
    Enum.reduce_while(parts, {"", journal}, fn part, {prefix, journal} ->
      path = if prefix == "", do: part, else: Path.join(prefix, part)
      step_parent(receipt, journal, area, path)
    end)
    |> case do
      {:error, reason, journal} -> {:error, reason, journal}
      {_prefix, journal} -> {:ok, journal}
    end
  end

  defp step_parent(receipt, journal, area, path) do
    full = Path.join(Policy.area_path(receipt, area), path)

    case ensure_parent(receipt, journal, area, path, full) do
      {:ok, journal} -> {:cont, {path, journal}}
      {:error, reason} -> {:halt, {:error, reason, journal}}
    end
  end

  defp ensure_parent(receipt, journal, area, path, full) do
    with :ok <- Registry.path_unowned(receipt, area, full) do
      case Policy.raw_info(full) do
        {:ok, info} when elem(info, 2) == :directory ->
          check_existing_parent(info, journal, area, receipt.uid)

        {:error, :enoent} ->
          make_directory(receipt, journal, area, path)

        {:ok, _} ->
          {:error, :unsafe_path}

        error ->
          error
      end
    end
  end

  defp check_existing_parent(info, journal, area, uid) do
    with :ok <- Policy.parent_policy_info(info, area, uid), do: {:ok, journal}
  end

  # Callers have already checked every ancestor of `path` in this write's order.
  defp make_directory(receipt, journal, area, path) do
    full = Path.join(Policy.area_path(receipt, area), path)

    with :ok <- Journal.check_room(journal),
         :ok <- File.mkdir(full),
         :ok <- File.chmod(full, 0o700),
         {:ok, id} <- Policy.raw_identity(full) do
      Journal.append(journal, {:entry, area, path, id})
    end
  end

  defp create_file(receipt, journal, area, path, bytes) do
    full = Path.join(Policy.area_path(receipt, area), path)

    with :ok <- Journal.check_room(journal),
         {:ok, file} <- :file.open(full, [:write, :binary, :exclusive, :raw]) do
      try do
        write_opened_file(file, journal, area, path, bytes)
      after
        :file.close(file)
      end
    else
      {:error, reason} -> {:error, reason, journal}
    end
  end

  defp write_opened_file(file, journal, area, path, bytes) do
    with {:ok, info} <- :file.read_file_info(file),
         id = Policy.record_identity(info),
         {:ok, journal} <- Journal.append(journal, {:entry, area, path, id}),
         :ok <- :file.write(file, bytes) do
      {:ok, id, journal}
    else
      {:error, reason} -> {:error, reason, journal}
    end
  end

  # An in-place change keeps the staged file's identity, so its bytes are read
  # again in bounded pieces before they become part of the archive. On hard-link
  # fallback, reading, hashing, and writing fuse into a single streaming pass.
  defp link_file(receipt, journal, area, path, {source, id, _digest} = staged, size) do
    full = Path.join(Policy.area_path(receipt, area), path)

    with :ok <- Journal.check_room(journal),
         :ok <- Policy.raw_matches(source, id) do
      try_make_link(receipt, journal, area, path, full, staged, size)
    else
      {:error, reason} -> {:error, reason, journal}
    end
  end

  defp try_make_link(receipt, journal, area, path, full, {source, id, digest} = staged, size) do
    case :file.make_link(source, full) do
      :ok ->
        verify_linked(journal, area, path, full, id, digest, size)

      {:error, reason} when reason in [:eexist, :enoent] ->
        {:error, reason, journal}

      {:error, _unsupported} ->
        copy_file(receipt, journal, area, path, full, staged, size)
    end
  end

  defp verify_linked(journal, area, path, full, id, digest, size) do
    with :ok <- Policy.raw_matches(full, id),
         {:ok, journal} <- Journal.append(journal, {:entry, area, path, id}) do
      verify_linked_file(journal, full, id, digest, size)
    else
      {:error, reason} ->
        _ = Policy.raw_delete(full)
        {:error, reason, journal}
    end
  end

  defp verify_linked_file(journal, full, id, digest, size) do
    case verify_file(full, id, size, digest) do
      :ok ->
        {:ok, id, digest, journal}

      {:error, reason} ->
        _ = Policy.raw_delete(full)
        {:error, reason, journal}
    end
  end

  # Single-pass streaming fallback: verifies the source identity, size, and
  # digest while writing the copy in bounded chunks.
  defp copy_file(_receipt, journal, area, path, full, {source, id, digest}, size) do
    with {:ok, src} <- :file.open(source, [:read, :binary, :raw]) do
      try do
        copy_from_source(src, journal, area, path, full, source, id, digest, size)
      after
        :file.close(src)
      end
    else
      {:error, reason} -> {:error, reason, journal}
    end
  end

  defp copy_from_source(src, journal, area, path, full, source, id, digest, size) do
    with {:ok, info} <- :file.read_file_info(src),
         true <- Policy.record_identity(info) == id or {:error, :ownership_changed},
         {:ok, dest} <- :file.open(full, [:write, :binary, :exclusive, :raw]) do
      stream_into_dest(src, dest, journal, area, path, full, source, id, digest, size)
    else
      {:error, reason} -> {:error, reason, journal}
    end
  end

  defp stream_into_dest(src, dest, journal, area, path, full, source, id, digest, size) do
    result =
      try do
        with {:ok, info} <- :file.read_file_info(dest),
             copy_id = Policy.record_identity(info),
             {:ok, journal} <- Journal.append(journal, {:entry, area, path, copy_id}) do
          finish_stream_copy(src, dest, journal, copy_id, source, id, digest, size)
        end
      after
        :file.close(dest)
      end

    case result do
      {:ok, _, _, _} = ok ->
        ok

      {:error, reason, journal} ->
        _ = Policy.raw_delete(full)
        {:error, reason, journal}

      {:error, reason} ->
        _ = Policy.raw_delete(full)
        {:error, reason, journal}
    end
  end

  defp finish_stream_copy(src, dest, journal, copy_id, source, id, digest, size) do
    with :ok <- stream_copy_bytes(src, dest, size, digest, :crypto.hash_init(:sha256)),
         :ok <- Policy.raw_matches(source, id) do
      {:ok, copy_id, digest, journal}
    else
      {:error, reason} -> {:error, reason, journal}
    end
  end

  defp stream_copy_bytes(src, dest, remaining, digest, hash) do
    case :file.read(src, min(remaining + 1, @verify_bytes)) do
      {:ok, bytes} when byte_size(bytes) <= remaining ->
        with :ok <- :file.write(dest, bytes) do
          stream_copy_bytes(
            src,
            dest,
            remaining - byte_size(bytes),
            digest,
            :crypto.hash_update(hash, bytes)
          )
        end

      :eof when remaining == 0 ->
        if :crypto.hash_final(hash) == digest, do: :ok, else: {:error, :digest_mismatch}

      {:error, _} = error ->
        error

      _ ->
        {:error, :size_mismatch}
    end
  end

  defp verify_file(path, id, size, digest) do
    with {:ok, file} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        verify_opened_file(file, id, size, digest)
      after
        :file.close(file)
      end
    end
  end

  defp verify_opened_file(file, id, size, digest) do
    with {:ok, info} <- :file.read_file_info(file),
         true <- Policy.record_identity(info) == id or {:error, :ownership_changed},
         do: verify_bytes(file, size, digest, :crypto.hash_init(:sha256))
  end

  defp verify_bytes(file, remaining, digest, hash) do
    case :file.read(file, min(remaining + 1, @verify_bytes)) do
      {:ok, bytes} when byte_size(bytes) <= remaining ->
        verify_bytes(file, remaining - byte_size(bytes), digest, :crypto.hash_update(hash, bytes))

      :eof when remaining == 0 ->
        if :crypto.hash_final(hash) == digest, do: :ok, else: {:error, :digest_mismatch}

      {:error, _} = error ->
        error

      _ ->
        {:error, :size_mismatch}
    end
  end

  defp validate_receipt(receipt, uid) do
    owner = Path.join(receipt.claim, "owner")

    with :ok <- Policy.isolated(receipt.root, uid),
         :ok <- Policy.server_matches(receipt.root, receipt.root_id),
         :ok <- Policy.ancestry(receipt.claim),
         :ok <- Policy.raw_matches(receipt.claim, receipt.claim_id),
         :ok <- Policy.raw_matches(owner, receipt.header_id),
         {:ok, header} <- Policy.bounded_read(owner, 4096),
         true <- header == receipt.header or {:error, :ownership_changed},
         :ok <- Policy.stage_or_missing(receipt) do
      :ok
    end
  end

  # Per-write boundary: one ownership walk of the root's ancestors, then fixed
  # identities below it. Identity matches use raw lstat, so a replaced component
  # or a symlink fails. Preparation and recovery still run the complete check.
  defp write_boundaries(receipt, area) do
    registry = Registry.registry_path(receipt.root)
    area_dir = Policy.area_path(receipt, area)

    with :ok <- Policy.isolated(receipt.root, receipt.uid, receipt.root_id),
         :ok <- Policy.directory_matches(registry, receipt.registry_id),
         :ok <- Policy.directory_matches(receipt.claim, receipt.claim_id),
         :ok <- Policy.raw_matches(Path.join(receipt.claim, "owner"), receipt.header_id),
         :ok <- Policy.directory_matches(receipt.stage, receipt.stage_id) do
      Policy.directory_matches(area_dir, Map.fetch!(receipt.area_ids, area))
    end
  end

  defp validate_area(receipt, area) do
    path = Policy.area_path(receipt, area)

    with :ok <- Policy.ancestry(path) do
      Policy.raw_matches(path, Map.fetch!(receipt.area_ids, area))
    end
  end

  defp current_uid do
    case :persistent_term.get(@uid_cache_key, nil) do
      uid when is_integer(uid) -> {:ok, uid}
      nil -> fetch_uid()
    end
  end

  defp fetch_uid do
    case System.cmd("id", ["-u"]) do
      {text, 0} ->
        uid = String.to_integer(String.trim(text))
        :persistent_term.put(@uid_cache_key, uid)
        {:ok, uid}

      _ ->
        {:error, :unsafe_root}
    end
  rescue
    _ -> {:error, :unsafe_root}
  end
end

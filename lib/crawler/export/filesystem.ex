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
  # `spawn_acquisition/4` claims a fresh managed destination across OS VMs. The claim
  # is a private directory outside the destination. It holds the ownership record
  # (`Record`), the journal (`Journal`) and the staging area, and it appears under its
  # name in one step, complete. `recover/2` ends a claim whose entire owning VM has
  # stopped, from that record. It is an explicit operation, never a PID/age-based
  # takeover, and it only cleans up; it cannot resume writing. An unknown or changed
  # record fails closed and can require manual work.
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
  # issued cannot be cancelled. Owner death during that syscall leaves the claim for
  # recovery instead of racing cleanup against the syscall.
  #
  # Completed managed claims remain outside the archive and prevent both managed
  # overwrite and standalone intrusion, including nested roots. The private claim
  # registry uses native filesystem names so aliases on case-insensitive and
  # Unicode-normalizing filesystems contend on the same directory entry. The empty
  # registry stays in place to avoid races removing a registry used by another VM.
  #
  # `acquire_file/3` claims one standalone file by its path. Files with the same first
  # name share the claim on that name, which an archive must hold alone. The
  # directories above the file belong to no claim, so an abort leaves them. It uses
  # the same staging, budgets, and cleanup for atomic standalone file replacement, and
  # its promotion is a per-file result, never archive readiness. Artifact paths must
  # already exclude credentials; generated staging and recovery IDs are random.
  # This module accepts no URL identity.
  #
  # The guarantees cover process/VM failure, not power-loss durability, so no
  # write is fsynced. Exclusive creates, journaled identities, and generated
  # staging names provide the process/VM-failure atomicity. Cleanup never
  # scans a directory: it reads at most the bounded journal and visits recorded
  # entries. The journal names each entry before it is created.

  use GenServer

  alias Crawler.Export.Filesystem.Gate
  alias Crawler.Export.Filesystem.Journal
  alias Crawler.Export.Filesystem.Policy
  alias Crawler.Export.Filesystem.Record
  alias Crawler.Export.Filesystem.Recovery
  alias Crawler.Export.Filesystem.Registry

  # One bounded read while a staged file is verified or copied.
  @verify_bytes 65_536
  @uid_cache_key {__MODULE__, :current_uid}
  # The options that set the limits of a managed archive.
  @limit_options %{
    byte_limit: :max_staged_bytes,
    file_limit: :max_file_bytes,
    metadata_limit: :max_staged_metadata_bytes,
    file_count_limit: :max_files,
    entry_limit: :max_fs_entries,
    journal_limit: :max_fs_journal_bytes
  }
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
  retain actor custody until verified DOWN.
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

  @doc "Claims one standalone file before staging."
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

  @doc """
  Ends the claim that a stopped VM left on the archive `save_to`, or on the snapshot
  `file_path` in it. See `Crawler.recover_archive/2`.
  """
  def recover(save_to, file_path) do
    with {:ok, path} <- absolute(save_to),
         {:ok, root, name} <- claim_names(path, file_path),
         {:ok, uid} <- current_uid(),
         {:ok, outcome} <- Recovery.recover(root, name, file_path, uid) do
      {:ok, if(outcome == :promoted, do: :published, else: :recovered)}
    else
      {:error, reason} when reason in [:not_found, :live_owner] -> {:error, reason}
      {:error, reason} -> {:error, {:refused, reason}}
    end
  end

  defp absolute(path) when is_binary(path) and path != "" do
    if String.valid?(path) and not String.contains?(path, <<0>>),
      do: {:ok, Path.expand(path)},
      else: {:error, :invalid_path}
  end

  defp absolute(_path), do: {:error, :invalid_path}

  defp claim_names(path, nil) do
    name = Path.basename(path)
    with :ok <- Policy.name(name), do: {:ok, Path.dirname(path), name}
  end

  defp claim_names(root, file_path) do
    with :ok <- Policy.relative(file_path), do: {:ok, root, hd(Path.split(file_path))}
  end

  @doc "The reason of an error as a managed archive reports it: a limit has its option's name."
  def archive_reason(reason) when is_map_key(@limit_options, reason),
    do: {:limit, @limit_options[reason]}

  def archive_reason(reason), do: reason

  @doc """
  `File.lstat/1` without the file server. Every write checks each ancestor of the
  root, and one process would run those checks for all exports in turn.
  """
  def lstat(path), do: Policy.lstat(path)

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
      case setup(root, destination, :managed, nil, limits) do
        {:ok, receipt, journal} ->
          state = initial_state(owner, monitor, receipt, journal)
          send(owner, {:crawler_filesystem_acquired, nonce, self(), {:ok, receipt}})
          :gen_server.enter_loop(__MODULE__, [], state)

        {:error, reason} ->
          send(owner, {:crawler_filesystem_acquired, nonce, self(), {:error, reason}})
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
      {:stop, :normal, Recovery.settle(state.receipt), state}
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
      :ok -> Recovery.settle(state.receipt)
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
         :ok <- Recovery.validate(state.receipt),
         {:ok, %{torn?: false} = steps} <- Journal.read(state.receipt),
         {:ok, paths, journal} <- prepare_destination(state.receipt, state.journal, steps),
         true <- Process.alive?(state.owner) or {:error, :owner_down, journal} do
      Gate.seal(state.gate)
      {:ok, Gate.prepared(state, paths), journal}
    else
      {:ok, _cut_off} -> {:error, :invalid_journal, state.journal}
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
             Recovery.settle(state.receipt) do
        {:ok, outcome}
      else
        _ -> {:error, :cleanup_failed}
      end

    {result, state}
  catch
    _, _ -> {{:error, :cleanup_failed}, state}
  end

  defp prepare_destination(%{mode: :managed} = receipt, journal, _steps) do
    source = Policy.area_path(receipt, :archive)
    target = Policy.destination(receipt)

    with :ok <- validate_area(receipt, :archive),
         :ok <- Policy.missing(target),
         {:ok, journal} <- Journal.promoting(journal, :archive) do
      {:ok, {source, receipt.area_ids.archive, target, :missing, []}, journal}
    end
  end

  defp prepare_destination(%{mode: :standalone, file_path: path} = receipt, journal, steps) do
    archive = Policy.area_path(receipt, :archive)
    source = Path.join(archive, path)
    target = Path.join(receipt.root, path)
    dir_parts = Enum.drop(Path.split(path), -1)

    with :ok <- validate_area(receipt, :archive),
         {:ok, source_id} <- staged_source(source, path, steps),
         :ok <- shared_parents(receipt, dir_parts),
         :ok <- Registry.path_unowned(receipt, target),
         :ok <- Policy.regular_or_missing(target),
         {:ok, source_parents} <- Policy.directory_boundaries(archive, dir_parts),
         {:ok, target_parents} <- Policy.directory_boundaries(receipt.root, dir_parts),
         {:ok, target_id} <- Policy.expected_target(target),
         {:ok, journal} <- Journal.promoting(journal, path) do
      extra = [{archive, receipt.area_ids.archive}] ++ source_parents ++ target_parents
      {:ok, {source, source_id, target, target_id, extra}, journal}
    end
  end

  defp staged_source(source, path, steps) do
    with {_area, _path, id} when not is_nil(id) <-
           Enum.find(steps.entries, &match?({:archive, ^path, _id}, &1)),
         :ok <- Policy.ancestry(Path.dirname(source)),
         :ok <- Policy.raw_matches(source, id) do
      {:ok, id}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_journal}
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
         :ok <- Recovery.remove(full, id) do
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
    root = Path.expand(root)

    with {:ok, uid} <- current_uid(),
         :ok <- Policy.isolated(root, uid),
         :ok <- Registry.unmanaged(root, uid),
         {:ok, root_id} <- Policy.raw_identity(root),
         :ok <- Registry.fresh_destination(root, name, mode),
         :ok <- Registry.ensure(root, uid),
         {:ok, registry_id} <- Policy.raw_identity(Registry.registry_path(root)) do
      id = Policy.random()
      claim = Registry.claim_path(root, name, file_path)

      claim(%{
        root: root,
        root_id: root_id,
        registry_id: registry_id,
        uid: uid,
        destination: name,
        mode: mode,
        file_path: file_path,
        id: id,
        owner: Recovery.own(id),
        claim: claim,
        stage: Policy.stage_path(claim, id),
        limits: limits
      })
    end
  end

  # The claim gets its name only when its record and its staging area are complete. An
  # owner that dies before that leaves a private directory that claims nothing.
  defp claim(receipt) do
    draft = Registry.draft_path(receipt.root, receipt.id)

    with {:ok, receipt, journal} <- draft_claim(receipt, draft) do
      case Registry.publish(draft, receipt.root, receipt.destination, receipt.file_path) do
        :ok ->
          claimed(receipt, journal)

        error ->
          Journal.close(journal)
          discard_draft(receipt, draft)
          error
      end
    else
      error ->
        discard_draft(receipt, draft)
        error
    end
  end

  # A snapshot could have made the destination before this claim excluded it.
  defp claimed(receipt, journal) do
    case Registry.fresh_destination(receipt.root, receipt.destination, receipt.mode) do
      :ok ->
        {:ok, receipt, journal}

      error ->
        Journal.close(journal)
        with {:ok, _outcome} <- Recovery.settle(receipt), do: error
    end
  end

  defp draft_claim(receipt, draft) do
    parents = Registry.draft_paths(draft, receipt.file_path)
    claim = List.last(parents)
    stage = Policy.stage_path(claim, receipt.id)
    areas = Map.new(Policy.areas(), &{&1, Path.join(stage, Atom.to_string(&1))})

    with :ok <- make_private(parents ++ [stage | Map.values(areas)]),
         :ok <- File.write(Policy.journal_path(claim), "", [:exclusive]),
         {:ok, claim_id} <- Policy.raw_identity(claim),
         {:ok, stage_id} <- Policy.raw_identity(stage),
         {:ok, journal_id} <- Policy.raw_identity(Policy.journal_path(claim)),
         {:ok, area_ids} <- area_identities(areas),
         ids = %{claim_id: claim_id, stage_id: stage_id, journal_id: journal_id},
         receipt = receipt |> Map.merge(ids) |> Map.put(:area_ids, area_ids),
         header = Record.encode(receipt),
         :ok <- File.write(Policy.header_path(claim), header, [:exclusive]),
         {:ok, header_id} <- Policy.raw_identity(Policy.header_path(claim)),
         receipt = Map.merge(receipt, %{header: header, header_id: header_id}),
         {:ok, journal} <- Journal.open(receipt, Policy.journal_path(claim)),
         do: {:ok, receipt, journal}
  end

  defp make_private(paths) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      with :ok <- File.mkdir(path), :ok <- File.chmod(path, 0o700) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp area_identities(areas) do
    Enum.reduce_while(areas, {:ok, %{}}, fn {area, path}, {:ok, ids} ->
      case Policy.raw_identity(path) do
        {:ok, id} -> {:cont, {:ok, Map.put(ids, area, id)}}
        error -> {:halt, error}
      end
    end)
  end

  defp discard_draft(receipt, draft) do
    parents = Enum.reverse(Registry.draft_paths(draft, receipt.file_path))
    claim = hd(parents)
    stage = Policy.stage_path(claim, receipt.id)
    Enum.each([Policy.header_path(claim), Policy.journal_path(claim)], &Policy.raw_delete/1)
    Enum.each(Policy.areas(), &Policy.raw_del_dir(Path.join(stage, Atom.to_string(&1))))
    Enum.each([stage | parents], &Policy.raw_del_dir/1)
  end

  # Makes the missing directories above a staged file.
  defp parents(receipt, journal, area, parts) do
    parts
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.reduce_while({:ok, journal}, fn path, {:ok, journal} ->
      case ensure_parent(receipt, journal, area, path) do
        {:ok, journal} -> {:cont, {:ok, journal}}
        error -> {:halt, error}
      end
    end)
  end

  defp ensure_parent(receipt, journal, area, path) do
    full = Path.join(Policy.area_path(receipt, area), path)

    case Policy.raw_info(full) do
      {:ok, info} when elem(info, 2) == :directory ->
        with :ok <- Policy.private_info(info, receipt.uid), do: {:ok, journal}

      {:ok, _} ->
        {:error, :unsafe_path}

      {:error, :enoent} ->
        with {:ok, journal} <- Journal.path(journal, area, path),
             do: make_directory(full, journal)

      error ->
        error
    end
  end

  # Callers have already checked every ancestor of `full` in this write's order.
  defp make_directory(full, journal) do
    case File.mkdir(full) do
      :ok ->
        with :ok <- File.chmod(full, 0o700),
             {:ok, id} <- Policy.raw_identity(full),
             {:ok, journal} <- Journal.created(journal, id) do
          {:ok, journal}
        else
          {:error, reason} -> {:error, reason, journal}
        end

      {:error, reason} ->
        {:error, reason, Journal.refused(journal)}
    end
  end

  # The directories above a snapshot belong to all snapshots in them. No claim
  # records them, and nothing removes them.
  defp shared_parents(receipt, parts) do
    parts
    |> Enum.scan(receipt.root, &Path.join(&2, &1))
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case shared_parent(receipt, path) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp shared_parent(receipt, path) do
    with :ok <- Registry.path_unowned(receipt, path) do
      case Policy.raw_info(path) do
        {:error, :enoent} -> make_shared_parent(path, receipt.uid)
        {:ok, info} -> shared_parent_info(info, receipt.uid)
        error -> error
      end
    end
  end

  # Another snapshot can use the directory as soon as it exists, and refuses one that
  # others can write to. `File.mkdir/1` followed by `File.chmod/2` would show it such a
  # directory for a moment if the umask allows that.
  defp make_shared_parent(path, uid) do
    _ = System.cmd("mkdir", ["-m", "700", path], stderr_to_stdout: true)
    with {:ok, info} <- Policy.raw_info(path), do: shared_parent_info(info, uid)
  end

  defp shared_parent_info(info, uid) when elem(info, 2) == :directory,
    do: Policy.safe_parent_info(info, uid)

  defp shared_parent_info(_info, _uid), do: {:error, :unsafe_path}

  defp create_file(receipt, journal, area, path, bytes) do
    full = Path.join(Policy.area_path(receipt, area), path)

    with {:ok, journal} <- Journal.path(journal, area, path) do
      case :file.open(full, [:write, :binary, :exclusive, :raw]) do
        {:ok, file} ->
          try do
            write_opened_file(file, journal, bytes)
          after
            :file.close(file)
          end

        {:error, reason} ->
          {:error, reason, Journal.refused(journal)}
      end
    end
  end

  defp write_opened_file(file, journal, bytes) do
    with {:ok, info} <- :file.read_file_info(file),
         id = Policy.record_identity(info),
         {:ok, journal} <- Journal.created(journal, id),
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

    with :ok <- Policy.raw_matches(source, id),
         {:ok, journal} <- Journal.path(journal, area, path),
         do: try_make_link(journal, full, staged, size)
  end

  defp try_make_link(journal, full, {source, id, digest} = staged, size) do
    case :file.make_link(source, full) do
      :ok ->
        verify_linked(journal, full, id, digest, size)

      {:error, reason} when reason in [:eexist, :enoent] ->
        {:error, reason, Journal.refused(journal)}

      {:error, _unsupported} ->
        copy_file(journal, full, staged, size)
    end
  end

  defp verify_linked(journal, full, id, digest, size) do
    with :ok <- Policy.raw_matches(full, id),
         {:ok, journal} <- Journal.created(journal, id) do
      case verify_file(full, id, size, digest) do
        :ok -> {:ok, id, digest, journal}
        {:error, reason} -> unlinked(full, reason, journal)
      end
    else
      {:error, reason} -> unlinked(full, reason, journal)
    end
  end

  defp unlinked(full, reason, journal) do
    _ = Policy.raw_delete(full)
    {:error, reason, journal}
  end

  # Single-pass streaming fallback: verifies the source identity, size, and
  # digest while writing the copy in bounded chunks.
  defp copy_file(journal, full, {source, _id, _digest} = staged, size) do
    with {:ok, src} <- :file.open(source, [:read, :binary, :raw]) do
      try do
        copy_from_source(src, journal, full, staged, size)
      after
        :file.close(src)
      end
    else
      {:error, reason} -> {:error, reason, Journal.refused(journal)}
    end
  end

  defp copy_from_source(src, journal, full, {_source, id, _digest} = staged, size) do
    with {:ok, info} <- :file.read_file_info(src),
         true <- Policy.record_identity(info) == id or {:error, :ownership_changed},
         {:ok, dest} <- :file.open(full, [:write, :binary, :exclusive, :raw]) do
      stream_into_dest(src, dest, journal, full, staged, size)
    else
      {:error, reason} -> {:error, reason, Journal.refused(journal)}
    end
  end

  defp stream_into_dest(src, dest, journal, full, staged, size) do
    result =
      try do
        with {:ok, info} <- :file.read_file_info(dest),
             copy_id = Policy.record_identity(info),
             {:ok, journal} <- Journal.created(journal, copy_id) do
          finish_stream_copy(src, dest, journal, copy_id, staged, size)
        end
      after
        :file.close(dest)
      end

    case result do
      {:ok, _, _, _} = ok -> ok
      {:error, reason, journal} -> unlinked(full, reason, journal)
      {:error, reason} -> unlinked(full, reason, journal)
    end
  end

  defp finish_stream_copy(src, dest, journal, copy_id, {source, id, digest}, size) do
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

  # Per-write boundary: one ownership walk of the root's ancestors, then fixed
  # identities below it. Identity matches use raw lstat, so a replaced component
  # or a symlink fails. Preparation and recovery still run the complete check.
  defp write_boundaries(receipt, area) do
    registry = Registry.registry_path(receipt.root)
    area_dir = Policy.area_path(receipt, area)

    with :ok <- Policy.isolated(receipt.root, receipt.uid, receipt.root_id),
         :ok <- Policy.directory_matches(registry, receipt.registry_id),
         :ok <- Policy.directory_matches(receipt.claim, receipt.claim_id),
         :ok <- Policy.raw_matches(Policy.header_path(receipt.claim), receipt.header_id),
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

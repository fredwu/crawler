defmodule Crawler.Store.ExportRun.Shared do
  @moduledoc false

  alias Crawler.Export.Filesystem
  alias Crawler.Frontier
  alias Crawler.Frontier.Ring
  alias Crawler.Job
  alias Crawler.Store.Authority
  alias Crawler.Store.Export
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained

  @owner_bytes 131_072
  @context_bytes 65_536
  @export_limits [
    :max_manifest_bytes,
    :max_staged_bytes,
    :max_staged_metadata_bytes,
    :max_file_bytes,
    :max_files,
    :max_artifacts,
    :max_edges,
    :max_targets,
    :max_representations
  ]

  def context(record) do
    Map.take(record, [:id, :epoch, :run, :root, :destination, :filesystem, :receipt, :limits])
  end

  def published?(%{helper: %{manifest: %{state: :ready}}}), do: true
  def published?(_record), do: false

  def disposable_publication?(state, %{run: {scope, generation}, retired?: true}) do
    not Map.has_key?(state.scopes, scope) or
      Crawler.Store.State.generation(state, scope) !== generation
  end

  def disposable_publication?(_state, _record), do: false

  def quiescent?(state, key) do
    Frontier.pending(state.scheduler.frontier, key) == 0 and
      Crawler.Store.State.pending(state, elem(key, 0)) == 0 and
      Map.get(state.scheduler.notification_runs, key, 0) == 0 and
      Ring.size(Map.get(state.execution_runs, key, Ring.new())) == 0 and
      Map.get(state.css_unsettled, key, 0) == 0
  end

  def failure_reason(reason), do: reason |> Filesystem.archive_reason() |> public_reason()

  defp public_reason({:limit, key}) when is_atom(key), do: {:limit, key}

  defp public_reason({:limit, {domain, key}}) when is_atom(domain) and is_atom(key),
    do: {:limit, {domain, key}}

  defp public_reason({:deadline, kind}) when kind in [:run, :attempt], do: {:deadline, kind}
  defp public_reason({:snapshot, reason}) when is_atom(reason), do: {:snapshot, reason}

  defp public_reason({:filesystem_down, reason}) when reason in [:normal, :shutdown, :killed],
    do: {:filesystem_down, reason}

  defp public_reason(:stale), do: :stale
  defp public_reason(reason) when is_atom(reason), do: {:snapshot, reason}
  defp public_reason(_reason), do: {:snapshot, :export_failed}

  def fail(state, key, reason) do
    reason = failure_reason(reason)

    case state.exports[key] do
      %{helper: %{manifest: %{state: :ready}}} ->
        state

      %{failure: nil} = record ->
        {scope, generation} = key

        if Crawler.Store.State.current?(state, scope, generation),
          do: Authority.put_export_writer(scope, generation, record.epoch, :closed)

        record = %{record | failure: reason}
        state = put(state, key, record)
        state = reply_waiters(state, key, {:error, reason})
        state = wake_sources(state, key)

        if is_pid(record.filesystem) and Process.alive?(record.filesystem),
          do: stop_filesystem(state, key, record),
          else: abandon(state, key)

      _ ->
        state
    end
  end

  # Nothing reads the rows of an export that failed and whose files are gone. A finalizer
  # that a retired one still has does.
  def abandon(state, key) do
    case state.exports[key] do
      %{failure: failure, retired?: false, helper: %{manifest: %{state: manifest}} = helper} =
          record
      when not is_nil(failure) and manifest != :ready ->
        put(state, key, %{
          record
          | helper: Export.abandon(helper, export_source_held(state, key)),
            target_contexts: %{},
            dispatch_base: nil
        })

      _ ->
        state
    end
  end

  defp export_source_held(state, run) do
    for {_lease, %{export_source: %{run: ^run}}} <- state.executions,
        reduce: 0,
        do: (acc -> acc + 4_096)
  end

  def stop_filesystem(state, _key, %{phase: :dormant, filesystem: pid}) do
    Process.exit(pid, :shutdown)
    state
  end

  def stop_filesystem(state, _key, %{phase: :unacquired}), do: state

  def stop_filesystem(state, key, record), do: start_terminal(state, key, record, :abort)

  def start_terminal(state, key, %{terminal: nil} = record, operation) do
    nonce = make_ref()

    terminal = %{
      pid: record.filesystem,
      nonce: nonce,
      operation: operation,
      result: nil,
      down?: false
    }

    Filesystem.terminate_owned(record.filesystem, operation, nonce)
    put(state, key, %{record | terminal: terminal})
  end

  def start_terminal(state, _key, _record, _operation), do: state

  def cancel_waiter(state, reference, worker) do
    case state.export_waiters[reference] do
      nil ->
        state

      key ->
        record = state.exports[key]

        case record.waiters[reference] do
          %{worker: ^worker, lease: lease} ->
            record = %{record | waiters: Map.delete(record.waiters, reference)}

            %{
              put(state, key, record)
              | export_waiters: Map.delete(state.export_waiters, reference),
                export_waiter_leases: Map.delete(state.export_waiter_leases, lease)
            }

          _ ->
            state
        end
    end
  end

  def reply_waiters(state, key, result) do
    record = state.exports[key]

    Enum.reduce(record.waiters, state, fn {reference, waiter}, state ->
      {reply, state} =
        if result == :ready,
          do: funded_context(state, key, state.exports[key], waiter),
          else: {result, state}

      send(waiter.worker, {:crawler_export_filesystem, reference, reply})
      cancel_waiter(state, reference, waiter.worker)
    end)
  end

  def funded_context(state, {scope, generation}, record, waiter) do
    with true <- Authority.current?(scope, generation, waiter.queue, waiter.lease),
         true <- Authority.execution_current?(waiter.lease, waiter.worker),
         :ok <- Crawler.Deadline.check(waiter.deadline),
         true <- Authority.resource_current?(waiter.receipt, waiter.lease, waiter.worker),
         {:ok, bytes} <- Retained.bytes(context(record), @context_bytes),
         {:ok, state} <-
           ResourceManager.transition(
             state,
             Resources.commit(state.resources, waiter.receipt, waiter.lease, bytes)
           ) do
      {{:ok, context(record)}, state}
    else
      false -> {{:error, :stale}, state}
      {:error, _} = error -> {error, state}
    end
  end

  @doc "Makes every waiter for the run's sources ready and schedules their replies."
  def wake_sources(state, key) do
    case state.exports[key] do
      nil ->
        state

      record ->
        schedule_sources(put(state, key, %{record | source_ready: record.source_waiters}), key)
    end
  end

  def schedule_sources(state, key) do
    record = state.exports[key]

    if not record.source_scheduled? and Ring.size(record.source_ready) > 0 do
      send(self(), {:export_source_ready, key})
      put(state, key, %{record | source_scheduled?: true})
    else
      state
    end
  end

  def progress(state, key) do
    case state.exports[key] do
      %{
        automatic: automatic,
        driver: nil,
        failure: nil,
        retired?: false,
        helper: %{phase: :admitting}
      }
      when not is_nil(automatic) ->
        pending = Ring.put(state.export_pending, key)
        if not state.export_scheduled?, do: send(self(), :export_pending)
        %{state | export_pending: pending, export_scheduled?: true}

      _ ->
        state
    end
  end

  def schedule_pending(state) do
    if Ring.size(state.export_pending) > 0 and not state.export_scheduled? do
      send(self(), :export_pending)
      %{state | export_scheduled?: true}
    else
      state
    end
  end

  def adopt_owner(state, receipt, worker) do
    case ResourceManager.transition(state, Resources.adopt(state.resources, receipt, self())) do
      {:ok, state} ->
        {_, state} =
          ResourceManager.transition(state, Resources.release(state.resources, receipt, worker))

        {:ok, receipt, state}

      {error, state} ->
        state = ResourceManager.release_owner(state, receipt)

        {_, state} =
          ResourceManager.transition(state, Resources.release(state.resources, receipt, worker))

        {error, state}
    end
  end

  # A funded reply is measured against `:max_manifest_bytes`, not against the
  # small receipt that the client reserves for it.
  def reply_ceiling(opts, capacity), do: max(capacity, opts[:max_manifest_bytes] || capacity)

  # Raises the reply receipt to the measured copy before the Store replies, so
  # credit is reserved before the client allocates the copy, then commits it.
  # A raise that other work's credit blocks leaves the reply unapplied.
  def commit_reply(state, opts, receipt, capacity, bytes) do
    lease = opts.execution_lease

    with {:ok, state} <- extend_reply(state, receipt, lease, capacity, bytes),
         do:
           ResourceManager.transition(
             state,
             Resources.commit(state.resources, receipt, lease, bytes)
           )
  end

  def extend_reply(state, _receipt, _lease, capacity, bytes) when bytes <= capacity,
    do: {:ok, state}

  def extend_reply(state, receipt, lease, _capacity, bytes) do
    extended = Resources.extend(ResourceManager.ledger(state), receipt, lease, bytes)

    case ResourceManager.transition(state, extended) do
      {:ok, state} -> {:ok, state}
      {error, state} -> {ResourceManager.shortfall_reply(state, error, lease), state}
    end
  end

  def settling(record, target) do
    {bytes, settling} = Map.pop(record.settling, target, 0)
    %{record | settling: settling, settling_bytes: record.settling_bytes - bytes}
  end

  # A target that has settled, and that no stylesheet can change, dispatches no more.
  def rested(record, target) do
    case record.helper.targets do
      %{^target => %{resting: resting}} when not is_nil(resting) -> end_discovery(record, target)
      _ -> {:ok, record}
    end
  end

  # A target that is refreshed no more needs only its public ID.
  def end_discovery(record, target) do
    case record.target_contexts do
      %{^target => %{dispatch_context: {_dispatch, bytes}} = assigned} ->
        with {:ok, helper} <- Export.charge(record.helper, -bytes) do
          contexts = %{record.target_contexts | target => %{assigned | dispatch_context: nil}}
          {:ok, %{record | helper: helper, target_contexts: contexts}}
        end

      _ ->
        {:ok, record}
    end
  end

  def assignment(record, job) do
    case record.target_contexts[job.id] do
      nil ->
        public = opaque_id(record.id, job.id)
        mode = Job.option(job, :discovery_mode, :parse)
        assigned = %{public_id: public, discovery_mode: mode, dispatch_context: nil}
        assignment(record, job.id, job.representation_id, assigned)

      assigned ->
        dispatch = dispatch_context(assigned.dispatch_context)
        assigned = %{assigned | dispatch_context: dispatch}
        assignment(record, job.id, job.representation_id, assigned)
    end
  end

  # The paths and the row's versions follow from what the record keeps.
  def assignment(record, target, representation, assigned) do
    row = record.helper.targets[target]

    Map.merge(assigned, %{
      target: target,
      version: if(row, do: row.version, else: 0),
      candidate: if(row, do: row.descriptor),
      bound: if(row, do: row.bound),
      source_path: "sources/" <> opaque_id(record.id, representation),
      lexical_path: "metadata/lexical/" <> assigned.public_id,
      bound_prefix: bound_prefix(assigned)
    })
  end

  def bound_prefix(%{public_id: public}), do: "metadata/bound/" <> public <> "/"

  # Targets share one dispatch base; each target retains only the keys it changes.
  def dispatch_context({dispatch, _bytes}), do: Job.Options.all(dispatch)
  def dispatch_context(nil), do: nil

  def opaque_id(export, target) do
    :crypto.mac(:hmac, :sha256, export, :erlang.term_to_binary(target))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 24)
  end

  def discard(%{filesystem: filesystem}, plans) when is_pid(filesystem),
    do: Enum.each(plans, &Filesystem.discard(filesystem, &1.area, &1.path))

  def discard(_record, _plans), do: :ok

  def admit(helper, epoch, job) do
    case Export.admit(helper, epoch, job) do
      {status, helper} when status in [:ok, :existing] -> {:ok, helper}
      error -> error
    end
  end

  def settle_helper(helper, epoch, target, outcome) do
    case Export.settle(helper, epoch, target, outcome) do
      {status, helper} when status in [:ok, :existing] -> {:ok, helper}
      error -> error
    end
  end

  # With `wait?`, a command whose manifest growth other work's credit blocks
  # is not applied and the finalizer sends it again.
  def finalizer(state, opts, job, epoch, callback, wait? \\ false) do
    change(
      state,
      opts,
      epoch,
      fn record ->
        if job.kind == :finalize and record.helper.finalizer &&
             record.helper.finalizer.id === job.id,
           do: callback.(record),
           else: {:error, :stale_finalizer}
      end,
      wait?
    )
  end

  # With `wait?`, a growth that other work's credit blocks answers
  # `{:error, :credit_busy}` unapplied, and the client asks again.
  def change(state, opts, epoch, callback, wait? \\ false) do
    key = {opts[:scope], opts.generation}

    case state.exports[key] do
      %{epoch: ^epoch, failure: reason} when not is_nil(reason) ->
        {{:error, reason}, state}

      %{epoch: ^epoch} = record ->
        case callback.(record) |> funded(state, opts, record) do
          {:reply, reply, next} -> {reply, put(state, key, next)}
          {:unfunded, error} -> unfunded(state, key, opts, error, wait?)
          {:superseded, _helper} -> {:superseded, state}
          {:error, _reason} = error -> {error, export_limit(state, key, error)}
        end

      _ ->
        {{:error, :stale_export}, state}
    end
  end

  @doc "These caps stay exceeded, so the archive cannot complete."
  def export_limit(state, key, {:error, {:limit, limit} = reason}) when limit in @export_limits,
    do: fail(state, key, reason)

  def export_limit(state, _key, _error), do: state

  defp unfunded(state, key, opts, error, wait?) do
    if wait? and ResourceManager.credit_waits?(state, opts[:execution_lease]),
      do: {{:error, :credit_busy}, state},
      else: {error, fail(state, key, elem(error, 1))}
  end

  @doc """
  Stores an export record and charges what it holds now: the owner record plus
  its manifest and descriptors, which grow on demand up to `:max_manifest_bytes`,
  and what it reserved for settlements. A record that no longer admits work has
  no settlement left to pay, so its settlement reservations end here, whatever
  custody its writes still hold. A retired record keeps the rest of its charge
  until it is dropped.
  """
  def put(state, key, record) do
    record = end_settlements(record)

    %{reserved_bytes: previous, settling_bytes: settling} =
      Map.get(state.exports, key, record)

    charged =
      if record.retired?,
        do: max(charge(record), previous - settling),
        else: charge(record)

    %{
      state
      | exports: Map.put(state.exports, key, %{record | reserved_bytes: charged}),
        export_bytes: state.export_bytes + charged - previous
    }
  end

  defp end_settlements(%{failure: nil, helper: %{phase: :admitting}} = record), do: record
  defp end_settlements(record), do: %{record | settling: %{}, settling_bytes: 0}

  def charge(%{helper: helper, settling_bytes: settling}),
    do: @owner_bytes + helper.manifest.metadata_bytes + helper.descriptor_bytes + settling

  @doc """
  Charges the record's growth, or answers `{:unfunded, error}`. A reservation
  that depends on the growth follows it, so the ledger that funds the
  reservation already counts the growth.
  """
  def grow_owner(state, opts, record) do
    with {:reply, :ok, record} <-
           funded({:reply, :ok, record}, state, opts, state.exports[record.run]),
         do: {:ok, put(state, record.run, record)}
  end

  # Charges `extra` beside the record until the record is stored again.
  def grow_owner(state, opts, record, extra) do
    helper = %{record.helper | descriptor_bytes: record.helper.descriptor_bytes + extra}
    grow_owner(state, opts, %{record | helper: helper})
  end

  # A command that grows the export's charge needs that credit in both the
  # Store-wide and the run's retained budget. Without it the command is not
  # applied; `change/5` then ends the export at that limit.
  defp funded({:reply, _reply, next} = result, state, opts, record) do
    growth = charge(next) - record.reserved_bytes

    if growth <= 0 do
      result
    else
      capacity =
        Resources.capacity(state.resources, record.run, ResourceManager.options(state, opts))

      if growth <= min(capacity.global, capacity.run),
        do: result,
        else: {:unfunded, {:error, {:limit, :max_retained_bytes}}}
    end
  end

  defp funded(result, _state, _opts, _record), do: result
end

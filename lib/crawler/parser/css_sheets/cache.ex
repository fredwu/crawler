defmodule Crawler.Parser.CssSheets.Cache do
  @moduledoc false

  alias Crawler.Options
  alias Crawler.Parser.CssSheets.Projection
  alias Crawler.Store
  alias Crawler.Store.Authority

  @cleanup_batch 64
  @cleanup_interval 100
  @metadata_bytes 16_384

  @runner_keys [
    :url,
    :site,
    :generation,
    :queue_owner,
    :crawl_queue,
    :referrer_url,
    :style_group,
    :style_sheet_url,
    :reference_tag,
    :document_url,
    :worker_base,
    :cookie_site,
    :cookie_navigation,
    :credentials,
    :run_deadline,
    :execution_lease,
    :scheduler_kind,
    :css_obligation_receipt
  ]

  def initial_state do
    %{
      scopes: %{},
      jobs: %{},
      retained: MapSet.new(),
      runs: MapSet.new(),
      run_groups: %{},
      cleanup: :queue.new(),
      cleanup_timer: nil,
      incarnation: make_ref(),
      next: 0
    }
  end

  def handle_describe(opts, key, state) do
    if current?(opts) do
      group = candidate(state, key)
      descriptor = %{cache: self(), bytes: snapshot_bytes(group), incarnation: state.incarnation}
      {:reply, {:ok, descriptor}, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_groups(opts, state) do
    if current?(opts) do
      groups = get_in(state.scopes, [run_key(opts), :groups]) || %{}
      {:reply, {:ok, Enum.map(Map.keys(groups), &group_key(opts, &1))}, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_abort(opts, key, revision, state) do
    if current?(opts) and match?(%{revision: ^revision}, state.jobs[key]) do
      {:reply, :ok, discard_job(state, key)}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_delivery(receipt, lease, origin, ref, payload, state) do
    case payload do
      {:register, opts, prepared, snapshot_receipt, output_receipt, mode} ->
        deliver_register(
          state,
          receipt,
          lease,
          origin,
          ref,
          opts,
          prepared,
          snapshot_receipt,
          output_receipt,
          mode
        )

      {:snapshot, opts, key, snapshot_receipt, output_receipt, mode, capacities} ->
        deliver_snapshot(
          state,
          receipt,
          lease,
          origin,
          ref,
          opts,
          key,
          snapshot_receipt,
          output_receipt,
          mode,
          capacities
        )

      {:commit, opts, key, revision, result} ->
        deliver_commit(state, receipt, lease, origin, ref, opts, key, revision, result)
    end
  end

  def handle_abandon(receipt, state) do
    settle(receipt, if(MapSet.member?(state.retained, receipt), do: :retained, else: :released))
    state
  end

  def handle_cleanup(state) do
    if state.cleanup_timer, do: Process.cancel_timer(state.cleanup_timer)
    state = %{state | cleanup_timer: nil}
    state = cleanup(state, min(@cleanup_batch, MapSet.size(state.runs)))
    arm_cleanup(state)
  end

  def group_key(opts, group), do: {opts[:scope], opts[:generation], group}
  def run_key(opts), do: {opts[:scope], opts[:generation]}

  def authority_options(opts),
    do: Map.take(opts, [:scope, :generation, :queue, :execution_lease])

  # The options that the Store keeps for a later CSS runner of this group,
  # with the authority of the call that records them.
  def runner_options(opts), do: Map.take(opts, Options.default_keys() ++ @runner_keys)

  def current?(opts),
    do: Authority.current?(opts[:scope], opts[:generation], opts[:queue], opts[:execution_lease])

  # Snapshots and commits go straight to their holder. The Store holds no grant
  # on these receipts, so a Store relay would only copy the payload once more;
  # both holders keep the credit until each settles its grant.
  def deliver(receipt, lease, holder, payload, reply_to, ref \\ make_ref()) do
    if Authority.resource_current?(receipt, lease, self()) and
         Authority.resource_current?(receipt, lease, holder) do
      send(holder, {:crawler_resource_delivery, receipt, lease, reply_to, ref, payload})
      {:ok, ref}
    else
      {:error, :stale}
    end
  end

  defp deliver_register(
         state,
         receipt,
         lease,
         origin,
         ref,
         opts,
         prepared,
         snapshot_receipt,
         output_receipt,
         mode
       ) do
    if writable_grant?(receipt, lease, opts) and granted?(snapshot_receipt, lease, opts) and
         granted?(output_receipt, lease, opts) do
      register(
        state,
        receipt,
        origin,
        ref,
        opts,
        prepared,
        snapshot_receipt,
        output_receipt,
        mode
      )
    else
      release(receipt)
      release(snapshot_receipt)
      release(output_receipt)
      send(origin, {ref, {:error, :stale}})
      state
    end
  end

  defp deliver_snapshot(
         state,
         receipt,
         lease,
         origin,
         ref,
         opts,
         key,
         snapshot_receipt,
         output_receipt,
         mode,
         capacities
       ) do
    if writable_grant?(receipt, lease, opts) and granted?(snapshot_receipt, lease, opts) and
         granted?(output_receipt, lease, opts) do
      send_snapshot(
        state,
        key,
        origin,
        ref,
        opts,
        snapshot_receipt,
        output_receipt,
        mode,
        capacities
      )
    else
      release(receipt)
      release(snapshot_receipt)
      release(output_receipt)
      send(origin, {ref, {:error, :stale}})
      state
    end
  end

  defp deliver_commit(state, receipt, lease, origin, ref, opts, key, revision, result) do
    if writable_grant?(receipt, lease, opts) do
      commit(state, key, revision, receipt, origin, ref, opts, result)
    else
      release(receipt)
      send(origin, {ref, {:error, :stale}})
      state
    end
  end

  defp arm_cleanup(%{cleanup_timer: nil, runs: runs} = state) do
    if MapSet.size(runs) > 0,
      do: %{state | cleanup_timer: Process.send_after(self(), :cleanup, @cleanup_interval)},
      else: state
  end

  defp arm_cleanup(state), do: state

  defp cleanup(state, 0), do: state

  defp cleanup(state, remaining) do
    case :queue.out(state.cleanup) do
      {:empty, _} ->
        state

      {{:value, run}, queue} ->
        state = cleanup_run(%{state | cleanup: queue}, run)
        cleanup(state, remaining - 1)
    end
  end

  defp cleanup_run(state, {scope, generation} = run) do
    cond do
      not MapSet.member?(state.runs, run) ->
        state

      Authority.current?(scope, generation, nil) ->
        %{state | cleanup: :queue.in(run, state.cleanup)}

      true ->
        discard_run(state, run)
    end
  end

  defp register(state, receipt, origin, ref, opts, prepared, snapshot, output, mode) do
    key = group_key(opts, prepared.style_group)
    previous = candidate(state, key)
    joining = joining(prepared.sheets, previous, mode)

    unchanged? =
      not Map.has_key?(state.jobs, key) and
        previous.outcome != nil and
        Enum.all?(joining, &Map.has_key?(previous.sheets, &1.id)) and
        Enum.all?(prepared.failed, &MapSet.member?(previous.failed, &1))

    if unchanged? and writable?(opts) do
      job = %{
        group: previous,
        revision: previous.revision,
        mode: :cached,
        capacities: prepared.capacities
      }

      snapshot(state, key, job, %{sheets: prepared.sheets}, origin, ref, opts, snapshot, output)
      release(receipt)
      release(output)
      state
    else
      register_changed(state, receipt, origin, ref, opts, prepared, snapshot, output, mode)
    end
  end

  # Two responses for one address have one place. Their refreshes would replace each
  # other's sheet, and so start each other again, without end.
  defp joining(sheets, group, :refresh),
    do: Enum.filter(sheets, &(Map.get(group.slots, slot(&1), &1.id) == &1.id))

  defp joining(sheets, _group, _mode), do: sheets

  defp slot(sheet), do: {sheet.base, sheet.region_id}

  defp register_changed(state, receipt, origin, ref, opts, prepared, snapshot, output, mode) do
    key = group_key(opts, prepared.style_group)
    previous = candidate(state, key)
    known_failed = get_in(state.scopes, [run_key(opts), :failed]) || MapSet.new()
    previous = %{previous | failed: MapSet.union(previous.failed, known_failed)}
    joining = joining(prepared.sheets, previous, mode)
    group = stage_group(previous, %{prepared | sheets: joining}, receipt)
    revision = {state.incarnation, state.next + 1}
    request = %{sheets: prepared.sheets}

    job = %{
      group: group,
      revision: revision,
      request: request,
      mode: mode,
      capacities: prepared.capacities
    }

    if writable?(opts) and snapshot_bytes(group) <= prepared.capacities.snapshot do
      admit_changed_job(state, key, job, request, receipt, origin, ref, opts, snapshot, output)
    else
      release(receipt)
      release(snapshot)
      release(output)
      reason = if writable?(opts), do: :css_group_grew, else: :stale
      send(origin, {ref, {:error, reason}})
      state
    end
  end

  defp admit_changed_job(
         state,
         key,
         job,
         request,
         receipt,
         origin,
         ref,
         opts,
         snapshot,
         output
       ) do
    adopted(receipt)
    run = run_key(opts)
    state = track_run(state, run)

    state = %{
      state
      | next: state.next + 1,
        run_groups: Map.update(state.run_groups, run, MapSet.new([key]), &MapSet.put(&1, key)),
        retained: MapSet.put(state.retained, receipt)
    }

    Store.notify_css_revision(
      runner_options(opts),
      elem(key, 2),
      job.revision,
      opts[:css_obligation_receipt]
    )

    state = %{state | jobs: Map.put(state.jobs, key, job)}
    snapshot(state, key, job, request, origin, ref, opts, snapshot, output)
    state
  end

  defp track_run(state, run) do
    if MapSet.member?(state.runs, run) do
      state
    else
      arm_cleanup(%{
        state
        | runs: MapSet.put(state.runs, run),
          cleanup: :queue.in(run, state.cleanup)
      })
    end
  end

  defp stage_group(group, prepared, receipt) do
    group = Enum.reduce(prepared.sheets, group, &stage_sheet(&1, &2, receipt))

    joined =
      MapSet.union(
        group.joined,
        MapSet.new(prepared.joined ++ Enum.map(prepared.sheets, & &1.base))
      )

    imports = prepared.sheets |> Enum.flat_map(& &1.imports) |> MapSet.new()
    failed = MapSet.union(group.failed, MapSet.new(prepared.failed))

    pending =
      group.pending
      |> MapSet.union(imports)
      |> MapSet.difference(joined)
      |> MapSet.difference(failed)

    %{
      group
      | joined: joined,
        pending: pending,
        failed: failed,
        receipts: Map.put(group.receipts, receipt, prepared.bytes)
    }
  end

  defp stage_sheet(sheet, group, receipt) do
    if Map.has_key?(group.sheets, sheet.id) do
      group
    else
      slot = slot(sheet)
      old = group.slots[slot]
      sheet = %{sheet | order: group.next}

      %{
        group
        | sheets: group.sheets |> Map.delete(old) |> Map.put(sheet.id, sheet),
          slots: Map.put(group.slots, slot, sheet.id),
          next: group.next + 1,
          sheet_receipts: group.sheet_receipts |> Map.delete(old) |> Map.put(sheet.id, receipt)
      }
    end
  end

  defp send_snapshot(state, key, origin, ref, opts, receipt, output, mode, capacities) do
    case state.jobs[key] do
      nil ->
        send_cached_snapshot(state, key, origin, ref, opts, receipt, output, capacities)

      job ->
        snapshot(
          state,
          key,
          %{job | mode: mode, capacities: capacities},
          %{sheets: []},
          origin,
          ref,
          opts,
          receipt,
          output
        )
    end

    state
  end

  defp send_cached_snapshot(state, key, origin, ref, opts, receipt, output, capacities) do
    group = candidate(state, key)

    if not is_nil(group.outcome) do
      job = %{group: group, revision: group.revision, mode: :cached, capacities: capacities}
      snapshot(state, key, job, %{sheets: []}, origin, ref, opts, receipt, output)
    else
      release(receipt)
      send(origin, {ref, {:error, :stale}})
    end

    release(output)
  end

  defp snapshot(state, key, job, request, origin, ref, opts, receipt, output) do
    if writable?(opts) and snapshot_bytes(job.group) <= job.capacities.snapshot do
      payload = %{
        cache: self(),
        group: job.group,
        committed: committed(state, key),
        revision: job.revision,
        request: request,
        mode: job.mode,
        output_receipt: output,
        output_capacity: job.capacities.output
      }

      adopted(receipt)

      case deliver(receipt, opts[:execution_lease], origin, {:snapshot, payload}, origin, ref) do
        {:ok, ^ref} -> :ok
        error -> send(origin, {ref, error})
      end

      release(receipt)
    else
      release(receipt)
      release(output)
      reason = if writable?(opts), do: :css_group_grew, else: :stale
      send(origin, {ref, {:error, reason}})
    end
  end

  defp commit(state, key, revision, receipt, origin, ref, opts, result) do
    case state.jobs[key] do
      %{revision: ^revision} = job ->
        commit_matching_job(state, key, job, revision, receipt, origin, ref, opts, result)

      %{revision: latest} ->
        release(receipt)
        send(origin, {ref, {:superseded, latest}})
        state

      nil ->
        release(receipt)
        send(origin, {ref, ended(committed(state, key).revision, revision)})
        state
    end
  end

  defp commit_matching_job(state, key, job, revision, receipt, origin, ref, opts, result) do
    before = committed(state, key)

    # A picture that an earlier revision named is not looked for. If one names it
    # again, it joins the job that it has.
    group = %{
      job.group
      | revision: revision,
        outcome: result.outcome,
        output_receipt: receipt,
        output_bytes: result.bytes,
        emitted: result.urls
    }

    active = MapSet.new(Map.values(group.sheet_receipts))
    superseded = Enum.reject(Map.keys(group.receipts), &MapSet.member?(active, &1))
    group = %{group | receipts: Map.take(group.receipts, MapSet.to_list(active))}
    next = put_group(state, key, group)
    retained = Enum.reduce(superseded, state.retained, &MapSet.delete(&2, &1))
    retained = MapSet.delete(retained, before.output_receipt)
    next = %{next | retained: MapSet.put(retained, receipt), jobs: Map.delete(next.jobs, key)}

    if writable?(opts) and result.outcome.status == :ok and result.outcome.revision == revision do
      adopted(receipt)
      Enum.each(superseded, &release/1)
      release(before.output_receipt)
      send(origin, {ref, :ok})
      next
    else
      release(receipt)
      send(origin, {ref, {:error, :stale}})
      state
    end
  end

  # The result of a later revision came first, and has what this one has.
  defp ended({cache, latest} = committed, {cache, revision}) when latest > revision,
    do: {:superseded, committed}

  defp ended(_committed, _revision), do: {:error, :stale}

  defp committed(state, {scope, generation, group}) do
    get_in(state.scopes, [{scope, generation}, :groups, group]) || Projection.empty_group()
  end

  defp candidate(state, key) do
    case state.jobs[key] do
      nil -> committed(state, key)
      job -> job.group
    end
  end

  defp put_group(state, {scope, generation, id}, group) do
    run = {scope, generation}
    scope = Map.get(state.scopes, run, %{groups: %{}, failed: MapSet.new()})

    scope = %{
      scope
      | groups: Map.put(scope.groups, id, group),
        failed: MapSet.union(scope.failed, group.failed)
    }

    %{state | scopes: Map.put(state.scopes, run, scope)}
  end

  defp discard_job(state, key) do
    case state.jobs[key] do
      nil ->
        state

      job ->
        committed = committed(state, key)
        Enum.each(Map.keys(job.group.receipts), &release_uncommitted_receipt(&1, committed))
        stale = Enum.reject(Map.keys(job.group.receipts), &Map.has_key?(committed.receipts, &1))

        %{
          state
          | jobs: Map.delete(state.jobs, key),
            retained: Enum.reduce(stale, state.retained, &MapSet.delete(&2, &1))
        }
    end
  end

  defp release_uncommitted_receipt(receipt, committed) do
    if not Map.has_key?(committed.receipts, receipt), do: release(receipt)
  end

  defp discard_run(state, run) do
    keys = Map.get(state.run_groups, run, MapSet.new())
    state = Enum.reduce(keys, state, &discard_job(&2, &1))
    state = %{state | run_groups: Map.delete(state.run_groups, run)}

    case state.scopes[run] do
      nil ->
        %{state | runs: MapSet.delete(state.runs, run)}

      cached ->
        Enum.each(cached.groups, &release_group/1)

        receipts =
          Enum.flat_map(cached.groups, fn {_id, group} ->
            Map.keys(group.receipts) ++ List.wrap(group.output_receipt)
          end)

        %{
          state
          | scopes: Map.delete(state.scopes, run),
            runs: MapSet.delete(state.runs, run),
            retained: Enum.reduce(receipts, state.retained, &MapSet.delete(&2, &1))
        }
    end
  end

  defp release_group({_id, group}) do
    Enum.each(Map.keys(group.receipts), &release/1)
    if group.output_receipt, do: release(group.output_receipt)
  end

  defp snapshot_bytes(group),
    do: 2 * (Enum.sum(Map.values(group.receipts)) + group.output_bytes) + @metadata_bytes

  defp writable?(opts),
    do:
      Authority.export_writable?(
        opts[:scope],
        opts[:generation],
        opts[:queue],
        opts[:execution_lease]
      )

  defp writable_grant?(receipt, lease, opts),
    do: granted?(receipt, lease, opts) and writable?(opts)

  defp granted?(receipt, lease, opts),
    do:
      lease == opts[:execution_lease] and Authority.resource_current?(receipt, lease, self()) and
        current?(opts)

  defp adopted(receipt), do: send(Store, {:crawler_resource_adopted, receipt, self()})
  defp release(nil), do: :ok
  defp release(receipt), do: settle(receipt, :released)

  defp settle(receipt, result),
    do: send(Store, {:crawler_resource_settled, receipt, self(), result})
end

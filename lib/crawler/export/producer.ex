defmodule Crawler.Export.Producer do
  @moduledoc false

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Deadline
  alias Crawler.Dispatcher
  alias Crawler.Export.Client
  alias Crawler.Export.Runtime
  alias Crawler.Export.Stage
  alias Crawler.Parser.CssSheets
  alias Crawler.Parser.Prepared
  alias Crawler.Store
  alias Crawler.Store.Authority

  def managed?(opts), do: Authority.export_managed?(opts[:scope], opts[:generation])

  def direct(prepared, credit), do: produce(prepared, credit, :direct)

  def refresh(opts) do
    if managed?(opts) do
      opts
      |> with_runtime(fn runtime, export -> refresh_all(runtime, export.epoch) end)
      |> named()
    else
      :ok
    end
  end

  def discover(prepared, credit, control?) do
    if managed?(prepared.opts) do
      produce(prepared, credit, if(control?, do: :control, else: :discover))
    else
      unless control?, do: Prepared.emit(prepared, &Dispatcher.dispatch/2)
      :ok
    end
  end

  defp produce(prepared, credit, mode) do
    prepared |> stage(credit, mode) |> named()
  end

  # What one execution can hold has no option of its own.
  defp named({:error, {:limit, key}}) when key in [:arena_capacity, :receipt_capacity],
    do: {:error, {:limit, :max_retained_bytes}}

  defp named(result), do: result

  defp stage(prepared, credit, mode) do
    opts = prepared.opts

    with_runtime(opts, fn runtime, export ->
      with :ok <- discovery_mode(export.assignment, mode),
           {:ok, source_info} <-
             Stage.source_with_context(runtime, export, prepared, credit, export.assignment),
           :ok <- stage_current(runtime, export, prepared, credit, mode, source_info),
           :ok <- refresh_all(runtime, export.epoch),
           do: Client.arm(opts, export.epoch)
    end)
  end

  defp with_runtime(opts, consume) do
    with_context(opts, fn export ->
      with {:ok, filesystem} <- Client.filesystem(opts, export.epoch) do
        consume.(Runtime.new(opts, export.epoch, export.job, filesystem), export)
      end
    end)
  end

  defp discovery_mode(%{discovery_mode: :fetch}, :direct), do: :ok
  defp discovery_mode(%{discovery_mode: :parse}, mode) when mode in [:discover, :control], do: :ok
  defp discovery_mode(_assignment, _mode), do: {:error, :discovery_context_mismatch}

  defp refresh_all(runtime, epoch) do
    result = named(refresh_batches(runtime, epoch))
    with {:error, reason} <- result, do: Client.refresh_failed(runtime.opts, epoch, reason)
    result
  catch
    kind, reason ->
      Client.refresh_failed(runtime.opts, epoch, :refresh_raised)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp refresh_batches(runtime, epoch) do
    with :ok <- Deadline.check(runtime.opts.crawler_deadline) do
      case Client.refresh_batch(runtime.opts, epoch) do
        {:ok, batch, receipt} ->
          {result, released} =
            try do
              result =
                Stage.refresh_with_epoch(runtime, epoch, batch, fn row, replay, credit, consume ->
                  refresh_row(runtime, row, replay, credit, consume)
                end)

              {result, Client.release_refresh(runtime.opts, epoch, receipt)}
            catch
              kind, reason ->
                Client.release_refresh(runtime.opts, epoch, receipt)
                :erlang.raise(kind, reason, __STACKTRACE__)
            after
              Store.release_resource(receipt)
            end

          case {result, released} do
            {{:ok, visited}, {:ok, _}} when visited > 0 -> refresh_batches(runtime, epoch)
            {:superseded, {:ok, true}} -> refresh_batches(runtime, epoch)
            {:superseded, {:ok, false}} -> :ok
            {_, {:error, _} = error} -> error
            {other, _} -> other
          end

        status when status in [:waiting, :done] ->
          :ok

        error ->
          error
      end
    end
  end

  defp refresh_row(runtime, row, replay, credit, consume) do
    mode =
      cond do
        row.assignment.discovery_mode == :fetch -> :direct
        Map.get(replay.bound, :control_document, false) === true -> :control
        true -> :discover
      end

    opts =
      row.assignment.dispatch_context
      |> Map.merge(replay.analysis.source_options)
      |> Map.merge(
        Map.take(runtime.opts, [
          :scope,
          :generation,
          :queue,
          :crawl_queue,
          :execution_lease,
          :scheduler_claim,
          :crawler_deadline,
          :scheduler_kind
        ])
      )
      |> Map.put(:source_revision, replay.source_revision)

    with_continuation(
      opts,
      credit,
      replay.bound.budget,
      source_bytes(replay),
      fn budget ->
        with {:ok, groups} <-
               Analysis.css_groups_result(%{replay.analysis | budget: budget}, opts),
             do: {:ok, groups, groups.budget}
      end,
      fn groups, credit ->
        with {:ok, css} <- CssSheets.resolve_groups(opts, groups.groups, :refresh) do
          prepare_refresh(opts, replay, groups, css, credit, mode, consume)
        end
      end
    )
  end

  defp prepare_refresh(opts, replay, groups, css, credit, mode, consume) do
    with_continuation(
      opts,
      credit,
      groups.budget,
      source_bytes(replay),
      fn budget ->
        with {:ok, prepared} <-
               Prepared.prepare_collection(replay.analysis, opts, css, %{groups | budget: budget}),
             do: {:ok, prepared, prepared.collection.budget}
      end,
      fn prepared, credit ->
        prepared = control_result(prepared, replay.bound)
        with_bindings(prepared, mode, replay.bound, &consume.(prepared, credit, &1))
      end
    )
  end

  defp source_bytes(%{analysis: analysis}),
    do: byte_size(analysis.regions[analysis.root].source)

  defp control_result(prepared, %{control_document: result}) when is_boolean(result),
    do: %{prepared | collection: Map.put(prepared.collection, :control_document, result)}

  defp control_result(prepared, _previous), do: prepared

  defp with_continuation(opts, credit, budget, bytes, build, consume) do
    built =
      Budget.with_estimate(budget, bytes, fn budget, _attempt, restore ->
        build_share(opts, budget, restore, build)
      end)

    with {:ok, receipt, value, shortfall} <- built do
      try do
        credit = %{
          credit
          | retained: credit.retained ++ [receipt],
            unavailable: credit.unavailable + shortfall
        }

        consume.(value, credit)
      after
        Store.release_resource(receipt)
      end
    end
  end

  defp build_share(opts, budget, restore, build) do
    available = Budget.available(budget)

    with {:ok, receipt, capacity} <- Store.reserve_resource_up_to(opts, :analysis, available) do
      with {:ok, seed} <- Budget.charge(budget, available - capacity),
           {:ok, value, updated} <- build.(seed),
           :ok <- Store.commit_resource(receipt, updated.retained - seed.retained) do
        {:ok, receipt, restore_budget(value, restore), available - capacity}
      else
        error ->
          Store.release_resource(receipt)
          error
      end
    end
  end

  defp restore_budget(%{collection: collection, css_collection: css} = prepared, restore) do
    %{
      prepared
      | collection: restore_budget(collection, restore),
        css_collection: restore_budget(css, restore)
    }
  end

  defp restore_budget(%{budget: budget} = groups, restore),
    do: %{groups | budget: restore.(budget)}

  defp stage_current(runtime, export, prepared, credit, mode, source_info) do
    if needs_dispatch_context?(export, prepared, mode) do
      with_context(prepared.opts, fn fresh ->
        stage_with_export(runtime, fresh, prepared, credit, mode, source_info)
      end)
    else
      stage_with_export(runtime, export, prepared, credit, mode, source_info)
    end
  end

  defp needs_dispatch_context?(export, prepared, :discover) do
    is_nil(export.assignment.dispatch_context) and
      (prepared.groups != [] or
         (not is_nil(prepared.collection) and not is_map(prepared.callback_members)))
  end

  defp needs_dispatch_context?(_export, _prepared, _mode), do: false

  defp stage_with_export(runtime, export, prepared, credit, mode, source_info) do
    dispatch_context = export.assignment.dispatch_context

    prepared =
      if is_map(dispatch_context),
        do: %{prepared | opts: Map.merge(prepared.opts, dispatch_context)},
        else: prepared

    with_bindings(prepared, mode, fn bindings ->
      staged(
        Stage.stage_with_context(
          runtime,
          export,
          prepared,
          credit,
          export.assignment,
          bindings,
          source_info
        )
      )
    end)
  end

  defp staged({:ok, _version}), do: :ok
  defp staged(other), do: other

  defp with_context(opts, consume) do
    case Client.context(opts) do
      {:ok, %{context_receipt: receipt} = export} ->
        try do
          consume.(export)
        after
          Store.release_resource(receipt)
        end

      {:ok, nil} ->
        {:error, :missing_export}

      error ->
        error
    end
  end

  defp with_bindings(prepared, mode, consume), do: with_bindings(prepared, mode, nil, consume)

  defp with_bindings(_prepared, mode, _previous, consume) when mode in [:direct, :control],
    do: consume.(%{})

  defp with_bindings(prepared, :discover, previous, consume) do
    previous_count = if previous, do: length(previous.occurrences), else: 0
    bytes = 4_096 + 2_048 * length(prepared.occurrences) + 512 * previous_count

    with {:ok, receipt} <- Store.reserve_resource(prepared.opts, :analysis, bytes) do
      try do
        collect_bindings(prepared, previous, fn bindings ->
          with :ok <- keep_bindings(prepared.opts, receipt, bytes, map_size(bindings)),
               do: consume.(bindings)
        end)
      after
        Store.release_resource(receipt)
      end
    end
  end

  # An entry of the bindings, and what is worth a collection of the heap.
  @binding_bytes 192
  @collected_bytes 1_048_576

  # The results of the callbacks end here. Only the targets that they gave stay.
  defp keep_bindings(_opts, _receipt, bytes, _count) when bytes < @collected_bytes, do: :ok

  defp keep_bindings(opts, receipt, _bytes, count) do
    :erlang.garbage_collect()
    Store.narrow_resource(opts, receipt, 4_096 + @binding_bytes * count)
  end

  defp collect_bindings(prepared, previous, consume) do
    key = {__MODULE__, make_ref()}
    reused = reusable_bindings(prepared, previous)
    Process.put(key, reused)

    try do
      prepared = pending_callbacks(prepared, reused)

      result =
        Prepared.emit_bound(prepared, &Dispatcher.dispatch/2, fn occurrence, raw ->
          target = accepted_target(raw)
          Process.put(key, Map.put(Process.get(key), occurrence.id, target))
          :ok
        end)

      case result do
        {:error, _} = error -> error
        _results -> consume.(Process.get(key))
      end
    after
      Process.delete(key)
    end
  end

  defp reusable_bindings(_prepared, nil), do: %{}

  defp reusable_bindings(prepared, previous) do
    indexed = Map.new(previous.occurrences, &{&1.id, &1})

    Enum.reduce(prepared.occurrences, %{}, fn occurrence, found ->
      reuse_binding(occurrence, indexed[occurrence.id], found)
    end)
  end

  defp reuse_binding(_occurrence, nil, found), do: found

  defp reuse_binding(occurrence, old, found) do
    if %{old | target: nil} === occurrence,
      do: Map.put(found, occurrence.id, old.target),
      else: found
  end

  defp pending_callbacks(%{groups: []} = prepared, _reused), do: prepared

  defp pending_callbacks(prepared, reused) do
    members =
      Map.new(prepared.callback_members, fn {id, ids} ->
        {id, Enum.reject(ids, &Map.has_key?(reused, &1))}
      end)

    %{
      prepared
      | groups: pending_groups(prepared.groups, members, reused),
        callback_members: members
    }
  end

  defp pending_groups(groups, members, reused) do
    Enum.flat_map(groups, fn
      {:entry, id} = group ->
        if pending_member?(id, members, reused), do: [group], else: []

      {:element, ids, children} ->
        [
          {:element, Enum.filter(ids, &pending_member?(&1, members, reused)),
           pending_groups(children, members, reused)}
        ]
    end)
  end

  defp pending_member?(id, members, reused),
    do: Map.get(members, id, if(Map.has_key?(reused, id), do: [], else: [id])) != []

  defp accepted_target({:ok, %{target_handle: target}}) when is_reference(target), do: target
  defp accepted_target(_result), do: nil
end

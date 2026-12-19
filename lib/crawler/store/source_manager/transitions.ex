defmodule Crawler.Store.SourceManager.Transitions do
  @moduledoc false

  alias Crawler.Frontier.Ring
  alias Crawler.Store.Authority
  alias Crawler.Store.DecodedSource
  alias Crawler.Store.Holds
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained
  alias Crawler.Store.SourceCache
  alias Crawler.Store.SourceManager.Core

  @bounds %{max_visits: 1, max_effects: 10}
  @decoded_bounds %{max_visits: 1, max_effects: 1}

  def source(state, opts) do
    case state.scheduler.representations[opts[:representation_id]] do
      %{source: %{value: response} = source} ->
        revision = Req.Response.get_private(response, :crawler_source_revision)

        cond do
          revision !== opts[:source_revision] -> {:error, :source_superseded}
          evicting?(state, source, revision) -> :private
          true -> {:ok, source}
        end

      %{source: nil} ->
        :private

      %{source: %{staged: _}} ->
        :private

      _ ->
        {:error, :source_retired}
    end
  end

  def ensure(state, _opts, %{lexical: id}), do: {:ok, id, state}

  def ensure(state, opts, source) do
    caps = %{
      slots: min(opts.max_interpretations, state.scheduler.frontier.limits.max_interpretations),
      waiters: min(opts.max_pending, state.scheduler.frontier.limits.max_pending),
      key_bytes: min(opts.max_frontier_bytes, opts.max_analysis_bytes)
    }

    id = opts.source_revision

    with {:ok, cache} <-
           SourceCache.new(id, caps, %{retained_bytes: 4096, workspace_bytes: 4096}),
         {:ok, run_bytes} <-
           Retained.bytes({opts.scope, opts.generation}, opts.max_frontier_bytes),
         cleanup = SourceCache.cleanup_workspace(cache),
         workspace_growth = max(cleanup - state.source_cache_workspace, 0),
         root = Core.root_host() + run_bytes,
         bytes = Core.charge(cache, root, Ring.new()),
         {:ok, state} <- Core.transfer(state, opts, bytes + workspace_growth) do
      row = %{
        cache: cache,
        run: {opts.scope, opts.generation},
        representation: opts.representation_id,
        charge: bytes,
        root_charge: root,
        decoded: nil,
        retired?: false,
        receipts: [],
        links: Ring.new(),
        ended: Ring.new()
      }

      representation = state.scheduler.representations[opts.representation_id]
      representation = %{representation | source: Map.put(source, :lexical, id)}

      scheduler = %{
        state.scheduler
        | representations:
            Map.put(state.scheduler.representations, opts.representation_id, representation)
      }

      state = %{
        state
        | scheduler: scheduler,
          source_caches: Map.put(state.source_caches, id, row),
          source_cache_order: Ring.put(state.source_cache_order, id),
          source_cache_workspace: max(state.source_cache_workspace, cleanup)
      }

      {:ok, id, Core.account_run(state, row.run, bytes)}
    end
  end

  def ensure_decoded(state, id, opts) do
    row = state.source_caches[id]
    if row.decoded, do: {:ok, state}, else: create_decoded(state, id, row, opts)
  end

  def command(state, id, command, opts), do: command(state, id, :cache, command, opts)

  def command(state, id, cell, command, opts) do
    case state.source_caches[id] do
      nil -> {{:error, :source_retired}, state}
      row -> transition(state, id, row, cell, command, opts)
    end
  end

  defp evicting?(_state, %{lexical: _}, _revision), do: false
  defp evicting?(state, _source, revision), do: Map.has_key?(state.source_caches, revision)

  defp create_decoded(state, id, row, opts) do
    caps = %{
      pending: min(opts.max_pending, state.scheduler.frontier.limits.max_pending),
      context_bytes: Crawler.Limits.decoded_context(opts)
    }

    quote = %{retained_bytes: 0, workspace_bytes: DecodedSource.context_workspace()}
    context = Core.decode_context(opts)

    with {:ok, price} <- DecodedSource.requirements_new(id, context, caps, quote),
         prepaid = %{quote | retained_bytes: price.retained_bytes},
         cleanup = DecodedSource.cleanup_workspace_for_caps(caps),
         growth = price.retained_bytes + max(cleanup - state.source_cache_workspace, 0),
         {:ok, state} <- Core.transfer(state, opts, growth) do
      {:ok, decoded} = DecodedSource.new(id, context, caps, prepaid)
      next = %{row | decoded: decoded, charge: row.charge + price.retained_bytes}
      state = Core.update(state, id, fn _ -> next end)
      state = %{state | source_cache_workspace: max(state.source_cache_workspace, cleanup)}
      {:ok, Core.account_run(state, row.run, price.retained_bytes)}
    else
      {{:error, _} = error, state} -> {error, state}
      {:error, _} = error -> {error, state}
    end
  end

  defp transition(state, id, row, cell, command, opts) do
    quote_bytes =
      if opts,
        do: max(state.source_cache_workspace, cell_workspace(cell)),
        else: state.source_cache_workspace

    case Core.reserve_workspace(state, opts, quote_bytes - state.source_cache_workspace) do
      {:ok, quote_ref, state} ->
        {reply, state} = price_transition(state, id, row, cell, command, opts, quote_bytes)
        {reply, Core.defer_workspace(state, quote_ref)}

      {error, state} ->
        {error, state}
    end
  end

  defp price_transition(state, id, row, cell, command, opts, quote_bytes) do
    quote = %{retained_bytes: 0, workspace_bytes: quote_bytes}

    case cell_module(cell).requirements(row[cell], command, cell_bounds(cell), quote) do
      {:ok, price} ->
        case Core.reserve_workspace(state, opts, max(price.workspace_bytes - quote_bytes, 0)) do
          {:ok, extra_ref, state} ->
            {result, state} = funded_transition(state, id, row, cell, command, opts, price)
            {result, Core.defer_workspace(state, extra_ref)}

          {error, state} ->
            {error, state}
        end

      error ->
        {error, state}
    end
  end

  defp funded_transition(state, id, row, cell, command, opts, price) do
    growth =
      price.retained_bytes +
        if(price.retained_bytes > 0, do: cell_growth(cell), else: 0) +
        link_growth(row, command)

    case Core.transfer(state, opts, growth) do
      {:ok, state} ->
        prepaid = %{retained_bytes: price.retained_bytes, workspace_bytes: price.workspace_bytes}

        {result, cache, effects, _stats} =
          cell_module(cell).transition(row[cell], command, cell_bounds(cell), prepaid)

        if live_execution?(state, opts) do
          finish_transition(
            state,
            id,
            Map.put(row, cell, cache),
            cell,
            command,
            result,
            effects,
            growth
          )
        else
          {{:error, :stale}, Core.defer_refund(state, growth)}
        end

      {:error, reason} ->
        {{:error, reason}, state}

      {error, state} ->
        {error, state}
    end
  end

  defp live_execution?(_state, nil), do: true

  defp live_execution?(state, opts) do
    case state.executions[opts.execution_lease] do
      %{worker: worker} -> Authority.execution_current?(opts.execution_lease, worker)
      _ -> false
    end
  end

  defp finish_transition(state, id, row, cell, command, result, effects, growth) do
    case adopt_publication(state, command, publication_result(cell, result)) do
      {:ok, state} ->
        {state, row} = transition_link(state, id, row, cell, command, result)
        row = published(row, command, publication_result(cell, result))
        next = %{row | charge: Core.row_charge(row)}
        state = Core.update(state, id, fn _ -> next end)
        delta = next.charge - row.charge
        state = Core.account_run(state, row.run, delta)
        state = Core.defer_refund(state, growth - max(delta, 0))
        state = transition_effects(state, id, command, result, effects)

        state =
          if match?({:publish, _, _}, command) and publication_result(cell, result) == :published,
            do: Core.schedule(state, id),
            else: state

        {result, state}

      error ->
        {error, Core.defer_refund(state, growth)}
    end
  end

  defp cell_module(:cache), do: SourceCache
  defp cell_module(:decoded), do: DecodedSource
  defp cell_bounds(:cache), do: @bounds
  defp cell_bounds(:decoded), do: @decoded_bounds
  defp cell_workspace(:cache), do: 98_304
  defp cell_workspace(:decoded), do: DecodedSource.context_workspace()
  defp cell_growth(:cache), do: Core.slot_host() + Core.waiter_host()
  defp cell_growth(:decoded), do: 0
  defp publication_result(:decoded, :ok), do: :published
  defp publication_result(_, result), do: result

  defp link_growth(row, {:acquire, _, _, lease, _}),
    do: if(Map.has_key?(row.links.members, lease), do: 0, else: Core.lease_host())

  defp link_growth(_row, _command), do: 0

  defp transition_effects(state, _id, {:publish, _, _}, {:error, _}, effects) do
    Enum.reduce(effects, state, fn {:release, ref}, state -> Core.defer_release(state, ref) end)
  end

  defp transition_effects(state, id, _command, _result, effects),
    do: Enum.reduce(effects, state, &effect(&1, &2, id))

  defp adopt_publication(state, {:publish, _, entry}, :published) do
    refs = Enum.uniq([entry.copy_receipt | entry.retained_receipts ++ entry.backing_receipts])

    result =
      Enum.reduce_while(refs, {:ok, state.resources, []}, fn ref, {:ok, resources, effects} ->
        case Resources.adopt(resources, ref, self()) do
          {:ok, resources, next} -> {:cont, {:ok, resources, effects ++ next}}
          {error, _, _} -> {:halt, error}
        end
      end)

    case result do
      {:ok, resources, effects} ->
        {_, state} = ResourceManager.transition(state, {:ok, resources, effects})
        {:ok, Enum.reduce(refs, state, &ResourceManager.hold(&2, &1, :source_cache))}

      error ->
        error
    end
  end

  defp adopt_publication(state, _command, _result), do: {:ok, state}

  defp published(row, {:publish, _, entry}, :published) do
    refs = [entry.copy_receipt | entry.retained_receipts ++ entry.backing_receipts]
    %{row | receipts: Enum.uniq(refs ++ row.receipts)}
  end

  defp published(row, _command, _result), do: row

  defp effect({:release, ref}, state, _id) do
    last? = Holds.count(state.holds, ref, :source_cache) <= 1
    state = %{state | holds: Holds.drop(state.holds, ref, :source_cache)}
    if last?, do: Core.defer_release(state, ref), else: state
  end

  defp effect({:wake, target, lease, reason}, state, id) do
    state
    |> wake(lease, {:crawler_source_cache, id, target, lease, reason})
    |> Core.maybe_unlink(id, lease)
  end

  defp effect({:wake, id, target, lease, reason}, state, id) do
    state
    |> wake(lease, {:crawler_decoded_source, id, target, lease, reason})
    |> Core.maybe_unlink(id, lease)
  end

  defp wake(state, lease, message) do
    case state.executions[lease] do
      %{worker: worker} ->
        send(worker, message)
        ResourceManager.blocked(state, worker, false)

      _ ->
        state
    end
  end

  defp transition_link(state, id, row, _cell, {:acquire, _, _, lease, _}, result)
       when elem(result, 0) in [:compute, :decode, :waiting] do
    links = Ring.put(row.links, lease)
    ring = state.source_cache_leases |> Map.get(lease, Ring.new()) |> Ring.put(id)

    {%{state | source_cache_leases: Map.put(state.source_cache_leases, lease, ring)},
     %{row | links: links}}
  end

  defp transition_link(state, id, row, :cache, {:publish, {_, _, _, lease, _}, _}, :published),
    do: remove_unused_link(state, id, row, lease)

  defp transition_link(state, _id, row, _cell, _command, _result), do: {state, row}

  defp remove_unused_link(state, id, row, lease) do
    if Core.obligation?(row, lease),
      do: {state, row},
      else: Core.remove_link(state, id, row, lease)
  end
end

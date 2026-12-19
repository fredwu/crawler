defmodule Crawler.Store.SourceManager.Drain do
  @moduledoc false

  alias Crawler.Frontier.Ring
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.SourceManager.Core
  alias Crawler.Store.SourceManager.Transitions

  # Items that one turn cleans up.
  @drains 8

  def drain(state) do
    %{state | source_cache_scheduled?: false} |> drain_items(@drains) |> Core.schedule_pending()
  end

  def refund(state) do
    state = %{
      state
      | source_cache_bytes: state.source_cache_bytes - state.source_cache_refund,
        source_cache_refund: 0,
        source_cache_refund_scheduled?: false
    }

    state = refund_runs(state, 16)
    {refs, state} = take_releases(state, 16, [])
    state = Enum.reduce(refs, state, &release_deferred/2)

    if Ring.size(state.source_cache_releases) + Ring.size(state.source_cache_refund_runs) > 0,
      do: Core.defer_refund(state, 0),
      else: state
  end

  defp drain_items(state, 0), do: state

  defp drain_items(state, remaining) do
    case Ring.take(state.source_cache_pending) do
      :empty ->
        state

      {:ok, item, pending} ->
        %{state | source_cache_pending: pending}
        |> drain_item(item)
        |> drain_items(remaining - 1)
    end
  end

  defp drain_item(state, {:cache, id}) do
    case state.source_caches[id] do
      nil -> state
      row -> cleanup(state, id, row)
    end
  end

  defp drain_item(state, {:lease, lease}) do
    ring = Map.get(state.source_cache_leases, lease, Ring.new())

    case Ring.take(ring) do
      :empty ->
        state

      {:ok, id, _remaining} ->
        case state.source_caches[id] do
          nil ->
            Core.unlink(state, id, lease)

          _ ->
            state
            |> Core.update(id, &%{&1 | ended: Ring.put(&1.ended, {lease, :cache})})
            |> Core.schedule(id)
        end
    end
  end

  defp cleanup(state, id, %{retired?: true, cache: %{status: :live}}) do
    {_result, state} = Transitions.command(state, id, :retire, nil)
    Core.schedule(state, id)
  end

  defp cleanup(state, id, %{retired?: true, decoded: %{status: status}})
       when status != :retiring do
    {_result, state} = Transitions.command(state, id, :decoded, :retire, nil)
    Core.schedule(state, id)
  end

  defp cleanup(state, id, row) do
    case Ring.take(row.ended) do
      {:ok, {lease, cell}, ended} ->
        cleanup_lease(state, id, row, lease, cell, ended)

      :empty ->
        drain_cells(state, id, row)
    end
  end

  defp cleanup_lease(state, id, row, lease, cell, ended) do
    {result, state} = Transitions.command(state, id, cell, {:owner_down, lease}, nil)

    if result == :ok or match?({:done, _}, result) do
      ended =
        if cell == :cache and row.decoded, do: Ring.put(ended, {lease, :decoded}), else: ended

      state
      |> Core.update(id, &%{&1 | ended: ended})
      |> Core.maybe_unlink(id, lease)
      |> Core.schedule(id)
    else
      Core.schedule(state, id)
    end
  end

  defp drain_cells(state, id, row) do
    {result, state} = Transitions.command(state, id, {:drain, 1}, nil)

    cond do
      match?({:more, _}, result) -> Core.schedule(state, id)
      row.decoded -> drain_decoded(state, id, row)
      row.retired? -> drop_link(state, id)
      true -> state
    end
  end

  defp drain_decoded(state, id, row) do
    {result, state} = Transitions.command(state, id, :decoded, :drain, nil)

    cond do
      match?({:more, _}, result) -> Core.schedule(state, id)
      row.retired? -> drop_link(state, id)
      true -> state
    end
  end

  defp drop_link(state, id) do
    row = state.source_caches[id]

    case Ring.take(row.links) do
      :empty -> drop(state, id)
      {:ok, lease, _} -> state |> Core.maybe_unlink(id, lease) |> Core.schedule(id)
    end
  end

  defp drop(state, id) do
    row = state.source_caches[id]

    state = %{
      state
      | source_caches: Map.delete(state.source_caches, id),
        source_cache_due: Map.delete(state.source_cache_due, id),
        source_cache_order: Ring.delete(state.source_cache_order, id)
    }

    state = Core.account_run(state, row.run, -row.charge)

    if map_size(state.source_caches) == 0 do
      bytes = state.source_cache_workspace
      Core.defer_refund(%{state | source_cache_workspace: 0, source_cache_looks: %{}}, bytes)
    else
      state
    end
  end

  defp release_deferred(ref, state) do
    case Map.pop(state.source_cache_workspaces, ref) do
      {nil, _} ->
        ResourceManager.release_owner(state, ref)

      {worker, workspaces} ->
        state = %{state | source_cache_workspaces: workspaces}

        {_, state} =
          ResourceManager.transition(state, Resources.release(state.resources, ref, self()))

        {_, state} =
          ResourceManager.transition(state, Resources.release(state.resources, ref, worker))

        state
    end
  end

  defp take_releases(state, 0, refs), do: {refs, state}

  defp take_releases(state, left, refs) do
    case Ring.take(state.source_cache_releases) do
      :empty ->
        {refs, state}

      {:ok, ref, rest} ->
        take_releases(%{state | source_cache_releases: rest}, left - 1, [ref | refs])
    end
  end

  defp refund_runs(state, 0), do: state

  defp refund_runs(state, left) do
    case Ring.take(state.source_cache_refund_runs) do
      :empty ->
        state

      {:ok, run, ring} ->
        {bytes, pending} = Map.pop(state.source_cache_run_refunds, run)
        remaining = state.source_cache_run_bytes[run] - bytes

        runs =
          if remaining == 0,
            do: Map.delete(state.source_cache_run_bytes, run),
            else: Map.put(state.source_cache_run_bytes, run, remaining)

        state = %{
          state
          | source_cache_run_bytes: runs,
            source_cache_run_refunds: pending,
            source_cache_refund_runs: ring,
            source_cache_bytes: state.source_cache_bytes - bytes
        }

        refund_runs(state, left - 1)
    end
  end
end

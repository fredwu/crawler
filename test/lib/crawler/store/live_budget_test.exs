defmodule Crawler.Store.LiveBudgetTest do
  use ExUnit.Case, async: true

  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.State

  @run {"live-budget", {:generation, "live-budget"}}

  test "arena growth sees external bytes charged earlier in the same turn" do
    {state, arena, lease} = elastic_state(1_000_000, 1_000_000)

    state = transition(state, reserve(state, arena, lease, 300_000))

    # Bytes charged outside the ledger grow, then the arena grows, in one turn.
    stale = ResourceManager.ledger(state)
    state = %{state | cookie_bytes: state.cookie_bytes + 400_000}

    assert {{:error, {:limit, :max_retained_bytes}}, _, _} =
             Resources.reserve(ResourceManager.ledger(state), arena, lease, :scratch, 250_000)

    # The budget read before the external charge would have allowed it.
    assert {{:ok, _}, _, _} = Resources.reserve(stale, arena, lease, :scratch, 250_000)

    state = transition(state, reserve(state, arena, lease, 100_000))
    assert state.resources.used + state.cookie_bytes <= state.resources.limit
  end

  test "arena growth sees a run's external bytes charged earlier in the same turn" do
    {state, arena, lease} = elastic_state(1_000_000, 600_000)
    state = %{state | source_cache_run_bytes: %{@run => 300_000}}

    assert {{:error, {:limit, :max_retained_bytes}}, _, _} = reserve(state, arena, lease, 250_000)
    state = transition(state, reserve(state, arena, lease, 200_000))
    run = state.resources.runs[@run]
    assert run.used + state.source_cache_run_bytes[@run] <= run.limit
  end

  test "an up-to reservation the budget cannot fully pay takes a useful share or waits" do
    {state, arena, lease} = elastic_state(1_000_000, 1_000_000)

    # Room left for a large growth: 600 KB free minus the eighth kept for
    # small reservations. That is at least an eighth of the budget, so it is granted.
    state = %{state | cookie_bytes: 400_000}

    assert {{:ok, _receipt, capacity}, _, _} =
             Resources.reserve_up_to(
               ResourceManager.ledger(state),
               arena,
               lease,
               :analysis,
               900_000,
               nil
             )

    assert capacity < 900_000
    assert capacity > div(1_000_000, 8)

    # Less than an eighth of the budget remains for it: the caller waits instead.
    state = %{state | cookie_bytes: 800_000}

    assert {{:error, {:limit, :max_retained_bytes}}, _, _} =
             Resources.reserve_up_to(
               ResourceManager.ledger(state),
               arena,
               lease,
               :analysis,
               900_000,
               nil
             )
  end

  defp elastic_state(limit, run_limit) do
    lease = make_ref()

    {{:ok, arena}, resources, _effects} =
      Resources.acquire(Resources.new(max_retained_bytes: limit), @run, lease, self(), 0,
        arena_cap: limit,
        max_retained_bytes: run_limit
      )

    state = %State{
      incarnation: make_ref(),
      scheduler: Crawler.Store.Scheduler.new(),
      resources: resources
    }

    {state, arena, lease}
  end

  defp reserve(state, arena, lease, bytes),
    do: Resources.reserve(ResourceManager.ledger(state), arena, lease, :scratch, bytes)

  defp transition(state, {{:ok, _receipt}, resources, _effects}),
    do: %{state | resources: %{resources | budget: nil}}
end

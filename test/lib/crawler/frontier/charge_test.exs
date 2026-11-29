defmodule Crawler.Frontier.ChargeTest do
  use ExUnit.Case, async: true

  alias Crawler.Frontier
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.Job
  alias Crawler.Job.Identity
  alias Crawler.Options
  alias Crawler.Store.Scheduler

  setup do
    scope = make_ref()
    %{scope: scope, generation: {make_ref(), scope, make_ref()}}
  end

  test "a waiting job is charged at least what the frontier and the scheduler keep", c do
    for count <- [1, 64, 512] do
      before = admit(Scheduler.new(), c, 1..count)
      state = admit(before, c, (count + 1)..(count + 32))
      kept = size(state) - size(before)
      charged = Frontier.bytes(state.frontier)
      previous = Frontier.bytes(before.frontier)

      assert charged.metadata + charged.payload - previous.metadata - previous.payload >= kept
    end
  end

  test "a settled job is charged at least what the frontier and the scheduler keep", c do
    key = {c.scope, c.generation}
    before = settle(admit(Scheduler.new(), c, 1..64), key)
    state = settle(admit(Scheduler.new(), c, 1..96), key)

    charged = Frontier.bytes(state.frontier).metadata - Frontier.bytes(before.frontier).metadata
    assert Frontier.bytes(state.frontier).payload == 0
    assert charged >= size(state) - size(before)
  end

  test "six hundred waiting jobs with default options fit the default frontier", c do
    state = admit(Scheduler.new(), c, 1..600)
    assert Frontier.pending(state.frontier, {c.scope, c.generation}) == 600
  end

  test "the jobs of a run hold one interpretation context, which the first pays", c do
    key = {c.scope, c.generation}
    context = Map.new(1..60, &{&1, "value #{&1}"})

    {first, state} = admit_job(Frontier.new(), c, 1, context)
    {second, state} = admit_job(state, c, 2, copy(context))
    {other, state} = admit_job(state, c, 3, Map.put(context, 1, "other"))

    charge = &state.jobs[&1.id].charge.metadata
    assert charge.(second) < charge.(first)
    assert charge.(other) > charge.(second)

    held = state.runs[key].contexts
    assert map_size(held) == 2
    {_key, _representation, {_url, shared}, _kind} = state.jobs[second.id].identity_key
    assert :erts_debug.same(shared, held[context])
  end

  # Each job comes in its own message, so jobs share nothing.
  defp admit(state, c, range) do
    Enum.reduce(range, state, fn n, state ->
      {opts, prepared} = request(c, n)
      {:accepted, _target, state} = Scheduler.admit(state, opts, prepared)
      state
    end)
  end

  defp request(c, n) do
    opts =
      Options.assign_defaults(%{
        scope: c.scope,
        generation: c.generation,
        queue: self(),
        url: "https://charge.test/some/longer/path/to/page-#{n}",
        site: "https://charge.test/",
        save_to: "/Users/someone/archives/charge",
        cookie_proof: nil,
        req_options: []
      })

    {:ok, prepared} = Crawler.Fetcher.Requester.prepare(Map.drop(opts, [:scope, :generation]))
    copy({opts, PreparedRequest.bind_cookie_proof(prepared, make_ref())})
  end

  defp admit_job(state, c, n, context) do
    url = "https://charge.test/#{n}"

    job =
      Job.new(:fetch, {c.scope, c.generation, self()}, %{logical_key: url, opts: %{}})

    identity = %Identity{representation: make_ref(), interpretation: {url, context}}

    {:accepted, job, state} =
      Frontier.admit(state, job, identity, %{metadata: 0, payload: 0})

    {job, state}
  end

  defp settle(state, key) do
    {:retired, frontier} = Frontier.retire_run(state.frontier, key)
    %{state | frontier: settle_all(frontier, key)}
  end

  defp settle_all(frontier, key) do
    case Frontier.settle_batch(frontier, key) do
      {:more, _ids, frontier} -> settle_all(frontier, key)
      {:done, _ids, frontier} -> frontier
    end
  end

  defp size(state), do: 8 * :erts_debug.size(state)

  defp copy(term) do
    send(self(), {:copied, term})
    assert_receive {:copied, copied}
    copied
  end
end

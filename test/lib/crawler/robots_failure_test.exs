defmodule Crawler.RobotsFailureTest do
  use ExUnit.Case, async: true

  alias Crawler.Robots
  alias Crawler.Store
  alias Crawler.StoreInspection

  @origin "https://robots-failure.test"

  setup do
    scope = make_ref()
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{scope: scope, generation: generation, replies: start_supervised!({Agent, fn -> [] end})}
  end

  test "a local failure blocks its page but is not kept for the origin", c do
    reply(c, [%RuntimeError{message: "local step"}, Req.Response.new(status: 404)])

    assert permitted(c) == {:ok, false}
    assert receipts(c) == %{}
    assert permitted(c) == {:ok, true}
  end

  for {name, failure} <- [
        transport: Macro.escape(%Req.TransportError{reason: :econnrefused}),
        response: Macro.escape(Req.Response.new(status: 503))
      ] do
    test "a remote #{name} failure is kept, and its kept entry is charged", c do
      reply(c, [unquote(failure), Req.Response.new(status: 404)])

      assert permitted(c) == {:ok, false}
      assert permitted(c) == {:ok, false}
      assert %{@origin => receipt} = receipts(c)
      assert held(receipt) > byte_size(@origin)
    end
  end

  test "an expired failure returns its charge before its origin is asked again", c do
    reply(c, [Req.Response.new(status: 503), Req.Response.new(status: 404)])

    assert permitted(c, robots_failure_ttl: 200) == {:ok, false}
    assert %{@origin => failure} = receipts(c)
    Crawler.TestHelpers.wait(fn -> assert receipts(c) == %{} end)
    assert permitted(c, robots_failure_ttl: 1) == {:ok, true}
    assert %{@origin => rules} = receipts(c)
    assert rules != failure
    assert held(failure) == 0

    Store.dispose_scope(c.scope)
    :sys.get_state(Store)
    assert receipts(c) == %{}
    assert held(rules) == 0
  end

  test "a kept failure and its charge end with its time, without another request", c do
    reply(c, [Req.Response.new(status: 503)])
    assert permitted(c, robots_failure_ttl: 200) == {:ok, false}
    assert %{@origin => receipt} = receipts(c)
    Crawler.TestHelpers.wait(fn -> assert receipts(c) == %{} end)
    assert held(receipt) == 0
    refute :sys.get_state(Store).robots_timers[receipt]
    refute Map.has_key?(:sys.get_state(Store).robots, c.scope)
  end

  test "the time of a replaced failure does not end its replacement", c do
    reply(c, [Req.Response.new(status: 503), Req.Response.new(status: 404)])
    assert permitted(c, robots_failure_ttl: 200) == {:ok, false}
    assert %{@origin => failure} = receipts(c)
    Crawler.TestHelpers.wait(fn -> assert receipts(c) == %{} end)
    assert permitted(c) == {:ok, true}
    assert %{@origin => rules} = receipts(c)

    send(Store, {:expire_robots, {c.scope, c.generation}, @origin, failure})
    :sys.get_state(Store)
    assert %{@origin => ^rules} = receipts(c)
  end

  test "a time that no timer can represent keeps the failure and the Store", c do
    store = Process.whereis(Store)
    reply(c, [Req.Response.new(status: 503)])
    assert permitted(c, robots_failure_ttl: 10_000_000_000_000_000) == {:ok, false}
    assert permitted(c) == {:ok, false}
    assert %{@origin => receipt} = receipts(c)

    # A timer that ends before the failure does waits again.
    first = :sys.get_state(Store).robots_timers[receipt]
    assert is_integer(Process.cancel_timer(first))
    send(Store, {:expire_robots, {c.scope, c.generation}, @origin, receipt})
    assert %{@origin => ^receipt} = receipts(c)
    assert Process.whereis(Store) == store

    next = :sys.get_state(Store).robots_timers[receipt]
    assert next != first
    Store.dispose_scope(c.scope)
    Crawler.TestHelpers.wait(fn -> refute :sys.get_state(Store).robots_timers[receipt] end)
    assert Process.read_timer(next) == false
  end

  test "a failure that its scope's disposal ends leaves no timer", c do
    reply(c, [Req.Response.new(status: 503)])
    assert permitted(c, robots_failure_ttl: 100_000) == {:ok, false}
    assert %{@origin => receipt} = receipts(c)
    timer = :sys.get_state(Store).robots_timers[receipt]
    assert is_reference(timer)

    Store.dispose_scope(c.scope)
    Crawler.TestHelpers.wait(fn -> refute :sys.get_state(Store).robots_timers[receipt] end)
    assert Process.read_timer(timer) == false
    assert held(receipt) == 0
  end

  defp permitted(c, opts \\ []) do
    agent = c.replies

    adapter = fn request ->
      {request, Agent.get_and_update(agent, fn [reply | rest] -> {reply, rest} end)}
    end

    opts
    |> Map.new()
    |> Map.merge(%{
      url: @origin <> "/page",
      scope: c.scope,
      generation: c.generation,
      respect_robots: true,
      retries: 0,
      req_options: [adapter: adapter]
    })
    |> Robots.permitted_result()
  end

  defp reply(c, replies), do: Agent.update(c.replies, fn _ -> replies end)
  defp receipts(c), do: Map.get(StoreInspection.robots_receipts(), {c.scope, c.generation}, %{})

  defp held(receipt) do
    case :sys.get_state(Store).resources.receipts[receipt] do
      nil -> 0
      record -> record.actual
    end
  end
end

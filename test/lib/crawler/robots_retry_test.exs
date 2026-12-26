defmodule Crawler.RobotsRetryTest do
  use ExUnit.Case, async: true

  import Crawler.TestHelpers

  alias Crawler.Fetcher.Retryable
  alias Crawler.Robots
  alias Crawler.Store
  alias Crawler.StoreInspection

  @origin "https://robots-retry.test"

  defmodule OneMoreRetrier do
    @moduledoc false
    @behaviour Crawler.Fetcher.Retrier.Spec

    @impl true
    def perform(fetch_url, opts) do
      first = fetch_url.()
      send(opts.observer, {:first_attempt, opts.url, first})
      fetch_url.()
    end
  end

  defmodule OddRetrier do
    @moduledoc false
    @behaviour Crawler.Fetcher.Retrier.Spec

    @impl true
    def perform(fetch_url, _opts) do
      fetch_url.()
      :gave_up
    end
  end

  setup do
    scope = unique_scope("robots-retry")
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{scope: scope, generation: generation}
  end

  test "a crawl completes when robots.txt answers after a server error", c do
    answers = %{
      "/robots.txt" => [status(503), status(404)],
      "/page" => [Req.Response.new(status: 200, body: "page")]
    }

    {:ok, opts} =
      start_crawl(@origin <> "/page",
        scope: c.scope,
        store: Store,
        workers: 1,
        retries: 1,
        retry_base_delay: 0,
        req_options: [adapter: adapter(answers)]
      )

    await_idle(opts)
    assert Store.find_processed({@origin <> "/page", c.scope}).body == "page"
    assert {:ok, %{state: :succeeded}} = Crawler.run_status(opts)
    assert asked() == ["/robots.txt", "/robots.txt", "/page"]
  end

  for status <- [408, 429] do
    test "a #{status} is retried, and allows the origin when it is final", c do
      assert permitted(c, List.duplicate(status(unquote(status)), 3)) == {:ok, true}
      assert length(asked()) == 3
      assert permitted(c, []) == {:ok, true}
    end
  end

  test "another 4xx allows the origin without a retry", c do
    for status <- [400, 401, 403, 404, 410] do
      Store.dispose_scope(c.scope)
      run = %{c | generation: Store.generation(c.scope)}
      assert permitted(run, [status(status)]) == {:ok, true}
      assert asked() == ["/robots.txt"]
    end
  end

  test "a failure is kept only when its retries have ended", c do
    test = self()

    sleep = fn _delay ->
      send(test, {:between, Map.keys(kept(c)), reservations(c)})
    end

    assert permitted(c, List.duplicate(status(503), 3), retry_sleep: sleep) == {:ok, false}
    assert length(asked()) == 3
    assert_received {:between, [], []}
    assert_received {:between, [], []}
    refute_received {:between, _kept, _reservations}

    assert %{@origin => receipt} = kept(c)
    assert reservations(c) == [receipt]
    assert permitted(c, []) == {:ok, false}
  end

  test "a transport error is retried unless it is final", c do
    refused = %Req.TransportError{reason: :econnrefused}
    assert permitted(c, [refused, status(404)]) == {:ok, true}
    assert length(asked()) == 2

    Store.dispose_scope(c.scope)
    run = %{c | generation: Store.generation(c.scope)}
    assert permitted(run, [%Req.TransportError{reason: :nxdomain}]) == {:ok, false}
    assert length(asked()) == 1
  end

  test "the delay that robots.txt asks for is respected", c do
    test = self()
    busy = Req.Response.new(status: 503, headers: [{"retry-after", "7"}])

    assert permitted(c, [busy, status(404)], retry_sleep: &send(test, {:slept, &1})) ==
             {:ok, true}

    assert_received {:slept, 7_000}
  end

  test "every attempt counts against the control byte budget", c do
    answers = [
      Req.Response.new(status: 503, body: "busy"),
      Req.Response.new(status: 200, body: "User-agent: *")
    ]

    assert permitted(c, answers, max_control_bytes: 16) ==
             {:error, {:limit, :max_control_bytes}}

    assert kept(c) == %{}
    Store.dispose_scope(c.scope)
    run = %{c | generation: Store.generation(c.scope)}
    assert permitted(run, answers, max_control_bytes: 17) == {:ok, true}
  end

  test "a custom retrier sees robots.txt and its evidence", c do
    opts = [retrier: OneMoreRetrier, observer: self(), retries: 0]
    assert permitted(c, [status(503), status(404)], opts) == {:ok, true}

    assert_received {:first_attempt, "https://robots-retry.test/robots.txt",
                     {:error, %Retryable{status: 503, result: {:error, {:http_status, 503}}}}}

    assert length(asked()) == 2
  end

  test "an answer that no retry policy can give blocks the page, and is not kept", c do
    assert permitted(c, [status(404)], retrier: OddRetrier) == {:ok, false}
    assert kept(c) == %{}
    assert reservations(c) == []
  end

  # An adapter's failure with the same reason is retried.
  for {step, sent, result} <- [
        {:prepend_request_steps, 0, {:error, %Req.TransportError{reason: :timeout}}},
        {:append_response_steps, 1, {:ok, false}}
      ] do
    test "a failure that #{step} adds is neither retried nor kept", c do
      fail = fn result ->
        request = if is_tuple(result), do: elem(result, 0), else: result
        {request, %Req.TransportError{reason: :timeout}}
      end

      opts = [
        retry_sleep: fn _ -> flunk("retried") end,
        req_options: [plugins: [&apply(Req.Request, unquote(step), [&1, [fail: fail]])]]
      ]

      assert permitted(c, [status(404)], opts) == unquote(Macro.escape(result))
      assert length(asked()) == unquote(sent)
      assert kept(c) == %{}
    end
  end

  defp permitted(c, answers, extra \\ []) do
    {req_options, extra} = Keyword.pop(extra, :req_options, [])

    %{
      url: @origin <> "/page",
      scope: c.scope,
      generation: c.generation,
      respect_robots: true,
      retries: 2,
      retry_base_delay: 0,
      req_options: [adapter: adapter(%{"/robots.txt" => answers})] ++ req_options
    }
    |> Map.merge(Map.new(extra))
    |> Robots.permitted_result()
  end

  defp adapter(answers) do
    test = self()
    queue = start_supervised!({Agent, fn -> answers end}, id: make_ref())

    fn %{url: %{path: path}} = request ->
      send(test, {:asked, path})
      {request, Agent.get_and_update(queue, &pop_in(&1, [path, Access.at(0)]))}
    end
  end

  defp status(status), do: Req.Response.new(status: status)

  defp asked do
    receive do
      {:asked, path} -> [path | asked()]
    after
      0 -> []
    end
  end

  defp kept(c), do: Map.get(StoreInspection.robots_receipts(), {c.scope, c.generation}, %{})

  defp reservations(c) do
    for {ref, receipt} <- :sys.get_state(Store).resources.receipts,
        receipt.run == {c.scope, c.generation},
        do: ref
  end
end

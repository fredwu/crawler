defmodule Crawler.RobotsProvenanceTest do
  use ExUnit.Case, async: true

  alias Crawler.Fetcher.Requester
  alias Crawler.Robots
  alias Crawler.Store
  alias Crawler.StoreInspection

  @origin "https://robots-provenance.test"
  @failure %Req.TransportError{reason: :econnrefused}

  setup do
    scope = make_ref()
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{scope: scope, generation: generation}
  end

  # A request step that a response step adds runs in the redirect's next hop.
  defp failing_hop(request) do
    Req.Request.prepend_response_steps(request,
      add: fn {request, response} ->
        {Req.Request.append_request_steps(request, fail: &{&1, @failure}), response}
      end
    )
  end

  defp failing_response(request),
    do:
      Req.Request.append_response_steps(request, fail: fn {request, _} -> {request, @failure} end)

  defp replacing(request, test) do
    replace = fn {request, error} ->
      send(test, {:replaced, error})
      {request, @failure}
    end

    Req.Request.append_error_steps(request, replace: replace)
  end

  test "a request step's transport error in a hop that was not sent is not kept", c do
    answers = [redirect("/elsewhere"), Req.Response.new(status: 404)]

    assert {{:ok, false}, 1} = permitted(c, answers, &failing_hop/1)
    assert kept(c) == []
    assert {{:ok, true}, _sent} = permitted(c, [Req.Response.new(status: 404)])
  end

  test "a response step's transport error after a hop's response is not kept", c do
    assert {{:ok, false}, 1} = permitted(c, [Req.Response.new(status: 404)], &failing_response/1)
    assert kept(c) == []
    assert {{:ok, true}, _sent} = permitted(c, [Req.Response.new(status: 404)])
  end

  test "an error step's replacement of the adapter's failure is not kept", c do
    test = self()
    local = %RuntimeError{message: "local"}
    assert {{:ok, false}, 1} = permitted(c, [local], &replacing(&1, test))
    assert_received {:replaced, ^local}
    assert kept(c) == []
  end

  test "an adapter's failure that an error step only reads is kept", c do
    test = self()

    read =
      &Req.Request.append_error_steps(&1,
        read: fn {_request, error} = result ->
          send(test, {:read, error})
          result
        end
      )

    assert {{:ok, false}, 1} = permitted(c, [@failure], read)
    assert_received {:read, @failure}
    assert kept(c) == [@origin]
  end

  for {name, answers} <- [
        first: [Macro.escape(@failure)],
        redirected:
          quote do
            [redirect("/elsewhere"), unquote(Macro.escape(@failure))]
          end,
        protocol: [Macro.escape(%Req.HTTPError{protocol: :http2, reason: :unprocessed})]
      ] do
    test "an adapter's error in the #{name} hop is kept", c do
      answers = unquote(answers)
      sent = length(answers)
      assert {{:ok, false}, ^sent} = permitted(c, answers)
      assert kept(c) == [@origin]
      assert {{:ok, false}, 0} = permitted(c, [Req.Response.new(status: 404)])
    end
  end

  test "an origin's endless redirects are kept", c do
    assert {{:ok, false}, 6} = permitted(c, List.duplicate(redirect("/robots.txt"), 10))
    assert kept(c) == [@origin]
  end

  test "the documented error shape stays, with its provenance beside it", c do
    test = self()

    for {answers, plugin, transported?} <- [
          {[@failure], & &1, true},
          {[redirect("/next")], &failing_hop/1, false},
          {[Req.Response.new(status: 200)], &failing_response/1, false},
          {[%RuntimeError{message: "local"}], &replacing(&1, test), false}
        ] do
      request = fn -> %{opts(c, answers, plugin) | respect_robots: false} end
      {:ok, prepared} = Requester.prepare(request.())
      assert Requester.send(prepared) == {:error, {:transport, @failure}}

      {:ok, prepared} = Requester.prepare(request.())

      assert Requester.send_traced(prepared, %{}) ==
               {{:error, {:transport, @failure}}, transported?}
    end
  end

  # The answer, and how many requests the adapter saw.
  defp permitted(c, answers, plugin \\ & &1) do
    result = Robots.permitted_result(opts(c, answers, plugin))
    {result, sent(0)}
  end

  defp opts(c, answers, plugin) do
    test = self()
    queue = start_supervised!({Agent, fn -> answers end}, id: make_ref())

    adapter = fn request ->
      send(test, :sent)
      answer = Agent.get_and_update(queue, fn [answer | rest] -> {answer, rest} end)
      {request, answer}
    end

    %{
      url: @origin <> "/page",
      scope: c.scope,
      generation: c.generation,
      respect_robots: true,
      retries: 0,
      req_options: [adapter: adapter, plugins: [plugin]]
    }
  end

  defp redirect(path),
    do: Req.Response.new(status: 302, headers: %{"location" => [@origin <> path]})

  defp sent(count) do
    receive do
      :sent -> sent(count + 1)
    after
      0 -> count
    end
  end

  defp kept(c),
    do: StoreInspection.robots_receipts() |> Map.get({c.scope, c.generation}, %{}) |> Map.keys()
end

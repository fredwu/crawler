defmodule Crawler.Fetcher.BodyFundingTest do
  # Sync because a test narrows the Store-wide retained budget.
  use ExUnit.Case, async: false

  import Crawler.TestHelpers, only: [wait: 1]

  alias Crawler.Execution
  alias Crawler.Fetcher
  alias Crawler.Store
  alias Crawler.Store.ResourceManager

  @max_body 2_000_000
  # What the fetch layer reserves first, and the response structure beside it.
  @initial 65_536
  @overhead 16_384

  defmodule Filter do
    @moduledoc false
    @behaviour Crawler.Fetcher.UrlFilter.Spec

    def filter(_url, %{observer: test}) do
      send(test, {:filtered, Crawler.Fetcher.BodyFundingTest.response_capacity()})
      {:ok, true}
    end
  end

  defmodule LengthPort do
    @moduledoc false

    def fund_body(%{test: test}, capacity) do
      send(test, {:fund, capacity})
      :ok
    end

    def request(test) do
      Req.new(url: "https://funding.test/")
      |> Req.Request.register_options([:crawler_max_body])
      |> Req.Request.merge_options(crawler_max_body: 1_000_000)
      |> Req.Request.put_private(:crawler_execution_context, %{
        body_receipt: make_ref(),
        body_funded: 65_536,
        port: __MODULE__,
        streams?: true,
        test: test
      })
    end
  end

  setup do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{scope: scope, observer: self()}
  end

  test "an adapter that delivers the whole body runs with the body bound reserved", c do
    test = self()

    adapter = fn request ->
      send(test, {:adapter, response_capacity()})
      {request, response(:binary.copy("x", 1_500_000))}
    end

    run(c, [adapter: adapter], fn owned ->
      assert %Store.Page{body: body} = Fetcher.fetch(owned)
      assert byte_size(body) == 1_500_000
      :ok
    end)

    assert_received {:adapter, capacity}
    assert capacity == @max_body + @overhead
  end

  test "a plug adapter runs with the body bound reserved", c do
    test = self()

    plug = fn conn ->
      send(test, {:adapter, response_capacity()})
      conn |> Plug.Conn.put_resp_content_type("image/png") |> Plug.Conn.resp(200, "png")
    end

    run(c, [plug: plug], fn owned ->
      assert %Store.Page{body: "png"} = Fetcher.fetch(owned)
      :ok
    end)

    assert_received {:adapter, capacity}
    assert capacity == @max_body + @overhead
  end

  test "each hop reserves the bound, and review of the next hop does not hold it", c do
    test = self()

    adapter = fn request ->
      send(test, {:adapter, response_capacity()})

      case request.url.path do
        "/page" ->
          {request,
           Req.Response.put_header(%{response("moved") | status: 302}, "location", "/next")}

        "/next" ->
          {request, response("png")}
      end
    end

    run(c, [adapter: adapter], fn owned ->
      assert %Store.Page{body: "png"} = Fetcher.fetch(owned)
      :ok
    end)

    assert [@max_body + @overhead, @max_body + @overhead] == received(:adapter)
    assert List.last(received(:filtered)) == @initial + @overhead
  end

  test "a failed transport returns the bound that was reserved for it", c do
    test = self()

    adapter = fn request ->
      send(test, {:adapter, response_capacity()})
      {request, %Req.TransportError{reason: :nxdomain}}
    end

    run(c, [adapter: adapter], fn owned ->
      {:ok, receipt} = Store.reserve_resource(owned, :response, @initial + @overhead)
      {:ok, prepared} = Fetcher.Requester.prepare(owned)

      context = %{
        deadline: owned.crawler_deadline,
        execution_lease: owned.execution_lease,
        scope: owned.scope,
        generation: owned.generation,
        queue: owned.queue,
        body_receipt: receipt,
        body_funded: @initial
      }

      assert {:error, {:transport, _}} = Fetcher.Requester.send(prepared, context)
      assert response_capacity() == @initial + @overhead
      :ok
    end)

    assert_received {:adapter, capacity}
    assert capacity == @max_body + @overhead
  end

  test "a whole-body request waits for the bound before its adapter runs", c do
    test = self()
    limit = :sys.get_state(Store).resources.limit
    on_exit(fn -> :sys.replace_state(Store, &put_in(&1.resources.limit, limit)) end)

    adapter = fn request ->
      send(test, {:adapter, response_capacity()})
      {request, response("png")}
    end

    holder =
      spawn_link(fn ->
        Execution.run(%{scope: make_ref(), max_body: 1_024}, fn _owned ->
          send(test, :holding)

          receive do
            :done -> :ok
          end
        end)
      end)

    assert_receive :holding

    task =
      Task.async(fn ->
        run(c, [adapter: adapter], fn owned ->
          send(test, {:started, self()})

          receive do
            :fetch -> :ok
          end

          assert %Store.Page{body: "png"} = Fetcher.fetch(owned)
          :ok
        end)
      end)

    assert_receive {:started, executor}

    # Room for the rest of a fetch, but not for the bound.
    :sys.replace_state(Store, fn state ->
      ledger = ResourceManager.ledger(state)
      put_in(state.resources.limit, ledger.used + ledger.budget.global + 1_500_000)
    end)

    send(executor, :fetch)
    wait(fn -> assert waiting?(executor) end)
    refute_received {:adapter, _capacity}
    :sys.replace_state(Store, &put_in(&1.resources.limit, limit))
    assert_receive {:adapter, capacity}
    assert capacity == @max_body + @overhead
    assert Task.await(task) == :ok
    send(holder, :done)
  end

  # Either request fits alone. If both held their bound, neither could decode.
  test "whole-body requests that fit only one at a time both finish" do
    test = self()
    limit = :sys.get_state(Store).resources.limit
    on_exit(fn -> :sys.replace_state(Store, &put_in(&1.resources.limit, limit)) end)
    size = 3_600_000

    adapter = fn request ->
      send(test, {:adapter, self()})

      receive do
        :respond -> :ok
      end

      gzip = size |> :crypto.strong_rand_bytes() |> :zlib.gzip()
      {request, gzip |> response() |> Req.Response.put_header("content-encoding", "gzip")}
    end

    tasks =
      for index <- 1..2 do
        scope = make_ref()
        on_exit(fn -> Store.dispose_scope(scope) end)

        opts =
          Map.merge(options(%{scope: scope, observer: test}, "https://funding.test/#{index}"), %{
            max_body: 4_000_000,
            attempt_timeout: 10_000,
            req_options: [adapter: adapter]
          })

        Task.async(fn ->
          opts
          |> Crawler.Options.assign_defaults()
          |> Execution.run_job(fn owned ->
            send(test, {:started, self()})

            receive do
              :fetch -> :ok
            end

            case Fetcher.fetch(owned) do
              %Store.Page{body: body} -> byte_size(body)
              other -> other
            end
          end)
        end)
      end

    executors =
      for _ <- tasks do
        assert_receive {:started, executor}
        executor
      end

    :sys.replace_state(Store, fn state ->
      ledger = ResourceManager.ledger(state)
      put_in(state.resources.limit, ledger.used + ledger.budget.global + 10_500_000)
    end)

    Enum.each(executors, &send(&1, :fetch))
    assert_receive {:adapter, first}
    [other] = executors -- [first]
    both = overlapping(first, other)

    Enum.each(both, &send(&1, :respond))

    if length(both) == 1 do
      assert_receive {:adapter, second}, 8_000
      send(second, :respond)
    end

    assert Enum.map(tasks, &Task.await(&1, 15_000)) == [size, size]
  end

  test "a streaming adapter keeps the small first reservation until chunks arrive", c do
    test = self()

    url =
      serve(fn ->
        send(test, {:requested, self()})

        receive do
          :respond -> {"", "png"}
        end
      end)

    task =
      Task.async(fn ->
        run(c, url, [], fn owned ->
          send(test, {:executor, self()})
          assert %Store.Page{body: "png"} = Fetcher.fetch(owned)
          :ok
        end)
      end)

    assert_receive {:executor, executor}
    assert_receive {:requested, server}
    assert response_capacity(executor) == @initial + @overhead
    send(server, :respond)
    assert Task.await(task) == :ok
  end

  # Sizes below and above the first reservation, where the body must grow it.
  for size <- [1, 60_000, 65_536, 82_000, 150_000, 600_000, 1_999_999, 2_000_000],
      coding <- [:identity, :gzip] do
    test "a streamed #{coding} body of #{size} bytes is funded as it arrives and kept", c do
      size = unquote(size)
      test = self()

      url =
        serve(fn ->
          body = :crypto.strong_rand_bytes(size)
          send(test, {:sent, body})

          if unquote(coding) == :gzip,
            do: {"content-encoding: gzip\r\n", :zlib.gzip(body)},
            else: {"", body}
        end)

      grown = watch_growth(self())

      run(c, url, [], fn owned ->
        assert %Store.Page{body: body} = Fetcher.fetch(owned)
        send(test, {:kept, body})
        :ok
      end)

      :ok = :sys.remove(Store, grown)
      assert_received {:sent, body}
      assert_received {:kept, ^body}
      # The flattened copy is funded beside the chunks.
      if 2 * size > @initial, do: assert(Enum.max(received(:extended)) >= 2 * size + @overhead)
    end
  end

  test "a streamed body is funded by the length that it names, before the rest arrives", c do
    size = 1_500_000
    test = self()
    body = :crypto.strong_rand_bytes(size)
    url = serve(fn -> {"", body} end)
    grown = watch_growth(test)

    run(c, url, [], fn owned ->
      assert %Store.Page{body: ^body} = Fetcher.fetch(owned)
      :ok
    end)

    :ok = :sys.remove(Store, grown)
    # One growth pays the body and the copy that flattens it.
    assert received(:extended) == [2 * size + @overhead]
  end

  test "a body that arrives whole needs no copy, so its length reserves none" do
    request = LengthPort.request(self())
    body = :crypto.strong_rand_bytes(49_152)
    response = Req.Response.new(headers: [{"content-length", "49152"}])
    assert {:cont, acc} = Crawler.HTTP.Body.stream({:data, body}, {request, response})
    assert {_request, %Req.Response{body: ^body}} = Crawler.HTTP.Body.finish(acc)
    refute_received {:fund, _}
  end

  test "a body that arrives whole is funded exactly" do
    request = LengthPort.request(self())
    body = :crypto.strong_rand_bytes(80_000)
    response = Req.Response.new(headers: [{"content-length", "80000"}])
    assert {:cont, acc} = Crawler.HTTP.Body.stream({:data, body}, {request, response})
    assert_received {:fund, capacity}
    assert capacity == 80_000 + @overhead
    assert {_request, %Req.Response{body: ^body}} = Crawler.HTTP.Body.finish(acc)
    refute_received {:fund, _}
  end

  for {name, data} <- [
        list: quote(do: &[&1, ""]),
        part: quote(do: &binary_part(&1 <> "rest", 0, 80_000))
      ] do
    test "a body that arrives whole and needs a copy is funded with it (#{name})" do
      request = LengthPort.request(self())
      body = :crypto.strong_rand_bytes(80_000)
      response = Req.Response.new(headers: [{"content-length", "80000"}])
      data = unquote(data).(body)
      assert {:cont, acc} = Crawler.HTTP.Body.stream({:data, data}, {request, response})
      assert_received {:fund, capacity}
      assert capacity == 2 * 80_000 + @overhead
      assert {_request, %Req.Response{body: ^body}} = Crawler.HTTP.Body.finish(acc)
      refute_received {:fund, _}
    end
  end

  for {name, data} <- [
        part: quote(do: &binary_part(&1, 1_000, 80_000)),
        part_in_list: quote(do: &[binary_part(&1, 1_000, 80_000)]),
        list: quote(do: &[binary_part(&1, 1_000, 40_000), binary_part(&1, 41_000, 40_000)])
      ] do
    test "a chunk does not keep the buffer of its transport (#{name})" do
      request = LengthPort.request(self())
      buffer = :crypto.strong_rand_bytes(4_000_000)
      data = unquote(data).(buffer)
      stream = &Crawler.HTTP.Body.stream({:data, data}, {request, &1})
      assert {:cont, {_, response}} = stream.(Req.Response.new())
      assert_received {:fund, first}
      assert first >= 2 * 80_000 + @overhead
      assert {:cont, {_, response} = acc} = stream.(response)
      assert_received {:fund, second}
      assert second >= 3 * 80_000 + @overhead

      %{chunks: [[[], one], two]} = Req.Response.get_private(response, :crawler_body)
      assert Enum.map([one, two], &:binary.referenced_byte_size/1) == [80_000, 80_000]
      body = IO.iodata_to_binary([data, data])
      assert {_request, %Req.Response{body: ^body}} = Crawler.HTTP.Body.finish(acc)
    end
  end

  test "a chunk above the body bound is not copied" do
    request = LengthPort.request(self())
    data = [String.duplicate("x", 12_000_000)]

    assert {:halt, {request, _}} =
             Crawler.HTTP.Body.stream({:data, data}, {request, Req.Response.new()})

    refute_received {:fund, _}
    assert request
  end

  test "a length reserves exactly the body and its copy" do
    request = LengthPort.request(self())
    response = Req.Response.new(headers: [{"content-length", "49152"}])
    chunk = :crypto.strong_rand_bytes(1_000)
    assert {:cont, _} = Crawler.HTTP.Body.stream({:data, chunk}, {request, response})
    assert_received {:fund, capacity}
    assert capacity == 2 * 49_152 + @overhead
  end

  for {name, value} <- [negative: "-5", text: "many", two: "5, 6"] do
    test "a length that names no size (#{name}) leaves growth to the chunks" do
      request = LengthPort.request(self())
      response = Req.Response.new(headers: [{"content-length", unquote(value)}])
      assert {:cont, _} = Crawler.HTTP.Body.stream({:data, "chunk"}, {request, response})
      refute_received {:fund, _}
    end
  end

  test "a length above the body bound is left to the bound" do
    request = LengthPort.request(self())
    response = Req.Response.new(headers: [{"content-length", "999999999"}])
    assert {:cont, _} = Crawler.HTTP.Body.stream({:data, "chunk"}, {request, response})
    refute_received {:fund, _}
  end

  # The requests that run before the first one answers. The other one either
  # reaches its adapter or stays in a wait for credit.
  defp overlapping(first, other) do
    receive do
      {:adapter, ^other} -> [first, other]
    after
      50 -> if waiting?(other), do: [first], else: overlapping(first, other)
    end
  end

  defp waiting?(executor) do
    state = :sys.get_state(Store)
    state.resources.arenas[state.executions[state.execution_workers[executor]].arena].waiting?
  end

  defp watch_growth(test) do
    watch = fn
      nil, {:in, {:"$gen_call", _from, {:extend_resource, _, _, capacity}}}, _name ->
        send(test, {:extended, capacity})
        nil

      nil, _event, _name ->
        nil
    end

    :ok = :sys.install(Store, {watch, nil})
    on_exit(fn -> :sys.remove(Store, watch) end)
    watch
  end

  # Serves one request with the headers and body that `respond` returns.
  defp serve(respond) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listener)
      {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
      {headers, body} = respond.()

      # Two separate packets, so that the body arrives in more than one chunk.
      half = div(byte_size(body), 2)
      <<first::binary-size(half), rest::binary>> = body

      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\ncontent-type: image/png\r\nconnection: close\r\n",
        "content-length: #{byte_size(body)}\r\n#{headers}\r\n",
        first
      ])

      Process.sleep(20)
      :gen_tcp.send(socket, rest)

      :gen_tcp.close(socket)
    end)

    "http://127.0.0.1:#{port}/page"
  end

  @doc "The capacity of the uncommitted response receipt that `executor` holds."
  def response_capacity(executor \\ self()) do
    :sys.get_state(Store).resources.receipts
    |> Enum.filter(fn {_ref, record} ->
      record.kind == :response and is_nil(record.actual) and record.executor == executor
    end)
    |> Enum.map(fn {_ref, record} -> record.capacity end)
    |> Enum.max(fn -> 0 end)
  end

  defp run(c, url \\ "https://funding.test/page", req_options, callback) do
    opts = Map.put(options(c, url), :req_options, req_options)
    assert :ok = opts |> Crawler.Options.assign_defaults() |> Execution.run_job(callback)
  end

  defp options(c, url) do
    %{
      url: url,
      scope: c.scope,
      observer: c.observer,
      store: Store,
      url_filter: Filter,
      respect_robots: false,
      max_body: @max_body,
      retries: 0,
      interval: 0
    }
  end

  defp response(body),
    do: Req.Response.new(status: 200, headers: [{"content-type", "image/png"}], body: body)

  defp received(tag) do
    receive do
      {^tag, value} -> [value | received(tag)]
    after
      0 -> []
    end
  end
end

defmodule Crawler.HTTP.ConnectTest do
  use ExUnit.Case, async: true

  alias Crawler.Deadline
  alias Crawler.DirectRequest
  alias Crawler.HTTP.Pools
  alias Crawler.LoopbackServer
  alias Crawler.StubNetwork

  @first {93, 184, 216, 34}
  @second {93, 184, 216, 35}

  describe "addresses" do
    test "an address without a connection gives way to the next one" do
      port = serve("ok")

      for reason <- [:timeout, :econnrefused, :ehostunreach, :enetunreach, :etimedout] do
        network = network(%{@first => {:error, reason}, @second => {:ok, port}})
        assert {:ok, %{status: 200, body: "ok"}} = get([@first, @second], network)
        assert_received {:connect, @first, _left}
        assert_received {:connect, @second, _left}
        assert_received {:served, "/page"}
        refute_received {:served, _path}
      end
    end

    test "an unclear failure to connect does not give way" do
      network = network(%{@first => {:error, :closed}, @second => {:ok, serve("ok")}})
      assert failure(get([@first, @second], network)) == :closed
      refute_received {:connect, @second, _left}
    end

    test "a failure after the connection was made does not give way" do
      network = network(%{@first => {:ok, serve(:close)}, @second => {:ok, serve("ok")}})
      assert failure(get([@first, @second], network)) == :closed

      network = network(%{@first => {:ok, serve(:hold)}, @second => {:ok, serve("ok")}})
      options = [timeout: 60_000, req_options: [receive_timeout: 1]]
      assert failure(get([@first, @second], network, options)) == :timeout

      assert_received {:served, "/page"}
      assert_received {:served, "/page"}
      refute_received {:served, _path}
      refute_received {:connect, @second, _left}
    end

    test "all addresses share one limit, and a silent one leaves time for the next" do
      network = network(%{@first => {:error, :timeout}, @second => {:ok, serve("ok")}})
      assert {:ok, %{status: 200}} = get([@first, @second], network, timeout: 60_000)
      assert_received {:connect, @first, first}
      assert first <= 30_000
      assert_received {:connect, @second, second}
      assert second in 30_001..60_000

      network = network(%{@first => :silent, @second => :silent})
      assert failure(get([@first, @second], network, timeout: 20)) == :timeout
      assert_received {:connect, @first, first}
      assert first <= 10
      assert_received {:connect, @second, second}
      assert second <= 10
    end

    test "the last error is the result when no address accepts" do
      network = network(%{@first => {:error, :timeout}, @second => {:error, :econnrefused}})
      assert failure(get([@first, @second], network)) == :econnrefused
    end

    test "a name that starts to point to a private address is not connected to" do
      network = network(%{@first => {:ok, serve(:close)}})
      answers = :atomics.new(1, [])

      resolver = fn "example.com" ->
        if :atomics.add_get(answers, 1, 1) == 1, do: [@first], else: [{127, 0, 0, 1}]
      end

      assert failure(get(resolver, network)) == :closed
      assert_received {:connect, @first, _left}
      assert get(resolver, network) == {:error, {:ssrf_blocked, "example.com"}}
      refute_received {:connect, _address, _left}
    end

    test "requests with resolvers of their own each go to their own address" do
      port = serve("ok")
      network = network(%{@first => {:ok, port}, @second => {:ok, port}})

      for address <- [@first, @second] do
        assert {:ok, %{status: 200}} = get([address], network)
        assert_received {:connect, ^address, _left}
      end
    end
  end

  describe "the connect limit" do
    test "comes from the timeout of the request" do
      for {timeout, range} <- [{60_000, 30_001..60_000}, {30_000, 1..30_000}, {0, 0..0}] do
        network = network(%{@first => {:error, :econnrefused}})
        assert failure(get([@first], network, timeout: timeout)) == :econnrefused
        assert_received {:connect, @first, left}
        assert left in range
      end

      network = network(%{@first => {:error, :econnrefused}})
      assert failure(get([@first], network, timeout: :infinity)) == :econnrefused
      assert_received {:connect, @first, :infinity}
    end

    test "comes from the caller first" do
      network = network(%{@first => {:error, :econnrefused}}, timeout: 90_000)

      for timeout <- [1, 0, :infinity, 60_000] do
        assert failure(get([@first], network, timeout: timeout)) == :econnrefused
        assert_received {:connect, @first, left}
        assert left in 60_001..90_000
      end

      network = network(%{@first => {:error, :econnrefused}}, timeout: :infinity)
      assert failure(get([@first], network, timeout: 1)) == :econnrefused
      assert_received {:connect, @first, :infinity}
    end

    test "is not longer than the time that the attempt has left" do
      network = network(%{@first => :silent})
      deadline = Deadline.after_ms(20)

      assert get([@first], network, timeout: :infinity, deadline: deadline) ==
               {:error, {:deadline, :attempt}}
    end

    test "ends a request to an address that never answers" do
      network = network(%{@first => :silent})
      assert failure(get([@first], network, timeout: 20)) == :timeout
      assert_received {:connect, @first, left}
      assert left <= 20
    end

    test "ends a TLS connection that never answers, for each request at its own limit" do
      owner = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      url = "https://127.0.0.1:#{port}/"

      :telemetry.attach(
        {__MODULE__, port},
        [:finch, :queue, :start],
        fn _event, _measurements, %{pool: pool, request: request}, _config ->
          if request.port == port, do: send(owner, {:pool, pool})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, port}) end)
      patient = Task.async(fn -> DirectRequest.make(url: url, timeout: 60_000) end)
      {:ok, socket} = :gen_tcp.accept(listener)
      assert_receive {:pool, pool}

      for timeout <- [1, 5, 20] do
        assert failure(DirectRequest.make(url: url, timeout: timeout)) == :timeout
        assert_receive {:pool, ^pool}
      end

      assert Task.yield(patient, 0) == nil
      :gen_tcp.close(socket)
      assert failure(Task.await(patient)) in [:closed, :econnreset]
    end

    test "does not divide the pool of an origin" do
      network = network(%{@first => {:ok, serve("ok")}})
      requests = for timeout <- 10_001..10_050, do: [timeout: timeout]

      for options <- requests do
        assert {:ok, %{status: 200}} = get([@first], network, options)
        assert_received {:served, "/page"}
      end

      # One connection served them all.
      assert_received {:connect, @first, _left}
      refute_received {:connect, @first, _left}

      pools = :sys.get_state(Pools).pools
      stub = network[:connect_options][:transport_opts][:stub_network]

      assert Enum.count(pools, fn {{_pool, options}, _entry} ->
               options[:conn_opts][:transport_opts][:stub_network] == stub
             end) == 1
    end
  end

  test "a connection with a failed request does not serve the next one" do
    owner = self()

    port =
      LoopbackServer.start(fn path ->
        send(owner, {:served, path})
        if path == "/hold", do: :hold, else: "ok"
      end)

    network = network(%{@first => {:ok, port}})
    hold = [url: "http://example.com/hold", req_options: [receive_timeout: 1]]
    assert {:ok, %{body: "ok"}} = get([@first], network)
    assert failure(get([@first], network, hold)) == :timeout
    assert {:ok, %{body: "ok"}} = get([@first], network)

    assert_received {:connect, @first, _left}
    assert_received {:connect, @first, _left}
    refute_received {:connect, @first, _left}
  end

  test "a request that finds each connection busy fails like a transport" do
    owner = self()

    port =
      LoopbackServer.start(fn _path ->
        send(owner, {:serving, self()})

        receive do
          :answer -> "ok"
        end
      end)

    options = [finch: [size: 1, pool_timeout: :infinity]]
    url = "http://127.0.0.1:#{port}/"
    first = Task.async(fn -> DirectRequest.make(url: url, req_options: options) end)
    assert_receive {:serving, server}

    options = [finch: [size: 1, pool_timeout: 1]]
    assert failure(DirectRequest.make(url: url, req_options: options)) == :pool_timeout

    send(server, :answer)
    assert {:ok, %{body: "ok"}} = Task.await(first)
  end

  # The pool of an HTTP/2 connection connects by itself.
  test "a refused HTTP/2 connection fails like a transport" do
    url = "http://127.0.0.1:#{LoopbackServer.refusing_port()}/"
    options = [finch: [protocols: [:http2], pool_timeout: 1]]

    assert failure(DirectRequest.make(url: url, req_options: options)) in [
             :pool_not_available,
             :econnrefused
           ]
  end

  test "requests emit the telemetry of Finch" do
    owner = self()
    port = serve("ok")
    events = for name <- [:request, :queue, :connect, :send, :recv], do: [:finch, name, :stop]

    :telemetry.attach_many(
      {__MODULE__, port},
      events,
      fn [:finch, name, :stop], %{duration: _}, metadata, _config ->
        if self() == owner, do: send(owner, {:event, name, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, port}) end)
    assert {:ok, %{status: 200}} = DirectRequest.make(url: "http://127.0.0.1:#{port}/")

    for name <- [:queue, :connect, :send, :recv, :request],
        do: assert_received({:event, ^name, %{name: Crawler.HTTP.Finch}})
  end

  defp get(addresses, network, options \\ [])

  defp get(addresses, network, options) when is_list(addresses),
    do: get(fn _name -> addresses end, network, options)

  defp get(resolver, network, options) do
    {req_options, options} = Keyword.pop(options, :req_options, [])

    [
      url: "http://example.com/page",
      timeout: 30_000,
      allow_private_hosts: false,
      allow_unpinned_transport: false,
      dns_resolver: resolver,
      req_options: network ++ Keyword.take(req_options, [:receive_timeout])
    ]
    |> Keyword.merge(options)
    |> DirectRequest.make()
  end

  defp failure({:error, {:transport, %Req.TransportError{reason: reason}}}), do: reason

  defp network(routes, connect_options \\ []) do
    owner = self()

    StubNetwork.req_options(
      fn address, left ->
        send(owner, {:connect, address, left})
        Map.fetch!(routes, address)
      end,
      connect_options
    )
  end

  defp serve(answer) do
    owner = self()

    LoopbackServer.start(fn path ->
      send(owner, {:served, path})
      answer
    end)
  end
end

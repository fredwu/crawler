defmodule Crawler.HTTPTransportTest do
  use ExUnit.Case, async: true

  alias Crawler.DirectRequest
  alias Crawler.HTTP.Pools

  # Upper bounds for real loopback IO; they only bound a failing run, and a
  # loaded machine can take seconds to schedule the socket peers.
  @io_timeout 10_000

  test "the Finch callback receives the correct empty query target and logical URI" do
    owner = self()

    callback = fn request, finch, name, options ->
      send(
        owner,
        {:target, URI.to_string(request.url), Finch.Request.request_path(finch), name, options}
      )

      {:ok, bytes} =
        Mint.HTTP1.Request.encode(
          finch.method,
          Finch.Request.request_path(finch),
          finch.headers,
          finch.body
        )

      send(owner, {:bytes, IO.iodata_to_binary(bytes)})
      {request, Req.Response.new(status: 200, body: "OK")}
    end

    for adapter <- [Req.Finch, &Req.Finch.run/1, {Req.Finch, :run, []}],
        {suffix, target} <- [{"/search?", "/search?"}, {"/café?", "/caf%c3%a9?"}] do
      uri = "http://example.com" <> suffix

      assert {:ok, response} =
               DirectRequest.get(uri, [], adapter: adapter, finch_request: callback, retry: false)

      assert_received {:target, ^uri, ^target, Crawler.HTTP.Finch, options}
      assert is_list(options)
      assert_received {:bytes, bytes}
      assert String.starts_with?(bytes, "GET #{target} HTTP/1.1\r\n")
      assert Req.Response.get_private(response, :crawler_url) == uri
    end
  end

  test "default HTTP transport sends ASCII targets with an empty query marker intact" do
    for {suffix, target} <- [
          {"/search", "/search"},
          {"/search?", "/search?"},
          {"/café?q=é", "/caf%c3%a9?q=%c3%a9"},
          {"/caf%C3%A9?q=%C3%A9", "/caf%c3%a9?q=%c3%a9"},
          {"/a%2Fb?q=%26", "/a%2fb?q=%26"},
          {"/café?", "/caf%c3%a9?"}
        ] do
      {url, request_line} = request_once(suffix)
      assert request_line == "GET #{target} HTTP/1.1"
      assert url =~ suffix
    end
  end

  test "a missing path is requested as /" do
    {_url, origin} = request_once("")
    assert origin == "GET / HTTP/1.1"

    {_url, fragment} = request_once("#section")
    assert fragment == "GET / HTTP/1.1"
  end

  test "literal path and query characters stay on the request line" do
    {_url, pipe} = request_once("/a|b")
    assert pipe == "GET /a|b HTTP/1.1"

    query_target = ~S"/search?q=`{}|\^"
    {_url, query} = request_once(query_target)
    assert query == "GET #{query_target} HTTP/1.1"

    {_url, bare} = request_once("/a%zz")
    assert bare == "GET /a%zz HTTP/1.1"

    {_url, encoded_dot} = request_once("/foo%2ehtml")
    assert encoded_dot == "GET /foo%2ehtml HTTP/1.1"
  end

  test "transport escaping does not change the final stored URL identity" do
    uri = "http://example.com/café?q=`{}|%ZZ"
    owner = self()

    adapter = fn request ->
      send(owner, {:wire_uri, URI.to_string(request.url)})
      {request, Req.Response.new(status: 200, body: "OK")}
    end

    assert {:ok, response} = DirectRequest.get(uri, [], adapter: adapter, retry: false)
    assert_received {:wire_uri, "http://example.com/caf%c3%a9?q=`{}|%ZZ"}

    assert Req.Response.get_private(response, :crawler_url) ==
             "http://example.com/café?q=`{}|%ZZ"
  end

  test "stream callbacks retain the empty query URI" do
    owner = self()

    into = fn {:data, data}, {request, response} ->
      send(owner, {:streamed, URI.to_string(request.url), data})
      {:cont, {request, %{response | body: response.body <> data}}}
    end

    {_url, request_line} = request_once("/stream?", into: into)
    assert request_line == "GET /stream? HTTP/1.1"
    assert_received {:streamed, uri, "OK"}
    assert String.ends_with?(uri, "/stream?")
  end

  test "custom adapters encode each redirect and retain the final logical identity" do
    owner = self()

    adapter = fn request ->
      send(owner, {:adapter, request.url, request.adapter, request.private})

      response =
        case URI.to_string(request.url) do
          "http://example.com/start?" -> redirect("/dir/café?")
          "http://example.com/dir/caf%c3%a9?" -> redirect("child?q=é")
          "http://example.com/dir/child?q=%c3%a9" -> Req.Response.new(status: 200, body: "OK")
        end

      {request, response}
    end

    assert {:ok, response} =
             DirectRequest.get("http://example.com/start?", [],
               adapter: adapter,
               retry: false,
               redirect_log_level: false
             )

    assert Req.Response.get_private(response, :crawler_url) ==
             "http://example.com/dir/child?q=é"

    for expected <- ["/start?", "/dir/caf%c3%a9?", "/dir/child?q=%c3%a9"] do
      assert_received {:adapter, uri, installed, private}
      assert URI.to_string(uri) == "http://example.com#{expected}"
      assert installed == Crawler.HTTP.Transport
      assert private.crawler_transport_adapter == adapter
    end

    refute_received {:adapter, _, _, _}
  end

  test "each hop chooses a Finch pool for its own target" do
    owner = self()

    callback = fn request, finch, Crawler.HTTP.Finch, _options ->
      assert request.options[:connect_options] == [timeout: 1_000]
      refute Map.has_key?(request.options, :finch)

      options =
        Enum.find_value(:sys.get_state(Pools).pools, fn {{_pool, options}, %{pool: pool}} ->
          if pool.tag == finch.pool_tag, do: options
        end)

      send(owner, {:pool, request.url.host, request.url.path, finch.pool_tag, options})

      response =
        case request.url.path do
          "/a|b" -> redirect("http://[::1]/plain")
          "/plain" -> redirect("http://example.com/b|c")
          "/b|c" -> Req.Response.new(status: 200, body: "OK")
        end

      {request, response}
    end

    assert {:ok, response} =
             DirectRequest.get("http://example.com/a|b", [],
               connect_options: [timeout: 1_000],
               finch_request: callback,
               retry: false,
               redirect_log_level: false
             )

    assert_received {:pool, "example.com", "/a|b", first_tag, options}
    assert options[:conn_opts][:skip_target_validation]
    refute options[:conn_opts][:transport_opts][:inet6]
    assert_received {:pool, "::1", "/plain", second_tag, options}
    refute options[:conn_opts][:skip_target_validation]
    assert options[:conn_opts][:transport_opts] == [timeout: 1_000, inet6: true, inet4: false]
    assert_received {:pool, "example.com", "/b|c", third_tag, _options}
    assert third_tag == first_tag
    assert second_tag != first_tag
    assert Req.Response.get_private(response, :crawler_url) == "http://example.com/b|c"
    refute_received {:pool, _, _, _, _}
  end

  test "a caller-supplied Finch pool stays on every hop" do
    owner = self()

    callback = fn request, _finch, name, _options ->
      send(owner, {:pool, request.url.path, name})

      response =
        if request.url.path == "/a|b",
          do: redirect("/plain"),
          else: Req.Response.new(status: 200, body: "OK")

      {request, response}
    end

    for finch <- [:caller_pool, [name: :caller_pool]] do
      assert {:ok, _response} =
               DirectRequest.get("http://example.com/a|b", [],
                 finch: finch,
                 finch_request: callback,
                 retry: false,
                 redirect_log_level: false
               )

      assert_received {:pool, "/a|b", :caller_pool}
      assert_received {:pool, "/plain", :caller_pool}
      refute_received {:pool, _, _}
    end
  end

  test "Finch options without a pool name apply to every target" do
    owner = self()

    callback = fn request, finch, name, options ->
      send(owner, {:call, request.url.path, finch.pool_tag, name, options})
      {request, Req.Response.new(status: 200, body: "OK")}
    end

    for path <- ["/plain", "/a|b"] do
      assert {:ok, _response} =
               DirectRequest.get("http://example.com" <> path, [],
                 finch: [pool_tag: :bulk, pool_timeout: 7],
                 receive_timeout: 9,
                 finch_request: callback
               )

      assert_received {:call, ^path, pool_tag, Crawler.HTTP.Finch, options}
      assert is_reference(pool_tag)
      assert Enum.sort(options) == [pool_timeout: 7, receive_timeout: 9]
    end

    pool_tags =
      for options <- [
            [conn_max_idle_time: 10_000],
            [pool_tag: :bulk],
            [conn_max_idle_time: 10_000]
          ] do
        assert {:ok, _response} =
                 DirectRequest.get("http://example.com/plain", [],
                   finch: options,
                   finch_request: callback
                 )

        assert_received {:call, "/plain", pool_tag, Crawler.HTTP.Finch, []}
        pool_tag
      end

    assert [pool_tag, bulk_tag, pool_tag] = pool_tags
    assert bulk_tag != pool_tag
  end

  test "Finch pool options beside a pool name or connect options are refused" do
    for options <- [
          [finch: [name: :caller_pool, conn_max_idle_time: 10_000]],
          [finch: [conn_max_idle_time: 10_000], connect_options: [timeout: 1_000]]
        ],
        path <- ["/plain", "/a|b"] do
      assert_raise ArgumentError, ~r/cannot set/, fn ->
        DirectRequest.get("http://example.com" <> path, [], options)
      end
    end
  end

  test "Finch callbacks see each logical hop while request targets are ASCII" do
    owner = self()

    callback = fn request, finch, _name, _options ->
      send(owner, {:hop, URI.to_string(request.url), Finch.Request.request_path(finch)})

      response =
        if request.url.path == "/start",
          do: redirect("/café?"),
          else: Req.Response.new(status: 200, body: "OK")

      {request, response}
    end

    assert {:ok, response} =
             DirectRequest.get("http://example.com/start?", [],
               finch_request: callback,
               retry: false,
               redirect_log_level: false
             )

    assert_received {:hop, "http://example.com/start?", "/start?"}
    assert_received {:hop, "http://example.com/café?", "/caf%c3%a9?"}
    assert Req.Response.get_private(response, :crawler_url) == "http://example.com/café?"
    refute_received {:hop, _, _}
  end

  test "default transport preserves encoded and bare-query targets across relative redirects" do
    {url, response, lines} =
      request_sequence("/start?", [redirect("/dir/café?"), redirect("child?q=é"), :ok])

    assert lines == [
             "GET /start? HTTP/1.1",
             "GET /dir/caf%c3%a9? HTTP/1.1",
             "GET /dir/child?q=%c3%a9 HTTP/1.1"
           ]

    assert Req.Response.get_private(response, :crawler_url) ==
             URI.to_string(%{URI.parse(url) | path: "/dir/child", query: "q=é"})
  end

  defp redirect(location), do: Req.Response.new(status: 302, headers: [{"location", location}])

  defp request_once(suffix, options \\ []) do
    {url, _response, [line]} = request_sequence(suffix, [:ok], options)
    {url, line}
  end

  defp request_sequence(suffix, responses, options \\ []) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, {_address, port}} = :inet.sockname(listener)
    owner = self()

    server =
      start_supervised!(
        {Task,
         fn ->
           for response <- responses do
             {:ok, socket} = :gen_tcp.accept(listener, @io_timeout)

             try do
               bytes = request_headers(socket, "")
               send(owner, {:request_line, hd(String.split(bytes, "\r\n"))})
               :ok = :gen_tcp.send(socket, response_bytes(response))
             after
               :gen_tcp.close(socket)
             end
           end
         end},
        id: make_ref()
      )

    monitor = Process.monitor(server)
    url = "http://127.0.0.1:#{port}" <> suffix

    assert {:ok, %Req.Response{body: "OK"} = response} =
             DirectRequest.get(
               url,
               [],
               Keyword.merge(
                 [retry: false, receive_timeout: @io_timeout, redirect_log_level: false],
                 options
               )
             )

    lines =
      for _response <- responses do
        assert_receive {:request_line, request_line}, @io_timeout
        request_line
      end

    assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, @io_timeout
    :gen_tcp.close(listener)
    {url, response, lines}
  end

  defp response_bytes(:ok),
    do: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"

  defp response_bytes(%Req.Response{status: 302} = response) do
    [location] = Req.Response.get_header(response, "location")

    "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
  end

  defp request_headers(socket, bytes) do
    if String.contains?(bytes, "\r\n\r\n") do
      bytes
    else
      {:ok, chunk} = :gen_tcp.recv(socket, 0, @io_timeout)
      request_headers(socket, bytes <> chunk)
    end
  end
end

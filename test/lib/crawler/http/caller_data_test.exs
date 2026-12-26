defmodule Crawler.HTTP.CallerDataTest do
  use ExUnit.Case, async: true

  import Crawler.TestHelpers, only: [await_idle: 1, start_crawl: 2, unique_scope: 1]

  alias Crawler.DirectRequest
  alias Crawler.Fetcher.Requester
  alias Crawler.RequestLog
  alias Crawler.StubPlug

  @seed "https://seed.test"
  @other "https://other.test"
  @secret "s3cret"

  # Every caller option that carries data, by what a request of it shows.
  @data [
    params: [api_key: @secret],
    path_params: [name: @secret],
    form: [token: @secret],
    form_multipart: [token: @secret],
    json: %{token: @secret},
    body: "token=" <> @secret,
    auth: {:bearer, @secret},
    aws_sigv4: [
      access_key_id: @secret,
      secret_access_key: @secret,
      service: :s3,
      region: "eu-west-1"
    ],
    headers: [{"x-token", @secret}]
  ]

  @identity [certfile: @secret, keyfile: @secret, password: @secret]

  # Moves a request to another host after its data is part of it.
  defmodule Move do
    def attach(request, to: host) do
      Req.Request.append_request_steps(request,
        move: fn request -> put_in(request.url.host, host) end
      )
    end
  end

  # Adds data in a request step, whatever the origin.
  defmodule AddBody do
    def attach(request),
      do: Req.Request.append_request_steps(request, add: &%{&1 | body: "s3cret"})
  end

  # Changes the location after the redirect check.
  defmodule Rewrite do
    def attach(request, to: location) do
      Req.Request.prepend_response_steps(request,
        rewrite: fn {request, response} ->
          response =
            if response.status in 300..399 or response.private[:turn],
              do: Req.Response.put_header(response, "location", location),
              else: response

          {request, response}
        end
      )
    end
  end

  # Makes a redirect of a response that was none when it was checked.
  defmodule Invent do
    def attach(request, to: location) do
      Req.Request.prepend_response_steps(request,
        invent: fn {request, response} ->
          {request, Req.Response.put_header(%{response | status: 307}, "location", location)}
        end
      )
    end
  end

  # Changes the next hop of a redirect: in a request step that a response step adds, which
  # runs after the redirect check, or in the response step itself.
  defmodule NextHop do
    def attach(request, change, :request_step) do
      Req.Request.prepend_response_steps(request,
        next_hop: fn {request, response} ->
          {%{request | request_steps: [change: change]}, response}
        end
      )
    end

    def attach(request, change, :response_step) do
      Req.Request.prepend_response_steps(request,
        next_hop: fn {request, response} -> {change.(request), response} end
      )
    end
  end

  setup do
    %{log: RequestLog.new()}
  end

  for {option, value} <- @data do
    test "an asset of another origin gets no caller #{option}", %{log: log} do
      options =
        [method: :post, plug: site(log)] ++ [{unquote(option), unquote(Macro.escape(value))}]

      assert {:ok, %{status: 200}} = fetch(@seed <> "/:name", options)
      assert {:ok, %{status: 200}} = fetch(@other <> "/:name?own=1", options)

      assert [own, foreign] = requests(log)
      assert own.host == "seed.test"
      assert shown(own) =~ @secret
      assert foreign.host == "other.test"
      assert foreign.url == "/:name?own=1"
      assert foreign.body == ""
      refute shown(foreign) =~ @secret
    end

    for status <- [301, 302, 303, 307, 308], method <- [:get, :post] do
      test "a #{status} to another origin gets no caller #{option} of a #{method}", %{log: log} do
        options =
          [
            method: unquote(method),
            plug: site(log, "/go", unquote(status), @other <> "/land?own=1")
          ] ++
            [{unquote(option), unquote(Macro.escape(value))}]

        body? = unquote(option) in [:form, :form_multipart, :json, :body]
        dropped? = unquote(method) == :post and unquote(status) in [301, 302, 303]
        result = fetch(@seed <> "/go", options)

        if body? and not dropped? do
          assert {:error, {:redirect_rejected, @other <> "/land?own=1"}} = result
          assert [%{host: "seed.test"}] = requests(log)
        else
          assert {:ok, %{status: 200}} = result
          assert [%{host: "seed.test"}, landed] = requests(log)
          assert %{host: "other.test", url: "/land?own=1", body: ""} = landed
          refute shown(landed) =~ @secret
        end
      end
    end
  end

  test "a redirect within the origin keeps the body that its status keeps", %{log: log} do
    options = [method: :post, body: @secret, plug: site(log, "/go", 307, "/land")]
    assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options)
    assert [%{body: @secret}, %{url: "/land", body: @secret, method: "POST"}] = requests(log)
  end

  test "a client certificate is offered to the seed origin only" do
    shapes = fn transport ->
      [
        [connect_options: [timeout: 10, transport_opts: transport]],
        [finch: [conn_opts: [transport_opts: transport]]],
        [finch: [connect_options: [transport_opts: transport]]]
      ]
    end

    given = shapes.([cacertfile: "ca.pem"] ++ @identity)

    for {site, expected} <- [{@seed, given}, {@other, shapes.(cacertfile: "ca.pem")}],
        {options, [{key, value}]} <- Enum.zip(given, expected) do
      assert {:ok, prepared} =
               Requester.prepare(%{url: @seed <> "/", site: site, req_options: options})

      assert prepared.request.options[key] == value
    end
  end

  for option <- [:params, :path_params, :form, :form_multipart, :json, :body] do
    test "a request step cannot move a request with caller #{option}", %{log: log} do
      value = unquote(Macro.escape(@data[option]))

      options = [
        {unquote(option), value},
        method: :post,
        plug: site(log),
        plugins: move("other.test")
      ]

      assert {:error, {:request_preparation, :caller_data_off_origin}} =
               fetch(@seed <> "/:name", options)

      assert requests(log) == []
    end
  end

  test "a request step can move a request whose credentials are only headers", %{log: log} do
    options = [auth: {:bearer, @secret}, headers: [{"x-token", @secret}], plug: site(log)]
    options = options ++ [plugins: move("other.test")]
    assert {:ok, %{status: 200}} = fetch(@seed <> "/", options)
    assert [%{host: "other.test"} = moved] = requests(log)
    refute shown(moved) =~ @secret
  end

  test "a request step cannot add a body for another origin", %{log: log} do
    options = [method: :post, plug: site(log), plugins: [&AddBody.attach/1]]
    assert {:ok, %{status: 200}} = fetch(@seed <> "/", options)

    assert {:error, {:request_preparation, :caller_data_off_origin}} =
             fetch(@other <> "/", options)

    assert [%{host: "seed.test"}] = requests(log)
  end

  test "a response step cannot change the location that was checked", %{log: log} do
    allowed = @seed <> "/land"

    options = [
      method: :post,
      body: @secret,
      auth: {:bearer, @secret},
      plug: site(log, "/go", 307, allowed),
      plugins: [&Rewrite.attach(&1, to: @other <> "/steal")]
    ]

    assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options)
    assert [%{url: "/go"}, %{host: "seed.test", url: "/land"}] = requests(log)
  end

  test "a response step cannot make a redirect that was not checked", %{log: log} do
    options = [
      method: :post,
      body: @secret,
      plug: site(log),
      plugins: [&Invent.attach(&1, to: @other <> "/steal")]
    ]

    assert {:ok, %{status: 307}} = fetch(@seed <> "/go", options)
    assert [%{host: "seed.test"}] = requests(log)
  end

  describe "a step of a later hop" do
    test "that moves it takes no credentials with it, for the rest of the chain", %{log: log} do
      routes = %{"/go" => @seed <> "/land", "/land" => @other <> "/last"}

      options = [
        auth: {:bearer, @secret},
        headers: [{"x-token", @secret}, {"cookie", "own=" <> @secret}],
        plug: redirects(log, routes),
        plugins: next_hop(&put_in(&1.url.host, "other.test"))
      ]

      assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options)
      assert [seed, moved, last] = requests(log)
      assert shown(seed) =~ @secret
      assert %{host: "other.test", url: "/land"} = moved
      assert %{host: "other.test", url: "/last"} = last
      refute shown([moved, last]) =~ @secret
    end

    for option <- [:params, :form, :form_multipart, :json, :body] do
      test "cannot move it with caller #{option}", %{log: log} do
        value = unquote(Macro.escape(@data[option]))
        add = if unquote(option) == :params, do: [params: value], else: []

        # A location is the server's, so parameters are the caller's only if a step adds them.
        change = fn request ->
          request = request |> Req.Request.merge_options(add) |> Req.Steps.put_params()
          put_in(request.url.host, "other.test")
        end

        options = [
          {unquote(option), value},
          method: :post,
          plug: site(log, "/go", 307, @seed <> "/land"),
          plugins: next_hop(change)
        ]

        assert {:error, {:request_preparation, :caller_data_off_origin}} =
                 fetch(@seed <> "/go", options)

        assert [%{host: "seed.test"}] = requests(log)
      end
    end

    # Such a location keeps the path or the query of the first request.
    for {name, url, option, location} <- [
          {"query", @seed <> "/go", :params, "#top"},
          {"path", @seed <> "/go/:key", :path_params, "?page=2"}
        ] do
      test "cannot move it with a #{name} that has caller parameters", %{log: log} do
        first? = :counters.new(1, [])

        plug =
          StubPlug.new(fn conn ->
            record(conn, log)
            :counters.add(first?, 1, 1)
            status = if :counters.get(first?, 1) == 1, do: 302, else: 200

            conn
            |> Plug.Conn.put_resp_header("location", unquote(location))
            |> Plug.Conn.resp(status, "")
          end)

        options = [
          {unquote(option), [key: @secret]},
          plug: plug,
          plugins: next_hop(&put_in(&1.url.host, "other.test"))
        ]

        assert {:error, {:request_preparation, :caller_data_off_origin}} =
                 fetch(unquote(url), options)

        assert [%{host: "seed.test"}] = requests(log)
      end
    end

    for kind <- [:request_step, :response_step] do
      test "that replaces the transport as a #{kind} keeps the rule", %{log: log} do
        routes = %{"/go" => @other <> "/next", "/next" => @other <> "/land"}
        plug = redirects(log, routes)

        options = [
          auth: {:bearer, @secret},
          headers: [{"x-token", @secret}, {"cookie", "own=" <> @secret}],
          plug: plug,
          plugins: next_hop(&Req.merge(&1, plug: plug), unquote(kind))
        ]

        assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options)
        assert [_seed, %{url: "/next"} = next, %{url: "/land"} = land] = requests(log)
        refute shown([next, land]) =~ @secret
      end

      test "cannot opt in to an unpinned transport as a #{kind}", %{log: log} do
        for {name, change} <- [
              finch_request:
                &Req.Request.merge_options(&1, finch_request: fn _, _, _, _ -> flunk("sent") end),
              adapter: &%{&1 | adapter: fn _request -> flunk("sent") end}
            ] do
          options = [
            plug: site(log, "/go", 302, @seed <> "/land"),
            plugins: next_hop(change, unquote(kind))
          ]

          assert {:error, {:unpinned_transport, ^name}} =
                   fetch(@seed <> "/go", options, allow_unpinned_transport: false)
        end
      end
    end

    test "cannot replace the transport of a digest answer without the redirect step", %{log: log} do
      plug =
        StubPlug.new(fn conn ->
          record(conn, log)

          conn
          |> Plug.Conn.put_resp_header("www-authenticate", ~s|Digest realm="r", nonce="n"|)
          |> Plug.Conn.resp(401, "")
        end)

      without_redirect =
        &%{&1 | response_steps: Keyword.delete(&1.response_steps, :redirect)}

      change = &%{&1 | adapter: fn _request -> flunk("sent") end}

      options = [
        auth: {:digest, "user:" <> @secret},
        plug: plug,
        plugins: [without_redirect | next_hop(change)]
      ]

      assert {:error, {:unpinned_transport, :adapter}} =
               fetch(@seed <> "/", options, allow_unpinned_transport: false)

      assert [_first] = requests(log)
    end

    test "can move it to another host without caller data", %{log: log} do
      options = [
        plug: site(log, "/go", 302, @seed <> "/land?own=1"),
        plugins: next_hop(&put_in(&1.url.host, "other.test"))
      ]

      assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options)
      assert [_seed, %{host: "other.test", url: "/land?own=1"}] = requests(log)
    end

    test "cannot move it to a blocked address, whatever the transport", %{log: log} do
      for host <- ["127.0.0.1", "localhost", "169.254.169.254"] do
        options = [
          plug: site(log, "/go", 302, @seed <> "/land"),
          plugins: next_hop(&put_in(&1.url.host, host))
        ]

        assert {:error, {:ssrf_blocked, ^host}} =
                 fetch(@seed <> "/go", options, allow_private_hosts: false)
      end

      assert Enum.uniq(for %{host: host} <- requests(log), do: host) == ["seed.test"]
    end

    test "can add data to it on the origin", %{log: log} do
      options = [
        plug: site(log, "/go", 302, @seed <> "/land"),
        plugins: next_hop(&Req.Request.put_header(&1, "authorization", @secret))
      ]

      assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options)
      assert [_seed, %{host: "seed.test"} = landed] = requests(log)
      assert shown(landed) =~ @secret
    end

    for kind <- [:request_step, :response_step], from <- [@seed, @other] do
      test "a #{kind} puts no credentials in it off the origin, from #{from}", %{log: log} do
        change = fn request ->
          request
          |> Req.Request.put_header("authorization", @secret)
          |> Req.Request.put_header("x-token", @secret)
          |> Req.Request.put_header("cookie", "own=" <> @secret)
          |> Req.Request.merge_options(
            auth: {:bearer, @secret},
            crawler_user_cookie: "own=" <> @secret,
            connect_options: [transport_opts: @identity]
          )
        end

        options = [
          plug: redirects(log, %{"/go" => @other <> "/next", "/next" => @other <> "/land"}),
          plugins: next_hop(change, unquote(kind)),
          headers: [{"accept-language", "de"}]
        ]

        assert {:ok, %{status: 200}} = fetch(unquote(from) <> "/go", options)
        assert [_first, %{url: "/next"} = next, %{url: "/land"} = land] = requests(log)
        refute shown([next, land]) =~ @secret
        assert {"accept-language", "de"} in land.headers
      end
    end

    test "puts no client certificate in it off the origin" do
      test = self()

      adapter = fn request ->
        send(test, {:sent, request.url.host, request.options})
        location = [{"location", @other <> "/land"}]
        status = if request.url.path == "/go", do: 302, else: 200
        {request, Req.Response.new(status: status, headers: location)}
      end

      add = [
        auth: {:bearer, @secret},
        connect_options: [transport_opts: [cacertfile: "ca.pem"] ++ @identity]
      ]

      options = [adapter: adapter, plugins: next_hop(&Req.Request.merge_options(&1, add))]
      assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options)
      assert_received {:sent, "seed.test", _options}
      assert_received {:sent, "other.test", sent}
      assert sent[:connect_options] == [transport_opts: [cacertfile: "ca.pem"]]
      refute is_map_key(sent, :auth)
    end

    test "leaves the cookies of the crawl in it, and only those", %{log: log} do
      scope = unique_scope("caller-data-jar")
      on_exit(fn -> Crawler.Store.dispose_scope(scope) end)

      plug =
        StubPlug.new(fn conn ->
          record(conn, log)

          case conn.request_path do
            "/go" -> redirect(conn, @other <> "/next", "seed=jar")
            "/next" -> redirect(conn, @other <> "/land", "other=jar")
            "/land" -> Plug.Conn.resp(conn, 200, "ok")
          end
        end)

      options = [
        plug: plug,
        headers: [{"cookie", "own=" <> @secret}],
        plugins: next_hop(&Req.Request.put_header(&1, "cookie", "step=" <> @secret))
      ]

      generation = Crawler.Store.generation(scope)
      in_scope = [scope: scope, generation: generation, html_tag: "a"]
      assert {:ok, %{status: 200}} = fetch(@seed <> "/go", options, in_scope)
      assert [_go, next, land] = requests(log)
      assert for({"cookie", value} <- next.headers, do: value) == []
      assert for({"cookie", value} <- land.headers, do: value) == ["other=jar"]

      # The jar gives a moved hop the cookies of the host that it goes to.
      options = [plug: plug, plugins: next_hop(&put_in(&1.url.host, "seed.test"))]
      assert {:ok, %{status: 200}} = fetch(@other <> "/next", options, in_scope)
      assert [_go, _next, _land, _again, moved] = requests(log)
      assert %{host: "seed.test"} = moved
      assert for({"cookie", value} <- moved.headers, do: value) == ["seed=jar"]
    end

    test "that sends a request again keeps the rule", %{log: log} do
      plug =
        StubPlug.new(fn conn ->
          record(conn, log)

          conn
          |> Plug.Conn.put_resp_header("www-authenticate", ~s|Digest realm="r", nonce="n"|)
          |> Plug.Conn.resp(401, "")
        end)

      options = [auth: {:digest, "user:" <> @secret}, plug: plug]
      moving = options ++ [plugins: next_hop(&put_in(&1.url.host, "other.test"))]

      assert {:ok, %{status: 401}} = fetch(@seed <> "/", options)
      assert {:ok, %{status: 401}} = fetch(@seed <> "/", moving)
      assert [_first, digest, _again, moved] = requests(log)
      assert Enum.any?(digest.headers, &match?({"authorization", "Digest " <> _}, &1))
      assert %{host: "other.test"} = moved
      refute Enum.any?(moved.headers, &match?({"authorization", _}, &1))
    end
  end

  test "a crawl keeps the caller's parameters and form from a third party's image", %{log: log} do
    pages = fn
      %{host: "seed.test", request_path: "/"} -> {"text/html", ~s|<img src="#{@other}/i.png">|}
      _conn -> {"image/png", "png"}
    end

    {:ok, opts} =
      start_crawl(@seed <> "/",
        scope: unique_scope("caller-data"),
        assets: ["images"],
        respect_robots: false,
        url_filter: Crawler.AllowFilter,
        req_options: [params: [api_key: @secret], form: [token: @secret], plug: site(log, pages)]
      )

    await_idle(opts)
    assert [seed, image] = requests(log)
    assert seed.url == "/?api_key=" <> @secret
    assert seed.body == "token=" <> @secret
    assert %{host: "other.test", url: "/i.png", body: ""} = image
    refute shown(image) =~ @secret
  end

  defp fetch(url, options, crawl_options \\ []) do
    %{url: url, site: @seed <> "/", url_filter: Crawler.AllowFilter, req_options: options}
    |> Map.merge(Map.new(crawl_options))
    |> DirectRequest.make()
  end

  defp requests(log), do: log |> RequestLog.entries() |> Enum.sort_by(& &1.at)
  defp move(host), do: [&Move.attach(&1, to: host)]
  defp next_hop(change, kind \\ :request_step), do: [&NextHop.attach(&1, change, kind)]
  defp shown(entry), do: inspect(entry, limit: :infinity, printable_limit: :infinity)

  defp site(log), do: site(log, fn _conn -> {"text/plain", "ok"} end)

  defp site(log, pages) do
    StubPlug.new(fn conn ->
      {type, body} = conn |> record(log) |> pages.()
      conn |> Plug.Conn.put_resp_content_type(type) |> Plug.Conn.resp(200, body)
    end)
  end

  defp site(log, from, status, location) do
    StubPlug.new(fn conn ->
      record(conn, log)

      if conn.request_path == from,
        do: conn |> Plug.Conn.put_resp_header("location", location) |> Plug.Conn.resp(status, ""),
        else: Plug.Conn.resp(conn, 200, "ok")
    end)
  end

  defp redirects(log, routes) do
    StubPlug.new(fn conn ->
      record(conn, log)

      case Map.fetch(routes, conn.request_path) do
        {:ok, location} -> redirect(conn, location)
        :error -> Plug.Conn.resp(conn, 200, "ok")
      end
    end)
  end

  defp redirect(conn, location, cookie \\ nil) do
    conn = Plug.Conn.put_resp_header(conn, "location", location)
    conn = if cookie, do: Plug.Conn.put_resp_header(conn, "set-cookie", cookie), else: conn
    Plug.Conn.resp(conn, 302, "")
  end

  defp record(conn, log) do
    {:ok, body, _conn} = Plug.Conn.read_body(conn)
    query = if conn.query_string != "", do: "?" <> conn.query_string, else: ""

    RequestLog.record(log, %{
      at: System.unique_integer([:monotonic]),
      host: conn.host,
      method: conn.method,
      url: conn.request_path <> query,
      headers: conn.req_headers,
      body: body
    })

    conn
  end
end

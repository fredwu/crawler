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

  defp fetch(url, options) do
    DirectRequest.make(%{
      url: url,
      site: @seed <> "/",
      url_filter: Crawler.AllowFilter,
      req_options: options
    })
  end

  defp requests(log), do: log |> RequestLog.entries() |> Enum.sort_by(& &1.at)
  defp move(host), do: [&Move.attach(&1, to: host)]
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

defmodule Crawler.RedirectCredentialsDowngradeTest do
  # These tests pin the current same-hostname credential policy. A scheme or port
  # change keeps caller credentials today; the planned policy drops them, and
  # that change flips these assertions.
  use ExUnit.Case, async: false

  import Crawler.TestHelpers

  alias Crawler.Store

  defmodule CallerCredentials do
    @behaviour Crawler.Fetcher.Modifier.Spec

    def headers(_opts), do: [{"cookie", "user=from-caller"}, {"x-secret", "top-secret"}]
    def opts(_opts), do: [auth: {:bearer, "from-auth"}]
  end

  @forwarded %{
    cookie: "user=from-caller",
    secret: "top-secret",
    authorization: "Bearer from-auth"
  }

  test "current behavior: an https to http same-host redirect forwards caller credentials" do
    hits =
      crawl("https://example.test/secure", fn
        %{scheme: "https", path: "/secure"} -> redirect_to("http://example.test/land")
        %{scheme: "http", path: "/land"} -> page()
      end)

    assert hop(hits, "https", 443, "/secure") == @forwarded
    assert hop(hits, "http", 80, "/land") == @forwarded
  end

  test "current behavior: a same-host redirect to another port forwards caller credentials" do
    hits =
      crawl("http://example.test/start", fn
        %{port: 80, path: "/start"} -> redirect_to("http://example.test:8080/land")
        %{port: 8080, path: "/land"} -> page()
      end)

    assert hop(hits, "http", 80, "/start") == @forwarded
    assert hop(hits, "http", 8080, "/land") == @forwarded
  end

  defp crawl(url, respond) do
    hits = start_supervised!({Agent, fn -> [] end})

    adapter = fn request ->
      Agent.update(hits, &[record(request) | &1])

      response =
        if request.url.path == "/robots.txt",
          do: Req.Response.new(status: 404, body: ""),
          else: respond.(request.url)

      {request, response}
    end

    {:ok, opts} =
      start_crawl(url,
        scope: unique_scope("redirect-downgrade"),
        store: Store,
        workers: 1,
        retries: 0,
        modifier: CallerCredentials,
        url_filter: Crawler.AllowFilter,
        req_options: [adapter: adapter, retry: false]
      )

    await_idle(opts)
    hits
  end

  defp record(request) do
    header = &(request |> Req.Request.get_header(&1) |> List.first())

    {{request.url.scheme, request.url.port, request.url.path},
     %{
       cookie: header.("cookie"),
       secret: header.("x-secret"),
       authorization: header.("authorization")
     }}
  end

  defp hop(hits, scheme, port, path) do
    hits
    |> Agent.get(& &1)
    |> Enum.find_value(fn {key, headers} -> if key == {scheme, port, path}, do: headers end)
  end

  defp redirect_to(location),
    do: Req.Response.new(status: 302, headers: [{"location", location}], body: "")

  defp page,
    do: Req.Response.new(status: 200, headers: [{"content-type", "text/html"}], body: "land")
end

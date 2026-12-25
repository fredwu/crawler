defmodule Crawler.Example.GoogleSearch do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Example.GoogleSearch.Scraper
  alias Crawler.Example.GoogleSearch.UrlFilter
  alias Crawler.URL.Host

  @site_url "https://www.google.com/search?"
  @search_term "github web scrapers in Elixir"
  @timeout 5_000
  @poll_interval 50
  @forwarded_opts [
    :allow_private_hosts,
    :allow_unpinned_transport,
    :req_options,
    :respect_robots,
    :scope,
    :user_agent
  ]

  @doc """
  Runs the search crawl and returns the scraped GitHub projects.

  Live Google Search endpoints disallow `/search` in `robots.txt`. By default,
  `Crawler` obeys `robots.txt` (`respect_robots: true`) and uses its default
  user agent. Pass `:url`, `:req_options`, or `respect_robots: false` to target
  a test fixture or an explicitly permitted endpoint, or call `run_demo/1` for
  a self-contained offline run.

  ## Options

  - `:timeout` - how long, in milliseconds, the crawl may run before `run/1`
    stops it and raises. Defaults to `#{@timeout}`.
  - `:url` - starting URL to crawl. Defaults to the example search URL.
  - `:req_options` - options forwarded to `Req` (for example, a test adapter).
  - `:respect_robots` - whether to enforce `robots.txt`. Defaults to the
    configured `Crawler` setting (`true`).
  - `:allow_private_hosts` - whether to allow loopback or private-network hosts.
    Defaults to `Crawler`'s default (`false`).
  - `:allow_unpinned_transport` - whether to allow custom `Req` adapters or
    transports that bypass DNS IP pinning. Defaults to `Crawler`'s default
    (`false`).
  - `:user_agent` - custom user agent string. Defaults to `Crawler`'s default.
  - `:scope` - crawl scope for isolating concurrent runs.
  """
  def run(opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    {:ok, data} = Agent.start_link(fn -> %{} end)

    try do
      crawl(data, timeout, opts)
    after
      Agent.stop(data)
    end
  end

  @doc """
  Runs the example against an in-memory fixture without making network calls.

  Live Google Search disallows `/search` in `robots.txt` under Crawler's
  default `respect_robots: true` setting. Use `run_demo/1` to run the example
  out of the box.
  """
  def run_demo(opts \\ []) do
    caller_req_options = opts |> Keyword.get(:req_options, []) |> List.wrap()

    demo_opts =
      Keyword.merge(
        opts,
        respect_robots: false,
        allow_unpinned_transport: true,
        req_options: Keyword.merge(caller_req_options, adapter: &demo_adapter/1)
      )

    run(demo_opts)
  end

  defp crawl(data, timeout, run_opts) do
    url = Keyword.get(run_opts, :url, search_url())

    crawl_opts =
      [
        workers: 2,
        max_depths: 2,
        max_pages: 10,
        interval: 80,
        scraper: Scraper,
        url_filter: UrlFilter,
        results_agent: data,
        allowed_domains: allowed_domains(url)
      ] ++ Keyword.take(run_opts, @forwarded_opts)

    {:ok, opts} = Crawler.crawl(url, crawl_opts)

    try do
      wait(opts, timeout, System.monotonic_time(:millisecond) + timeout)
      results = Agent.get(data, & &1)
      IO.puts(inspect(results))
      results
    after
      Crawler.stop(opts)
    end
  end

  defp search_url do
    @site_url <> URI.encode_query(%{"q" => @search_term})
  end

  defp demo_adapter(request) do
    body =
      case {request.url.host, request.url.path} do
        {"www.google.com", "/search"} ->
          ~s(<a href="https://github.com/fredwu/crawler">crawler</a>)

        {"github.com", "/fredwu/crawler"} ->
          """
          <div id="repository-container-header"><strong><a>crawler</a></strong></div>
          <div class="Layout-sidebar"><p class="f4">A web crawler in Elixir.</p></div>
          """

        _ ->
          ""
      end

    {request, Req.Response.new(status: 200, headers: [{"content-type", "text/html"}], body: body)}
  end

  defp allowed_domains(url) when is_binary(url) do
    with {:ok, %URI{scheme: "https", host: host, userinfo: nil}} when is_binary(host) <-
           URI.new(url),
         {:ok, domain, _budget} <- Host.domain_result(host, Budget.unlimited()) do
      Enum.uniq([domain, "github.com"])
    else
      _ -> ["github.com"]
    end
  end

  defp allowed_domains(_url), do: ["github.com"]

  defp wait(opts, timeout, deadline) do
    if Crawler.running?(opts) do
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        raise "Google search crawl did not finish within #{timeout} ms"
      end

      Process.sleep(min(remaining, @poll_interval))
      wait(opts, timeout, deadline)
    else
      :ok
    end
  end
end

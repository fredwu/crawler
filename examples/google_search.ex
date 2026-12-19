defmodule Crawler.Example.GoogleSearch do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Example.GoogleSearch.Scraper
  alias Crawler.Example.GoogleSearch.UrlFilter
  alias Crawler.URL.Host

  @site_url "https://www.google.com/search?"
  @search_term "github web scrapers in Elixir"
  @timeout 5_000
  @forwarded_opts [:req_options, :respect_robots, :scope, :user_agent]

  @doc """
  Runs the search crawl and returns the scraped GitHub projects.

  Live Google Search endpoints disallow `/search` in `robots.txt`. By default,
  `Crawler` obeys `robots.txt` (`respect_robots: true`) and uses its default
  user agent. Pass `:url`, `:req_options`, or `respect_robots: false` to target
  a test fixture or an explicitly permitted endpoint.

  ## Options

  - `:timeout` - how long, in milliseconds, the crawl may run before `run/1`
    stops it and raises. Defaults to `#{@timeout}`.
  - `:url` - starting URL to crawl. Defaults to the example search URL.
  - `:req_options` - options forwarded to `Req` (for example, a test adapter).
  - `:respect_robots` - whether to enforce `robots.txt`. Defaults to the
    configured `Crawler` setting (`true`).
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

      Process.sleep(min(remaining, 500))
      wait(opts, timeout, deadline)
    else
      :ok
    end
  end
end

defmodule Crawler.CrawlDepthTest do
  # A response that no job uses gives way when another crawl needs its room, and is then
  # requested again. So no other crawl runs beside these.
  use Crawler.TestCase, async: false

  alias Crawler.Store

  defmodule Scraper do
    def scrape(%Store.Page{url: url, opts: opts} = page) do
      send(opts.scraper_owner, {:scraped, URI.parse(url).path})
      {:ok, page}
    end
  end

  defmodule Modifier do
    def headers(_opts), do: []
    def opts(_opts), do: [plugins: [&Req.Request.append_request_steps(&1, own: fn it -> it end)]]
  end

  @crawls [
    {"2 depths", [max_depths: 2]},
    {"3 depths", [max_depths: 3]},
    {"5 depths", [max_depths: 5]},
    {"a URL filter of the caller", [max_depths: 3, url_filter: Crawler.AllowFilter]},
    {"a request step of the caller", [max_depths: 3, modifier: Modifier]}
  ]

  for {name, opts} <- @crawls do
    test "50 pages that link to each other are scraped once with #{name}", context do
      paths = for n <- 1..50, do: "/page/#{n}"
      scope = unique_scope("depth")
      start = context.url <> "/start"

      # A page that ends before the start page links to all of them would be a shorter way
      # to some of them.
      serve(context, Map.new(["/start" | paths], &{&1, paths}), fn path ->
        if path != "/start", do: await_visit(scope, start, &match?(%{outcome: %{}}, &1))
      end)

      opts = crawl(context, [scope: scope, workers: 10] ++ unquote(opts))
      await_idle(opts)
      assert scraped() == Enum.sort(["/start" | paths])
      assert Store.ops_count(scope) == 51
    end
  end

  # The long way reaches /shared at depth 3, and the short one at depth 2. Only the
  # short way leaves enough depth for /below/2.
  @links %{
    "/start" => ["/long/1", "/short"],
    "/long/1" => ["/long/2"],
    "/long/2" => ["/other", "/shared"],
    "/other" => [],
    "/short" => ["/shared"],
    "/shared" => ["/below/1"],
    "/below/1" => ["/below/2"],
    "/below/2" => ["/below/3"]
  }
  @reachable ~w(/below/1 /below/2 /long/1 /long/2 /other /shared /short /start)

  # Two workers: one has the short way until the deeper visit of /shared is in the state,
  # and the other keeps it there until the shallower visit came.
  @states [
    waiting: {quote(do: %{status: :pending}), "/other", [2]},
    running: {quote(do: %{status: {:running, _}}), "/shared", [2, 3]},
    finished: {quote(do: %{outcome: %{}}), nil, [2, 3]}
  ]

  for {state, {reached, held, depths}} <- @states do
    test "a shallower visit follows the links of a page whose deeper job is #{state}",
         context do
      scope = unique_scope("depth")
      url = context.url <> "/shared"

      serve(context, @links, fn
        "/short" -> await_visit(scope, url, &match?(unquote(reached), &1))
        unquote(held) -> await_visit(scope, url, &(&1.job.depth == 2))
        _path -> :ok
      end)

      opts = crawl(context, scope: scope, max_depths: 5, workers: 2)
      await_idle(opts)

      assert Enum.sort(for visit <- visits(scope, url), do: visit.job.depth) == unquote(depths)
      scraped = scraped()
      assert Enum.uniq(scraped) == @reachable
      again = List.duplicate("/shared", length(unquote(depths)) - 1)
      # Only a page below /shared can come again, if the deeper visit linked to it first.
      assert (scraped -- @reachable) -- ["/below/1"] == again
      assert Store.ops_count(scope) == length(@reachable)
    end
  end

  defp await_visit(scope, url, reached?),
    do: wait(fn -> assert Enum.any?(visits(scope, url), reached?) end)

  defp visits(scope, url) do
    for {_id, record} <- :sys.get_state(Store).scheduler.frontier.jobs,
        elem(record.job.authority, 0) == scope,
        record.job.logical_key == url,
        do: record
  end

  defp crawl(context, opts) do
    defaults = [
      scope: unique_scope("depth"),
      scraper: Scraper,
      scraper_owner: self(),
      req_options: context.req_options
    ]

    {:ok, crawl} = start_crawl(context.url <> "/start", Keyword.merge(defaults, opts))
    crawl
  end

  defp serve(context, links, before) do
    for {path, targets} <- links do
      body = Enum.map_join(targets, &~s(<a href="#{&1}">#{&1}</a>))

      ReqTestSite.expect_once(context.site, "GET", path, fn conn ->
        before.(path)

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/html")
        |> Plug.Conn.resp(200, body)
      end)
    end
  end

  defp scraped(paths \\ []) do
    receive do
      {:scraped, path} -> scraped([path | paths])
    after
      0 -> Enum.sort(paths)
    end
  end
end

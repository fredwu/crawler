defmodule Crawler.CrawlDepthTest do
  use Crawler.TestCase, async: true

  alias Crawler.Store

  defmodule Scraper do
    def scrape(%Store.Page{url: url, opts: opts} = page) do
      send(opts.scraper_owner, {:scraped, URI.parse(url).path})
      {:ok, page}
    end
  end

  for depths <- [2, 3, 5] do
    test "50 pages that link to each other are scraped once with #{depths} depths", context do
      paths = for n <- 1..50, do: "/page/#{n}"
      serve(context, Map.new(["/start" | paths], &{&1, paths}))
      opts = crawl(context, max_depths: unquote(depths), workers: 10)

      await_idle(opts)
      assert scraped() == Enum.sort(["/start" | paths])
      assert Store.ops_count(opts.scope) == 51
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

  # Two workers: one holds the short way until the deeper visit of /shared is there, and
  # the other holds that visit in its state until the shallower one came.
  @states [
    waiting: %{"/short" => {:visits, 1}, "/other" => {:visits, 2}},
    running: %{"/short" => {:visits, 1}, "/shared" => {:visits, 2}},
    finished: %{"/short" => {:finished, 1}}
  ]

  for {state, held} <- @states do
    test "a shallower visit follows the links of a page whose deeper job is #{state}",
         context do
      scope = unique_scope("depth")
      url = context.url <> "/shared"

      serve(context, @links, fn path ->
        case unquote(Macro.escape(held)) do
          %{^path => {:visits, count}} ->
            wait(fn -> assert length(visits(scope, url)) >= count end)

          %{^path => {:finished, 1}} ->
            wait(fn -> assert [%{outcome: %{}}] = visits(scope, url) end)

          _ ->
            :ok
        end
      end)

      opts = crawl(context, scope: scope, max_depths: 5, workers: 2)
      await_idle(opts)

      assert Enum.sort(for visit <- visits(scope, url), do: visit.depth) == [2, 3]
      scraped = scraped()
      assert Enum.uniq(scraped) == @reachable
      # Only a page below /shared can come again, if the deeper visit linked to it first.
      assert (scraped -- @reachable) -- ["/below/1"] == ["/shared"]
      assert Store.ops_count(scope) == length(@reachable)
    end
  end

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

  defp serve(context, links, before \\ fn _path -> :ok end) do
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

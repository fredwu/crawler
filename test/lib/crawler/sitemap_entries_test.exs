defmodule Crawler.SitemapEntriesTest do
  # Sync because the calls of all processes are counted.
  use Crawler.TestCase, async: false

  import Plug.Conn

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Limits
  alias Crawler.Options
  alias Crawler.Sitemap.Document
  alias Crawler.Sitemap.Document.Scanner
  alias Crawler.Store
  alias Crawler.XMLSpans

  @defaults Limits.defaults(%{}, %{})
  @limit @defaults.max_control_entries
  @scan {Scanner, :scan, 2}
  @strict_scan {XMLSpans, :analyze_result, 3}
  @admission {Crawler.Sitemap, :admit_entry, 2}

  for route <- [:robots, :page], entries <- [2_000, @limit] do
    test "a sitemap with #{entries} addresses gives them all on the #{route} route", context do
      body = sitemap(unquote(entries))
      assert byte_size(body) <= @defaults.max_body
      calls = counting(fn -> crawl(context, unquote(route), body) end)
      assert calls == %{@scan => 1, @strict_scan => 0, @admission => unquote(entries)}
    end

    test "one address above the limit of #{entries} ends a sitemap on the #{route} route",
         context do
      body = sitemap(unquote(entries) + 1)
      limits = [max_control_entries: unquote(entries)]
      calls = counting(fn -> crawl(context, unquote(route), body, limits) end)
      assert calls == %{@scan => 1, @strict_scan => 0, @admission => 0}
    end
  end

  test "a sitemap at the documented limit has the same addresses in order on both routes" do
    body = sitemap(@limit)
    url = "https://example.test/sitemap.xml"
    opts = Options.assign_defaults(%{url: url, content_type: "application/xml"})
    limits = Limits.analysis(opts)

    assert {:ok, robots} = Document.parse(body, url, opts)

    assert {:ok, analysis} =
             Analysis.analyze_page(body, Map.merge(opts, limits), Budget.new(limits))

    page = Analysis.sitemap_document(analysis)
    assert page.entries == robots.entries

    entries = Document.entries(page)
    assert Enum.count(entries) == @limit
    assert Enum.all?(Enum.zip(entries, 1..@limit), &(elem(&1, 0).url == address(elem(&1, 1))))

    # The entries take what their addresses take, whatever the elements around them are.
    assert byte_size(page.entries) == Enum.sum(Enum.map(entries, &(byte_size(&1.url) + 5)))
    assert analysis.budget.peak < 5 * byte_size(page.entries)
  end

  # The addresses are on another site, so the crawl reads them, and does not queue them.
  defp address(number), do: "https://listed.test/#{number}-a-readable-name-of-the-page"

  # An address with the elements that generators of sitemaps write.
  defp sitemap(count) do
    urls =
      Enum.map(1..count, fn number ->
        [
          "<url>\n<loc>",
          address(number),
          "</loc>\n<lastmod>2024-01-01</lastmod>\n<changefreq>weekly</changefreq>\n",
          "<priority>0.5</priority>\n</url>\n"
        ]
      end)

    IO.iodata_to_binary([
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n),
      ~s(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n),
      urls,
      "</urlset>\n"
    ])
  end

  defp counting(fun) do
    calls = [@scan, @strict_scan, @admission]

    for {module, _function, _arity} = call <- calls do
      Code.ensure_loaded!(module)
      assert :erlang.trace_pattern(call, true, [:local, :call_count]) == 1
    end

    try do
      fun.()

      Map.new(calls, fn call ->
        {:call_count, count} = :erlang.trace_info(call, :call_count)
        {call, count}
      end)
    after
      for call <- calls, do: :erlang.trace_pattern(call, false, [:local, :call_count])
    end
  end

  defp crawl(context, route, body, limits \\ []) do
    scope = unique_scope("sitemap-entries")
    on_exit(fn -> Store.dispose_scope(scope) end)

    ReqTestSite.stub(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nSitemap: #{context.url}/sitemap.xml\n")
    end)

    ReqTestSite.stub(context.site, "GET", "/start", fn conn ->
      conn |> put_resp_header("content-type", "text/html") |> resp(200, "start")
    end)

    ReqTestSite.stub(context.site, "GET", "/sitemap.xml", fn conn ->
      conn |> put_resp_header("content-type", "application/xml") |> resp(200, body)
    end)

    path = if route == :robots, do: "/start", else: "/sitemap.xml"

    opts =
      [
        max_depths: 2,
        store: Store,
        workers: 1,
        scope: scope,
        retries: 0,
        respect_robots: route == :robots,
        req_options: context.req_options
      ] ++ limits

    {:ok, opts} = start_crawl(context.url <> path, opts)
    await_idle(opts)
  end
end

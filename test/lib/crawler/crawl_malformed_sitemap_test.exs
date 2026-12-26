defmodule Crawler.CrawlMalformedSitemapTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers
  import Plug.Conn

  alias Crawler.Store
  alias Crawler.StoreInspection

  setup do
    scope = unique_scope("malformed-sitemap")
    root = Path.join(tmp(), scope)

    on_exit(fn ->
      Store.dispose_scope(scope)
      remove(root)
    end)

    {:ok, scope: scope, root: root}
  end

  test "a malformed sitemap and a malformed feed are crawled and saved", context do
    sitemap =
      "<urlset version=1><url><loc>/listed?a=1&b=2</loc><note>1 < 2</note></url></urlset>junk"

    feed = """
    <?xml-stylesheet type="text/css" href="feed.css"?>
    <feed xmlns:h="http://www.w3.org/1999/xhtml"><title>A & B</title>
    <entry><link href="/entry"/><content><h:p><h:img src="i.png">&nbsp;</content></entry>
    """

    start = ~s(<a href="/map.xml">Map</a><a href="/feed.xml">Feed</a>)
    expect(context, "/start", "text/html", start)
    expect(context, "/map.xml", "application/xml", sitemap)
    expect(context, "/feed.xml", "application/atom+xml", feed)
    expect(context, "/listed", "text/html", "listed")
    expect(context, "/entry", "text/html", "entry")

    opts = crawl(context, "/start")

    for path <- ["/listed?a=1&b=2", "/entry"],
        do: assert(Store.find_processed({context.url <> path, opts.scope}))

    export = ready_export(opts)
    page = resource_for_url(export, context.url <> "/start")
    map = reference_target(export, page, context.url <> "/map.xml")
    saved = reference_target(export, page, context.url <> "/feed.xml")
    assert_link_opens(export, page, map)
    assert_link_opens(export, page, saved)

    assert read_resource(export, map) == sitemap

    # A sitemap or a feed lists its entries only, so its own references stay online.
    assert read_resource(export, saved) ==
             feed
             |> String.replace("feed.css", context.url <> "/feed.css")
             |> String.replace("i.png", context.url <> "/i.png")
  end

  test "other malformed XML still fails", context do
    expect(context, "/start.xml", "application/xml", "<root><url><loc>/listed</loc></url>")
    opts = crawl(context, "/start.xml")

    assert %{status: :failed, reason: :invalid_xml} =
             StoreInspection.target_outcome(opts.target_handle)
  end

  defp expect(context, path, type, body) do
    ReqTestSite.expect_once(context.site, "GET", path, fn conn ->
      conn |> put_resp_header("content-type", type) |> resp(200, body)
    end)
  end

  defp crawl(context, path) do
    {:ok, opts} =
      start_crawl(context.url <> path,
        scope: context.scope,
        store: Store,
        save_to: context.root,
        workers: 1,
        retries: 0,
        respect_robots: false,
        assets: ["css", "images"],
        req_options: context.req_options
      )

    await_idle(opts)
    opts
  end
end

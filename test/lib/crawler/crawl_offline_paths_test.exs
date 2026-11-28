defmodule Crawler.CrawlOfflinePathsTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers

  alias Crawler.RequestLog
  alias Crawler.Store

  @utf8_bom <<0xEF, 0xBB, 0xBF>>

  test "a trailing slash shares logical identity while preserving response artifacts", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    ReqTestSite.expect_once(site, "GET", "/slash/entry", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, """
      <html>
        <a href="#{url}/slash/foo">a</a>
        <a href="#{url}/slash/foo/">b</a>
      </html>
      """)
    end)

    hits = RequestLog.new()

    for path <- ["/slash/foo", "/slash/foo/"] do
      ReqTestSite.expect_once(site, "GET", path, fn conn ->
        RequestLog.record(hits, conn.request_path)

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/html")
        |> Plug.Conn.resp(200, "FOO")
      end)
    end

    {:ok, opts} =
      start_crawl("#{url}/slash/entry",
        scope: "slash",
        workers: 2,
        save_to: Path.join(tmp(unique_scope("behavior-slash")), "archive"),
        req_options: req_options
      )

    export = ready_export(opts)
    assert RequestLog.frequencies(hits) == %{"/slash/foo" => 1, "/slash/foo/" => 1}
    assert Store.ops_count("slash") == 2
    source = resource_for_url(export, "#{url}/slash/entry")

    hrefs =
      read_resource(export, source) |> Floki.parse_document!() |> Floki.attribute("a", "href")

    assert length(hrefs) == 2

    for {href, index} <- Enum.with_index(hrefs) do
      target = edge_target(export, source, index)
      assert read_resource(export, target) == @utf8_bom <> "FOO"
      assert_opens(export, source, target, href)
    end

    assert leaf = Store.find_processed({"#{url}/slash/foo", "slash"})
    assert Store.find_processed({"#{url}/slash/foo/", "slash"}) == leaf
  end

  test "a directory url keeps relative links inside that directory", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    ReqTestSite.expect_once(site, "GET", "/dir/docs/", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, ~s(<a href="intro">intro</a>))
    end)

    ReqTestSite.expect_once(site, "GET", "/dir/docs/intro", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "INTRO")
    end)

    {:ok, opts} =
      start_crawl("#{url}/dir/docs/",
        scope: "directory",
        workers: 2,
        req_options: req_options
      )

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({"#{url}/dir/docs/intro", "directory"})
      refute Store.find({"#{url}/intro", "directory"})
      refute Store.find({"#{url}/dir/intro", "directory"})
    end)
  end

  test "a dotted directory does not block a child path", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    ReqTestSite.expect_once(site, "GET", "/dot/about.me", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "PARENT")
    end)

    ReqTestSite.expect_once(site, "GET", "/dot/about.me/team", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "CHILD")
    end)

    key = make_ref()

    {:ok, parent} =
      start_crawl("#{url}/dot/about.me",
        scope: "dotted",
        workers: 2,
        save_to: Path.join(tmp(unique_scope("behavior-dotted")), "archive"),
        req_options: req_options,
        parser: Crawler.ManagedSnapshotHelpers.GateParser,
        managed_test_gates: [{"#{url}/dot/about.me", "a", self(), key}]
      )

    assert_receive {:managed_parser_held, ^key, held, _, _, _}, 2_000
    on_exit(fn -> send(held, {:managed_parser_release, key}) end)
    {:ok, child} = start_crawl("#{url}/dot/about.me/team", parent)
    send(held, {:managed_parser_release, key})
    export = ready_export(child)

    assert read_resource(export, resource_for_url(export, "#{url}/dot/about.me")) ==
             @utf8_bom <> "PARENT"

    assert read_resource(export, resource_for_url(export, "#{url}/dot/about.me/team")) ==
             @utf8_bom <> "CHILD"
  end

  test "saved xhtml resolves a directory base and drops the live tag", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    page = "#{url}/xhtml/page"

    ReqTestSite.expect_once(site, "GET", "/xhtml/page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/xhtml+xml")
      |> Plug.Conn.resp(200, """
      <html><head><base href="#{url}/xhtml/dir/" /></head>
      <a href="intro">intro</a></html>
      """)
    end)

    ReqTestSite.expect_once(site, "GET", "/xhtml/dir/intro", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/xhtml+xml")
      |> Plug.Conn.resp(200, "INTRO")
    end)

    {:ok, opts} =
      start_crawl(page,
        scope: "xhtml",
        workers: 2,
        save_to: Path.join(tmp(unique_scope("behavior-xhtml")), "archive"),
        req_options: req_options
      )

    export = ready_export(opts)
    assert Store.find_processed({"#{url}/xhtml/dir/intro", opts.scope})
    source = resource_for_url(export, page)
    target = reference_target(export, source, "#{url}/xhtml/dir/intro")
    html = read_resource(export, source)
    refute html =~ ~r/<base[^>]+href=['"]https?:\/\//i
    assert [href] = html |> Floki.parse_document!() |> Floki.attribute("a", "href")
    assert_opens(export, source, target, href)
    assert target["content_type"] == "application/xhtml+xml"
    assert read_resource(export, target) == "INTRO"
  end

  test "saved html drops a live base href", %{site: site, url: url, req_options: req_options} do
    page = "#{url}/base/page"

    ReqTestSite.expect_once(site, "GET", "/base/page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, """
      <html><head><base href="#{url}/base/dir/"></head>
      <a href="next">next</a></html>
      """)
    end)

    ReqTestSite.expect_once(site, "GET", "/base/dir/next", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "NEXT")
    end)

    {:ok, opts} =
      start_crawl(page,
        scope: "base",
        workers: 2,
        save_to: Path.join(tmp(unique_scope("behavior-base")), "archive"),
        req_options: req_options
      )

    export = ready_export(opts)
    assert Store.find_processed({"#{url}/base/dir/next", opts.scope})
    source = resource_for_url(export, page)
    target = reference_target(export, source, "#{url}/base/dir/next")
    html = read_resource(export, source)
    refute html =~ ~r/<base[^>]+href=['"]https?:\/\//i
    assert [href] = html |> Floki.parse_document!() |> Floki.attribute("a", "href")
    assert_opens(export, source, target, href)
    assert target["content_type"] == "text/html"
    assert read_resource(export, target) == @utf8_bom <> "NEXT"
  end

  @utf8_bom <<0xEF, 0xBB, 0xBF>>

  test "overlapping original and offline links open their distinct saved bodies", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("link-collision")
    root = Path.join(tmp(scope), "archive")
    page = "#{url}/index.html"
    relative = "../#{site.path}/foo.html"
    relative_target = "#{url}/#{site.path}/foo.html"
    absolute_target = "#{url}/foo.html"

    ReqTestSite.expect_once(site, "GET", "/index.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, """
      <a href="#{relative}">relative</a>
      <a href="#{absolute_target}">absolute</a>
      """)
    end)

    ReqTestSite.expect_once(site, "GET", "/#{site.path}/foo.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "relative body")
    end)

    ReqTestSite.expect_once(site, "GET", "/foo.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "absolute body")
    end)

    {:ok, opts} =
      start_crawl(page,
        scope: scope,
        workers: 2,
        max_body: 1_048_576,
        max_analysis_bytes: 16_000_000,
        max_css_work: 5_000,
        max_css_pictures: 1_000,
        retries: 0,
        store: Store,
        save_to: root,
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    export = ready_export(opts)
    assert Store.find_processed({relative_target, scope})
    assert Store.find_processed({absolute_target, scope})

    source = resource_for_url(export, page)

    assert [relative_href, absolute_href] =
             Floki.attribute(Floki.parse_document!(read_resource(export, source)), "a", "href")

    first = edge_target(export, source, 0)
    second = edge_target(export, source, 1)
    refute first["id"] == second["id"]
    assert_opens(export, source, first, relative_href)
    assert_opens(export, source, second, absolute_href)
    assert read_resource(export, first) == @utf8_bom <> "relative body"
    assert read_resource(export, second) == @utf8_bom <> "absolute body"
  end

  test "repeated trailing slashes keep their HTTP requests, stored pages, and files distinct", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    root = Path.join(tmp(unique_scope("crawl-repeated-trailing-slashes")), "archive")
    scope = unique_scope("repeated-trailing-slashes")
    hub = url <> "/trail/entry"
    requests = RequestLog.new()

    paths = [
      "/trail/a",
      "/trail/a/",
      "/trail/a//",
      "/trail/a///",
      "/trail/app.js",
      "/trail/app.js//"
    ]

    serve_pages(site, requests, paths)

    {:ok, opts} =
      start_crawl(hub,
        scope: scope,
        workers: 1,
        store: Store,
        max_depths: 2,
        save_to: root,
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)
    export = ready_export(opts)
    source = resource_for_url(export, hub)
    assert RequestLog.frequencies(requests) == Map.new(["/trail/entry" | paths], &{&1, 1})
    assert Store.ops_count(scope) == 6

    hrefs =
      read_resource(export, source) |> Floki.parse_document!() |> Floki.attribute("a", "href")

    assert length(hrefs) == length(paths) + 1

    for {path, index} <- Enum.with_index(paths ++ ["/trail/a//"]) do
      target = url <> path
      expected = if path == "/trail/a/", do: "BODY:/trail/a", else: "BODY:" <> path
      assert %{body: body} = Store.find_processed({target, scope})
      assert body == expected
      resource = edge_target(export, source, index)
      assert read_resource(export, resource) == expected

      assert_opens(export, source, resource, Enum.at(hrefs, index))
    end

    assert Store.find_processed({url <> "/trail/a", scope}) ==
             Store.find_processed({url <> "/trail/a/", scope})

    saved_paths =
      for {_path, index} <- Enum.with_index(paths), do: edge_target(export, source, index)["path"]

    assert length(Enum.uniq(saved_paths)) == length(paths)
  end

  defp serve_pages(site, requests, paths) do
    ReqTestSite.expect_once(site, "GET", "/trail/entry", fn conn ->
      RequestLog.record(requests, conn.request_path)
      links = Enum.map_join(paths ++ ["/trail/a/x/..//"], "", &~s(<a href="#{&1}">page</a>))

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, links)
    end)

    for path <- paths do
      ReqTestSite.stub(site, "GET", path, fn conn ->
        RequestLog.record(requests, conn.request_path)
        body = if path == "/trail/a/", do: "BODY:/trail/a", else: "BODY:" <> path

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/plain")
        |> Plug.Conn.resp(200, body)
      end)
    end
  end
end

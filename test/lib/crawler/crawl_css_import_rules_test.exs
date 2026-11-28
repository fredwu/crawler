defmodule Crawler.CrawlCssImportRulesTest do
  use Crawler.TestCase, async: false

  import Crawler.ManagedSnapshotHelpers

  test "an import that sets a variable skips its fallback", context do
    app = """
    @import "tokens.css";
    body { background: var(--bg, url("fallback.png")); }
    """

    tokens = """
    :root { --bg: url("shown.png"); }
    """

    serve(context, "/set/start", "text/html", ~s|<link rel="stylesheet" href="app.css">|)
    serve(context, "/set/app.css", "text/css", app)
    serve(context, "/set/tokens.css", "text/css", tokens)
    serve(context, "/set/shown.png", "image/png", "shown")

    root = crawl(context, "/set/start")
    source = resource_for_url(root, page(context, "/set/start"))
    selected = reference_target(root, source, page(context, "/set/app.css"))
    saved = read_resource(root, selected)

    assert saved =~ ~s|url("fallback.png")|
    assert saved =~ "var(--bg"
  end

  test "a missing import still loads the fallback picture", context do
    sheet = """
    @import "/missing/tokens.css";
    body { background: var(--bg, url("fallback.png")); }
    """

    serve(context, "/defer/start", "text/html", ~s|<link rel="stylesheet" href="sheet.css">|)
    serve(context, "/defer/sheet.css", "text/css", sheet)
    serve_missing(context, "/missing/tokens.css")
    serve(context, "/defer/fallback.png", "image/png", "fallback")

    root = crawl(context, "/defer/start")
    source = resource_for_url(root, page(context, "/defer/start"))
    selected = reference_target(root, source, page(context, "/defer/sheet.css"))
    saved = read_resource(root, selected)

    sheet = selected
    fallback = reference_target(root, sheet, page(context, "/defer/fallback.png"))
    assert saved =~ ~s|url("#{relative_reference(sheet, fallback)}")|
    assert_link_opens(root, sheet, fallback)
    assert read_resource(root, fallback) == "fallback"
    assert saved =~ page(context, "/missing/tokens.css")
  end

  test "a shared stylesheet joins the next document style group", context do
    sheet = """
    @property --mark { syntax: "<url>"; inherits: true; initial-value: url("init.png"); }
    :root { --logo: url("logo.png"); --mark: url("mark.png"); --idle: url("idle.png"); }
    """

    serve(context, "/pages/a.html", "text/html", """
    <link rel="stylesheet" href="/css/sheet.css">
    <a href="/pages/b.html">Next</a>
    """)

    serve(context, "/pages/b.html", "text/html", """
    <link rel="stylesheet" href="/css/sheet.css">
    <style>
      body { background: var(--logo); }
      h1 { background: var(--mark); }
    </style>
    """)

    serve(context, "/css/sheet.css", "text/css", sheet)
    serve(context, "/pages/logo.png", "image/png", "logo")
    serve(context, "/css/mark.png", "image/png", "mark")

    crawl(context, "/pages/a.html", workers: 1)
  end

  defp serve(%{site: site}, path, type, body) do
    ReqTestSite.expect_once(site, "GET", path, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", type)
      |> Plug.Conn.resp(200, body)
    end)
  end

  defp serve_missing(%{site: site}, path) do
    ReqTestSite.expect_once(site, "GET", path, fn conn ->
      Plug.Conn.resp(conn, 404, "missing")
    end)
  end

  defp crawl(context, path, extra \\ []) do
    scope = unique_scope("css-import")

    {:ok, opts} =
      start_crawl(
        page(context, path),
        Keyword.merge(
          [
            scope: scope,
            assets: ["css", "images"],
            max_depths: 3,
            retries: 0,
            workers: 1,
            max_body: 1_048_576,
            max_analysis_bytes: 16_000_000,
            max_manifest_bytes: 16 * 1024 * 1024,
            max_css_work: 5_000,
            max_css_pictures: 1_000,
            save_to: tmp(scope, "archive"),
            req_options: context.req_options
          ],
          extra
        )
      )

    ready_export(opts)
  end

  defp page(%{url: url}, path), do: url <> path
end

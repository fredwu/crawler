defmodule Crawler.CrawlHTMLReferencesTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers

  alias Crawler.Store

  test "fetches active image candidates once and preserves ignored matching attributes offline",
       %{
         site: site,
         url: url,
         req_options: req_options
       } do
    scope = unique_scope("html-attribute-eligibility")
    root = Path.join(tmp(), scope <> "-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    on_exit(fn -> File.rm_rf(root) end)
    page = url <> "/index.html"

    ignored =
      ~s|<img imagesrcset="shared.png 1x, ignored.png 2x">| <>
        ~s|<source imagesrcset="shared.png 1x, ignored.png 2x">| <>
        ~s|<link imagesrcset="shared.png 1x, ignored.png 2x">| <>
        ~s|<link rel="preload" as=" image " href="ignored.png" imagesrcset="shared.png 1x">| <>
        ~s|<link rel="&#160;preload&#160;" as="image" href="ignored.png" imagesrcset="shared.png 1x">| <>
        ~s|<meta http-equiv=" refresh " content="0; next.html">|

    source =
      ignored <>
        ~s|<img src="shared.png" srcset="shared.png 1x">| <>
        ~s|<source srcset="shared.png 1x">| <>
        ~s|<link rel="alternate&#9;PRELOAD" as="IM&#65;GE" imagesrcset="shared.png&#32;1x">| <>
        ~s|<meta http-equiv="ReFrEsH" content="0; next.html">|

    ReqTestSite.expect_once(site, "GET", "/index.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, source)
    end)

    ReqTestSite.expect_once(site, "GET", "/shared.png", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(200, "IMAGE")
    end)

    ReqTestSite.expect_once(site, "GET", "/next.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "NEXT")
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
        max_depths: 2,
        assets: ["images"],
        store: Store,
        save_to: root,
        req_options: req_options
      )

    export = ready_export(opts)
    source_resource = resource_for_url(export, page)

    [image, candidate, source_candidate, preload, next] =
      for index <- 0..4, do: edge_target(export, source_resource, index)

    image_href = relative_reference(source_resource, image)
    candidate_href = relative_reference(source_resource, candidate)
    source_href = relative_reference(source_resource, source_candidate)
    preload_href = relative_reference(source_resource, preload)
    next_href = relative_reference(source_resource, next)

    expected =
      ignored <>
        ~s|<img src="#{image_href}" srcset="#{candidate_href} 1x">| <>
        ~s|<source srcset="#{source_href} 1x">| <>
        ~s|<link rel="alternate&#9;PRELOAD" as="IM&#65;GE" imagesrcset="#{preload_href}&#32;1x">| <>
        ~s|<meta http-equiv="ReFrEsH" content="0; #{next_href}">|

    assert read_resource(export, source_resource) == <<0xEF, 0xBB, 0xBF>> <> expected
    refute Store.find_processed({url <> "/ignored.png", scope})

    for {target, href} <- [
          {image, image_href},
          {candidate, candidate_href},
          {source_candidate, source_href},
          {preload, preload_href}
        ] do
      assert target["url"] == url <> "/shared.png"
      assert Store.find_processed({target["url"], scope})
      assert read_resource(export, target) == "IMAGE"
      assert_opens(export, source_resource, target, href)
    end

    assert next["url"] == url <> "/next.html"
    assert Store.find_processed({next["url"], scope})
    assert read_resource(export, next) == <<0xEF, 0xBB, 0xBF>> <> "NEXT"
    assert_opens(export, source_resource, next, next_href)
  end

  test "CSS role still fetches a repeated navigation URL at the depth boundary", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("html-reference-depth")
    root = Path.join(tmp(), scope <> "-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    on_exit(fn -> File.rm_rf(root) end)
    page = url <> "/page"
    asset = url <> "/asset.png"

    source =
      ~s|<a href="asset.png" style="background:url(asset.png)">A</a>| <>
        ~s|<a href="asset.png">B</a><a href="./asset.png">C</a>|

    ReqTestSite.expect_once(site, "GET", "/page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, source)
    end)

    ReqTestSite.expect_once(site, "GET", "/asset.png", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(200, "IMAGE")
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
        max_depths: 1,
        assets: ["css"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({asset, scope})
    end)

    export = ready_export(opts)
    source_resource = resource_for_url(export, page)
    image = edge_target(export, source_resource, 1)
    assert read_resource(export, image) == "IMAGE"
    target = relative_reference(source_resource, image)
    assert_opens(export, source_resource, image, target)

    assert read_resource(export, source_resource) ==
             <<0xEF, 0xBB, 0xBF>> <>
               ~s|<a href="#{asset}" style="background:url(#{target})">A</a>| <>
               ~s|<a href="#{asset}">B</a><a href="#{asset}">C</a>|
  end

  test "browser ignored script sources do not make requests", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("html-script-source")
    page = url <> "/page"

    source =
      ~s|<script type="application/ld+json" src="ignored.json">import './ignored.js';</script>| <>
        ~s|<script type="module" src="app.js">import './ignored.js';</script>|

    ReqTestSite.expect_once(site, "GET", "/page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, source)
    end)

    ReqTestSite.expect_once(site, "GET", "/app.js", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/javascript")
      |> Plug.Conn.resp(200, "export {};")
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
        assets: ["js"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({url <> "/app.js", scope})
    end)

    refute Store.find({url <> "/ignored.json", scope})
    refute Store.find({url <> "/ignored.js", scope})
  end

  test "SVG href authority prevents fallback requests and preserves saved source", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("svg-href-selection")
    root = Path.join(tmp(), scope <> "-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    on_exit(fn -> File.rm_rf(root) end)
    page = url <> "/index.html"

    source =
      "<svg>" <>
        ~s|<a xlink:href="ignored.svg" href="shared.svg"/>| <>
        ~s|<image href="shared.svg" xlink:href="ignored.svg"/>| <>
        ~s|<use xlink:href="shared.svg"/>| <>
        ~s|<a href="" xlink:href="ignored.svg"/>| <>
        ~s|<image href="" href="ignored.svg" xlink:href="ignored.svg"/>| <>
        ~s|<use href="" xlink:href="ignored.svg"/>| <>
        "</svg>"

    ReqTestSite.expect_once(site, "GET", "/index.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, source)
    end)

    requests = :counters.new(1, [:atomics])

    ReqTestSite.expect(site, "GET", "/shared.svg", fn conn ->
      :counters.add(requests, 1, 1)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/svg+xml")
      |> Plug.Conn.resp(200, "<svg/>")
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
        max_depths: 2,
        assets: ["images"],
        store: Store,
        save_to: root,
        req_options: req_options
      )

    export = ready_export(opts)
    assert :counters.get(requests, 1) == 2
    source_resource = resource_for_url(export, page)
    shared = url <> "/shared.svg"

    edges =
      export.manifest["references"]
      |> Enum.filter(&(&1["from"] == source_resource["id"] and &1["url"] == shared))
      |> Enum.sort_by(& &1["edge"])

    assert [document_edge, image_edge, use_edge] = edges
    document = edge_target(export, source_resource, document_edge["edge"])
    image = edge_target(export, source_resource, image_edge["edge"])
    use = edge_target(export, source_resource, use_edge["edge"])
    document_href = relative_reference(source_resource, document)
    image_href = relative_reference(source_resource, image)
    use_href = relative_reference(source_resource, use)

    expected =
      "<svg>" <>
        ~s|<a xlink:href="ignored.svg" href="#{document_href}"/>| <>
        ~s|<image href="#{image_href}" xlink:href="ignored.svg"/>| <>
        ~s|<use xlink:href="#{use_href}"/>| <>
        ~s|<a href="" xlink:href="ignored.svg"/>| <>
        ~s|<image href="" href="ignored.svg" xlink:href="ignored.svg"/>| <>
        ~s|<use href="" xlink:href="ignored.svg"/>| <>
        "</svg>"

    assert read_resource(export, source_resource) == <<0xEF, 0xBB, 0xBF>> <> expected
    refute Store.find({url <> "/ignored.svg", scope})
    assert Store.find_processed({shared, scope})

    for {target, href} <- [{document, document_href}, {image, image_href}, {use, use_href}] do
      assert_opens(export, source_resource, target, href)
      assert read_resource(export, target) == "<svg/>"
    end
  end
end

defmodule Crawler.CrawlCssTokensTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers

  alias Crawler.RequestLog
  alias Crawler.Store

  test "CSS hash payloads stay literal while real URL functions fetch and open their assets", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("css-hash-context")
    root = tmp(scope, "archive")
    page = "#{url}/css-hash-page"
    css = "#{url}/assets/hash.css"
    image = "#{url}/assets/real.png"

    opaque =
      ~S|.x{--same:#url(real.png);--opaque:#url(hidden.png);--escaped:#\75rl(escaped.png);--set:#image-set("hidden-set.png" 1x);}|

    stylesheet = opaque <> ~S|.live{background:u\72l(real.png)}|

    ReqTestSite.expect_once(site, "GET", "/css-hash-page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, ~s|<link rel="stylesheet" href="/assets/hash.css">|)
    end)

    ReqTestSite.expect_once(site, "GET", "/assets/hash.css", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/css")
      |> Plug.Conn.resp(200, stylesheet)
    end)

    ReqTestSite.expect_once(site, "GET", "/assets/real.png", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(200, "IMAGE /assets/real.png")
    end)

    {:ok, opts} =
      start_crawl(page,
        scope: scope,
        workers: 2,
        retries: 0,
        store: Store,
        save_to: root,
        assets: ["css", "images"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    export = ready_export(opts)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({css, scope})
      assert Store.find_processed({image, scope})
    end)

    page_resource = resource_for_url(export, page)
    css_resource = reference_target(export, page_resource, css)

    assert read_resource(export, css_resource) ==
             opaque <>
               ~s|.live{background:u\\72l(#{relative_reference(css_resource, reference_target(export, css_resource, image))})}|

    assert_link_opens(export, page_resource, css_resource)
    assert_link_opens(export, css_resource, reference_target(export, css_resource, image))

    assert read_resource(export, reference_target(export, css_resource, image)) ==
             "IMAGE /assets/real.png"

    for name <- ["hidden.png", "escaped.png", "hidden-set.png"] do
      refute Store.find({"#{url}/assets/#{name}", scope})
      refute Enum.any?(export.manifest["resources"], &(&1["url"] == "#{url}/assets/#{name}"))
    end
  end

  test "CSS URL comment-looking payloads fetch their full path and bad URL targets stay unfetched",
       %{
         site: site,
         url: url,
         req_options: req_options
       } do
    scope = unique_scope("css-url-comments")
    root = tmp(scope, "archive")
    page = "#{url}/css-comment-page"
    css = "#{url}/assets/comments.css"
    comment_image = "#{url}/*draft*/image.png"
    image = "#{url}/assets/real.png"

    invalid =
      ~s|url(/*draft*/"quoted.png"),url(spaced.png /**/),url(/**/'single.png')|

    stylesheet =
      ~s|.x{background:url( /*draft*/image.png ),url("real.png"/* after */),#{invalid}}|

    ReqTestSite.expect_once(site, "GET", "/css-comment-page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, ~s|<link rel="stylesheet" href="/assets/comments.css">|)
    end)

    ReqTestSite.expect_once(site, "GET", "/assets/comments.css", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/css")
      |> Plug.Conn.resp(200, stylesheet)
    end)

    for path <- ["/*draft*/image.png", "/assets/real.png"] do
      ReqTestSite.expect_once(site, "GET", path, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "image/png")
        |> Plug.Conn.resp(200, "IMAGE #{path}")
      end)
    end

    {:ok, opts} =
      start_crawl(page,
        scope: scope,
        workers: 2,
        retries: 0,
        store: Store,
        save_to: root,
        assets: ["css", "images"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    export = ready_export(opts)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({css, scope})
      assert Store.find_processed({image, scope})
      assert Store.find_processed({comment_image, scope})
    end)

    page_resource = resource_for_url(export, page)
    css_resource = reference_target(export, page_resource, css)

    assert read_resource(export, css_resource) ==
             ~s|.x{background:url( #{relative_reference(css_resource, reference_target(export, css_resource, comment_image))} ),url("#{relative_reference(css_resource, reference_target(export, css_resource, image))}"/* after */),#{invalid}}|

    assert_link_opens(export, page_resource, css_resource)
    assert_link_opens(export, css_resource, reference_target(export, css_resource, image))
    assert_link_opens(export, css_resource, reference_target(export, css_resource, comment_image))

    assert read_resource(export, reference_target(export, css_resource, comment_image)) ==
             "IMAGE /*draft*/image.png"

    for name <- ["image.png", "quoted.png", "spaced.png", "single.png"] do
      refute Store.find({"#{url}/assets/#{name}", scope})
      refute Enum.any?(export.manifest["resources"], &(&1["url"] == "#{url}/assets/#{name}"))
    end
  end

  test "CSS literals stay unchanged and escaped URL values open the asset that was fetched", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("css-token-context")
    root = tmp(scope, "archive")
    page = "#{url}/css-token-page"
    css = "#{url}/assets/app.css"
    escaped_image = "#{url}/assets/foo)bar.png"
    image = "#{url}/assets/real.png"

    literal =
      ~S|.label{content:"url(real.png) url(hidden.png) @import 'hidden.css'; image-set('hidden-set.png' 1x)"}|

    stylesheet = literal <> ~S|.live{background:url(real.png),url(foo\)bar.png)}|

    ReqTestSite.expect_once(site, "GET", "/css-token-page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, ~s|<link rel="stylesheet" href="/assets/app.css">|)
    end)

    ReqTestSite.expect_once(site, "GET", "/assets/app.css", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/css")
      |> Plug.Conn.resp(200, stylesheet)
    end)

    for path <- ["/assets/real.png", "/assets/foo)bar.png"] do
      ReqTestSite.expect_once(site, "GET", path, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "image/png")
        |> Plug.Conn.resp(200, "IMAGE #{path}")
      end)
    end

    {:ok, opts} =
      start_crawl(page,
        scope: scope,
        workers: 2,
        retries: 0,
        store: Store,
        save_to: root,
        assets: ["css", "images"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    export = ready_export(opts)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({css, scope})
      assert Store.find_processed({image, scope})
      assert Store.find_processed({escaped_image, scope})
    end)

    page_resource = resource_for_url(export, page)
    css_resource = reference_target(export, page_resource, css)

    assert read_resource(export, css_resource) ==
             literal <>
               ~s|.live{background:url(#{relative_reference(css_resource, reference_target(export, css_resource, image))}),url(#{relative_reference(css_resource, reference_target(export, css_resource, escaped_image))})}|

    assert_link_opens(export, page_resource, css_resource)
    assert_link_opens(export, css_resource, reference_target(export, css_resource, image))
    assert_link_opens(export, css_resource, reference_target(export, css_resource, escaped_image))

    assert read_resource(export, reference_target(export, css_resource, escaped_image)) ==
             "IMAGE /assets/foo)bar.png"

    for name <- ["hidden.png", "hidden.css", "hidden-set.png"] do
      refute Store.find({"#{url}/assets/#{name}", scope})
      refute Enum.any?(export.manifest["resources"], &(&1["url"] == "#{url}/assets/#{name}"))
    end
  end

  test "raw style queries and decoded attribute queries fetch their own files", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("style-text")
    root = tmp(scope, "archive")
    page = "#{url}/style-page"
    raw_target = "#{url}/assets/asset.png?x=1&amp;y=2"
    attribute_target = "#{url}/assets/asset.png?x=1&y=2"
    requests = RequestLog.new()

    ReqTestSite.expect_once(site, "GET", "/style-page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, """
      <base href="/assets/">
      <style>.raw { background: url("asset.png?x=1&amp;y=2") }</style>
      <div style="background:url(&quot;asset.png?x=1&amp;y=2&quot;)"></div>
      """)
    end)

    ReqTestSite.expect(site, "GET", "/assets/asset.png", fn conn ->
      RequestLog.record(requests, conn.query_string)

      body =
        case conn.query_string do
          "x=1&amp;y=2" -> "raw style asset"
          "x=1&y=2" -> "attribute style asset"
        end

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(200, body)
    end)

    {:ok, opts} =
      start_crawl(page,
        scope: scope,
        workers: 2,
        retries: 0,
        store: Store,
        save_to: root,
        assets: ["css", "images"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({raw_target, scope})
      assert Store.find_processed({attribute_target, scope})
    end)

    export = ready_export(opts)
    source = resource_for_url(export, page)

    assert RequestLog.frequencies(requests) == %{"x=1&amp;y=2" => 1, "x=1&y=2" => 1}

    assert read_resource(export, reference_target(export, source, raw_target)) ==
             "raw style asset"

    assert read_resource(export, reference_target(export, source, attribute_target)) ==
             "attribute style asset"

    body = read_resource(export, source)

    assert [raw_reference] =
             Regex.run(~r/<style>.*?url\("([^"]+)"\)/s, body, capture: :all_but_first)

    assert [attribute_reference] =
             Regex.run(~r/<div style="background:url\(&quot;([^&]+)&quot;\)"/, body,
               capture: :all_but_first
             )

    assert_opens(export, source, reference_target(export, source, raw_target), raw_reference)

    assert_opens(
      export,
      source,
      reference_target(export, source, attribute_target),
      attribute_reference
    )
  end
end

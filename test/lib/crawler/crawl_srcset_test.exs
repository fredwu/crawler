defmodule Crawler.CrawlSrcsetTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers

  alias Crawler.Store

  test "data-first srcset and imagesrcset candidates open their saved files", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("data-first-srcset")
    root = Path.join(tmp(), scope <> "-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    on_exit(fn -> File.rm_rf(root) end)
    page = "#{url}/srcset-page"
    image = "#{url}/image.png"
    preload = "#{url}/preload.png"
    data = "data:image/png;base64,YQ=="

    ReqTestSite.expect_once(site, "GET", "/srcset-page", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, """
      <img srcset="#{data} 1x, image.png 2x">
      <link rel="preload" as="image" imagesrcset="#{data} 1x, preload.png 2x">
      """)
    end)

    ReqTestSite.expect_once(site, "GET", "/image.png", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(200, "image candidate")
    end)

    ReqTestSite.expect_once(site, "GET", "/preload.png", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(200, "preload candidate")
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
        assets: ["images"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    export = ready_export(opts)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({image, scope})
      assert Store.find_processed({preload, scope})
    end)

    source = resource_for_url(export, page)
    image_resource = reference_target(export, source, image)
    preload_resource = reference_target(export, source, preload)
    image_href = relative_reference(source, image_resource)
    preload_href = relative_reference(source, preload_resource)

    assert read_resource(export, image_resource) == "image candidate"
    assert read_resource(export, preload_resource) == "preload candidate"

    assert read_resource(export, source) ==
             <<0xEF, 0xBB, 0xBF>> <>
               """
               <img srcset="#{data} 1x, #{image_href} 2x">
               <link rel="preload" as="image" imagesrcset="#{data} 1x, #{preload_href} 2x">
               """

    assert_opens(export, source, image_resource, image_href)
    assert_opens(export, source, preload_resource, preload_href)
  end

  test "encoded srcset boundaries fetch both candidates and retain the base target offline", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("srcset-source")
    root = Path.join(tmp(), scope <> "-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    on_exit(fn -> File.rm_rf(root) end)
    page = url <> "/index.html"

    source =
      ~s|<base href="/docs/" target="_blank">| <>
        ~s|<img srcset="a.png&#32;1x&#44;&#x20;b.png&#x09;2x">| <>
        ~s|<link rel="preload" as="image" imagesrcset="a.png&#32;1x&#44;&#x20;b.png&#x09;2x">|

    ReqTestSite.expect_once(site, "GET", "/index.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, source)
    end)

    for name <- ["a", "b"] do
      ReqTestSite.expect_once(site, "GET", "/docs/#{name}.png", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "image/png")
        |> Plug.Conn.resp(200, "IMAGE #{name}")
      end)
    end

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

    [image_a, image_b, preload_a, preload_b] =
      for index <- 0..3, do: edge_target(export, source_resource, index)

    a = relative_reference(source_resource, image_a)
    b = relative_reference(source_resource, image_b)
    preload_a_href = relative_reference(source_resource, preload_a)
    preload_b_href = relative_reference(source_resource, preload_b)

    expected =
      ~s|<base target="_blank">| <>
        ~s|<img srcset="#{a}&#32;1x&#44;&#x20;#{b}&#x09;2x">| <>
        ~s|<link rel="preload" as="image" imagesrcset="#{preload_a_href}&#32;1x&#44;&#x20;#{preload_b_href}&#x09;2x">|

    assert read_resource(export, source_resource) == <<0xEF, 0xBB, 0xBF>> <> expected

    for {target, href, name} <- [
          {image_a, a, "a"},
          {image_b, b, "b"},
          {preload_a, preload_a_href, "a"},
          {preload_b, preload_b_href, "b"}
        ] do
      assert target["url"] == url <> "/docs/#{name}.png"
      assert Store.find_processed({target["url"], scope})
      assert read_resource(export, target) == "IMAGE #{name}"
      assert_opens(export, source_resource, target, href)
    end
  end
end

defmodule Crawler.Parser.ReferenceDiscoveryTest do
  use Crawler.TestCase, async: true

  alias Crawler.Parser

  test "skips non-navigation links and resolves protocol-relative and fragment links" do
    opts = %{referrer_url: "http://example.com/dir/page", assets: ["js"]}

    assert [nil] == links(~s|<a href="mailto:a@b.c">x</a>|, opts)
    assert [nil] == links(~s|<a href="javascript:void(0)">x</a>|, opts)

    assert [{"link", "//cdn.example/lib.js", "src", "http://cdn.example/lib.js"}] ==
             links(~s|<script src="//cdn.example/lib.js"></script>|, opts)

    assert [nil] == links(~s|<a href=" javascript:alert(1)">x</a>|, opts)

    assert [{"link", "#top", "href", "http://example.com/dir/page"}] ==
             links(~s|<a href="#top">x</a>|, opts)
  end

  for {tag, attribute, attrs} <- [
        {"img", "srcset", ""},
        {"link", "imagesrcset", ~s| rel="preload" as="image"|}
      ] do
    test "preserves commas inside #{attribute} URLs and separates descriptor commas" do
      attribute = unquote(attribute)
      candidates = "https://cdn.example/c_fill,w_400/photo.jpg 1x,next.jpg 2x, bare.jpg,"

      html = ~s|<#{unquote(tag)}#{unquote(attrs)} #{attribute}="#{candidates}">|
      opts = %{referrer_url: "http://example.com/dir/page", assets: ["images"]}

      assert links(html, opts) == [
               [
                 {attribute, "https://cdn.example/c_fill,w_400/photo.jpg"},
                 {"link", "next.jpg", attribute, "http://example.com/dir/next.jpg"},
                 {"link", "bare.jpg", attribute, "http://example.com/dir/bare.jpg"}
               ]
             ]
    end
  end

  test "preserves whitespace-free comma URLs and skips complete data candidates" do
    assert [
             [
               {"link", "a.jpg,b.jpg", "srcset", "http://example.com/dir/a.jpg,b.jpg"},
               {"link", "next.jpg", "srcset", "http://example.com/dir/next.jpg"}
             ]
           ] ==
             links(
               ~s|<img srcset="a.jpg,b.jpg, DATA:image/png;base64,AAAA 1x,next.jpg 2x">|,
               %{referrer_url: "http://example.com/dir/page", assets: ["images"]}
             )
  end

  test "skips data srcset fragments and still follows a css file without the css flag" do
    parent = self()

    Parser.parse_links(
      ~s(<img srcset="data:image/png;base64,AAAA 1x, c.jpg 2x">),
      %{
        assets: ["images"],
        html_tag: "a",
        content_type: "text/html",
        referrer_url: "http://example.com/archive/page"
      },
      fn element, _opts -> send(parent, {:link, element}) end
    )

    assert_receive {:link, {"link", "c.jpg", "srcset", "http://example.com/archive/c.jpg"}}
    refute_receive {:link, _}, 50

    Parser.parse_links(
      ~s(<img srcset="DATA:image/png;base64,AAAA 1x, c.jpg 2x">),
      %{
        assets: ["images"],
        html_tag: "a",
        content_type: "text/html",
        referrer_url: "http://example.com/archive/page"
      },
      fn element, _opts -> send(parent, {:upper, element}) end
    )

    assert_receive {:upper, {"link", "c.jpg", "srcset", "http://example.com/archive/c.jpg"}}
    refute_receive {:upper, _}, 50

    Parser.parse_links(
      "body { background: url(a.png) }",
      %{
        content_type: "text/css",
        html_tag: "a",
        assets: [],
        referrer_url: "http://example.com/a.css"
      },
      fn element, _opts -> send(parent, {:css, element}) end
    )

    assert_receive {:css, {"link", "a.png", "href", "http://example.com/a.png"}}

    Parser.parse_links(
      ~s|<div style="background: url(&#x27;hex.png&#x27;)"></div>|,
      %{
        assets: ["css"],
        html_tag: "a",
        content_type: "text/html",
        referrer_url: "http://example.com/page"
      },
      fn element, _opts -> send(parent, {:hex, element}) end
    )

    assert_receive {:hex, {"link", "hex.png", "href", "http://example.com/hex.png"}}
  end

  defp links(html, opts) do
    Parser.parse_links(
      html,
      Map.merge(%{content_type: "text/html", html_tag: "a"}, opts),
      fn element, _opts -> element end
    )
  end
end

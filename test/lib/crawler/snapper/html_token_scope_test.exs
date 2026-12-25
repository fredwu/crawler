defmodule Crawler.Snapper.HTMLTokenScopeTest do
  use Crawler.OfflineLinkCase, async: true

  import Crawler.ParseHelpers

  alias Crawler.Parser

  # `Crawler.HTMLTokenScopeTest` has the other places where a tag can end early.
  test "an unfinished tag is neither discovered nor rewritten at EOF" do
    source = ~s|<a href="next|
    assert discovered(source) == []
    assert rewrite(source, @page) == source

    prefix = ~s|<a href="real">Real</a>|
    target = "http://example.com/blog/real"
    assert discovered(prefix <> source) == [target]
    assert rewrite(prefix <> source, @page) == ~s|<a href="#{target}">Real</a>| <> source
  end

  test "an unfinished base cannot change the preceding real anchor destination" do
    source = ~s|<a href="next">Real</a><base href="/wrong/"|
    target = "http://example.com/blog/next"
    assert discovered(source) == [target]
    assert html_base_tags(source) == []
    assert rewrite(source, @page) == ~s|<a href="#{target}">Real</a><base href="/wrong/"|
  end

  # `Crawler.HTMLTokenScopeTest` has the other ancestors that cannot close a template.
  test "links and a base stay inert until their template closes" do
    inert =
      ~s|<div><template></div><base href="/wrong/"><a href="next">In</a><img src="wrong.png">|

    source = inert <> ~s|</template><a href="next">Out</a>|
    target = "http://example.com/blog/next"

    assert discovered(source) == [target]
    assert html_base_tags(source) == []
    assert rewrite(source, @page) == inert <> ~s|</template><a href="#{target}">Out</a>|
  end

  test "malformed ancestor closes cannot expose either nested template's references" do
    inert =
      ~s|<div><template><section><template></div></section><a href="next">Inner</a>| <>
        ~s|</template><base href="/wrong/"><a href="next">Outer</a>|

    source = inert <> ~s|</template><a href="next">Out</a>|
    target = "http://example.com/blog/next"

    assert discovered(source) == [target]
    assert rewrite(source, @page) == inert <> ~s|</template><a href="#{target}">Out</a>|
  end

  test "a real matching foreign close after a template restores subsequent HTML references" do
    inert =
      ~s|<svg><foreignObject><template></svg><a href="next">In</a></template></foreignObject></svg>|

    source = inert <> ~s|<a href="next">Out</a>|
    target = "http://example.com/blog/next"

    assert discovered(source) == [target]
    assert rewrite(source, @page) == inert <> ~s|<a href="#{target}">Out</a>|
  end

  defp discovered(source) do
    source
    |> Parser.parse_links(
      %{
        url: @page,
        referrer_url: @page,
        content_type: "text/html",
        html_tag: "a",
        assets: ["images", "js", "css"],
        depth: 1,
        max_depths: 3
      },
      fn
        {_attribute, url}, _opts -> url
        {"link", _raw, _attribute, url}, _opts -> url
      end
    )
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end
end

defmodule Crawler.HTMLCharacterReferencesTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans
  alias Crawler.HTMLSpans.Util
  alias Crawler.Parser

  @url "https://example.test/index.html"

  describe "attribute values follow the HTML character reference rules" do
    test "legacy named references decode without a semicolon" do
      assert decoded("a=1&amp") == "a=1&"
      assert decoded("a=1&amp b") == "a=1& b"
      assert decoded("&copy 2026") == "© 2026"
      assert decoded("&not;x") == "¬x"
      assert decoded("&AMP") == "&"
    end

    test "a legacy reference before an equals sign or alphanumeric stays literal" do
      assert decoded("?x=1&copy=2") == "?x=1&copy=2"
      assert decoded("&ampx") == "&ampx"
      assert decoded("&notit;") == "&notit;"
      assert decoded("&amp1") == "&amp1"
    end

    test "named references without a legacy form need their semicolon" do
      assert decoded("&notin;") == "∉"
      assert decoded("&notin") == "&notin"
      assert decoded("&hellip") == "&hellip"
      assert decoded("&hellip;") == "…"
      assert decoded("&nGt;") == "≫⃒"
      assert decoded("&unknown;") == "&unknown;"
    end

    test "numeric references decode with or without a semicolon" do
      assert decoded("&#38") == "&"
      assert decoded("&#x26;b") == "&b"
      assert decoded("&#X26") == "&"
      assert decoded("&#0;") == "�"
      assert decoded("&#xD800;") == "�"
      assert decoded("&#x110000;") == "�"
      assert decoded("&#99999999999999999999;") == "�"
      assert decoded("&#x80;") == "€"
      assert decoded("&#x81;") == <<0x81::utf8>>
      assert decoded("&#;") == "&#;"
      assert decoded("&#x;") == "&#x;"
    end

    test "segments map each decoded reference to its source bytes" do
      assert {:ok, {"a&b", [{0, 1, 0, 1}, {1, 1, 1, 5}, {2, 1, 6, 1}]}, _budget} =
               Util.decode_result("a&amp;b", Budget.unlimited())

      assert {:ok, {"a& b", [{0, 1, 0, 1}, {1, 1, 1, 4}, {2, 2, 5, 2}]}, _budget} =
               Util.decode_result("a&amp b", Budget.unlimited())

      assert {:ok, {"a&ampb", nil}, _budget} =
               Util.decode_result("a&ampb", Budget.unlimited())
    end
  end

  test "discovery resolves a link with a legacy reference in its query" do
    body = ~s(<a href="/search?q=1&amp">a</a><a href="/p?a=1&copy=2">b</a>)

    opts = %{
      url: @url,
      referrer_url: @url,
      content_type: "text/html",
      html_tag: "a",
      depth: 1
    }

    assert [
             {"link", "/search?q=1&", "href", "https://example.test/search?q=1&"},
             {"link", "/p?a=1&copy=2", "href", "https://example.test/p?a=1&copy=2"}
           ] = Parser.parse_links(body, opts, fn element, _opts -> element end)
  end

  defp decoded(value) do
    [tag] = HTMLSpans.tags(~s(<i v="#{value}">))
    [attribute] = tag.attributes
    attribute.decoded
  end
end

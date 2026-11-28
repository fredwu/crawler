defmodule Crawler.Parser.CssParser.HashTest do
  use ExUnit.Case, async: true

  import Crawler.CssReferenceHelpers

  import Crawler.ParseHelpers

  alias Crawler.Analysis

  test "hash names cannot create URL functions or image-set candidates" do
    for hash <- ["#url", ~S|#\75rl|, ~S|#u\72l|, ~S|#\000075 rl|, "#0url", "#éurl"] do
      opaque = ".x{--opaque:#{hash}(hidden.png);"
      source = opaque <> "background:url(real.png)}"
      assert css_values(source) == ["real.png"]
      assert [%{start: start, length: length, value: "real.png"}] = css_tokens(source)
      assert binary_part(source, start, length) == "real.png"
      assert render_css(source, "hidden.png", "wrong.png") == source

      assert render_css(source, "real.png", "saved.png") ==
               opaque <> "background:url(saved.png)}"
    end

    for hash <- ["#image-set", ~S|#\69mage-set|, "#-webkit-image-set"] do
      source = "#{hash}(\"hidden.png\" 1x);image-set(\"real.png\" 1x)"
      assert css_values(source) == ["real.png"]
      assert render_css(source, "hidden.png", "wrong.png") == source
    end
  end

  test "hash tokens preserve source bytes and comment positions around real functions" do
    opaque = ~S|.x{--opaque:#\75rl(real.png);--name:#1\000075 rl;}|
    comment = "/* café */"
    source = opaque <> comment <> ~S|.y{background:u\72l(real.png)}|
    assert css_comment_spans(source) == [{byte_size(opaque), byte_size(comment)}]

    assert render_css(source, "real.png", "saved.png") ==
             opaque <> comment <> ~S|.y{background:u\72l(saved.png)}|
  end

  test "real URL functions remain discoverable after hash delimiters and inside simple blocks" do
    for hash <- ["# ", "#;", "#\\\n", "#\\\r\n", "#\\\f"] do
      assert css_values(hash <> "url(real.png)") == ["real.png"]
    end

    assert css_values("#url(url(real.png))") == ["real.png"]

    assert css_values(~s|image-set(#url(hidden.png) 1x,"real.png" 2x)|) ==
             ["real.png"]
  end

  defp render_css(source, value, path) do
    opts = %{
      url: "https://example.test/styles/main.css",
      content_type: "text/css",
      assets: ["css", "images"]
    }

    assert {:ok, analysis} = Analysis.analyze(source, opts)
    assert {:ok, collection} = Analysis.occurrences_result(analysis, opts)

    assert {:ok, bound} =
             Analysis.bind(collection, fn ref ->
               if ref.source_role == :css and ref.context.html_tag == "link" and
                    ref.value == value,
                  do: %{fixture: :css_resource, path: path}
             end)

    assert {:ok, rendered} =
             Analysis.render(analysis, bound, fn
               %{target: %{fixture: :css_resource, path: path}} -> {:local, path}
               _ref -> :keep
             end)

    rendered
  end
end

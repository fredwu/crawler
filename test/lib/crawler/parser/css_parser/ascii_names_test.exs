defmodule Crawler.Parser.CssParser.AsciiNamesTest do
  use ExUnit.Case, async: true

  import Crawler.CssReferenceHelpers

  import Crawler.ParseHelpers

  alias Crawler.Analysis

  test "Unicode lookalike function names remain unknown after escape decoding" do
    for name <- ["-webKit-image-set", ~S|-web\212A it-image-set|, "image-ſet", "ＵＲＬ"] do
      unknown = ~s|#{name}("real.png" 1x)|
      source = unknown <> ";background:url(real.png)"
      assert css_values(unknown) == []
      assert [%{value: "real.png", start: start, length: length}] = css_tokens(source)
      assert start == byte_size(unknown <> ";background:url(")
      assert binary_part(source, start, length) == "real.png"

      assert render_css(source, "real.png", "saved.png") ==
               unknown <> ";background:url(saved.png)"
    end

    assert css_identifier("-webKit-image-set(tail)") == {"-webKit-image-set", "(tail)"}
    assert css_identifier(~S|-web\212A it-image-set(tail)|) == {"-webKit-image-set", "(tail)"}
  end

  test "ASCII uppercase and escaped ASCII function names retain exact source bytes" do
    for {name, descriptor} <- [
          {"URL", ""},
          {~S|\55RL|, ""},
          {"IMAGE-SET", " 1x"},
          {~S|\49 MAGE-SET|, " 1x"},
          {"-WEBKIT-IMAGE-SET", " 1x"},
          {~S|-WEB\4B IT-IMAGE-SET|, " 1x"}
        ] do
      source = ~s|#{name}("real.png"#{descriptor})|
      assert css_values(source) == ["real.png"]
      assert [%{start: start, length: length, value: "real.png"}] = css_tokens(source)
      assert binary_part(source, start, length) == ~s|"real.png"|

      assert render_css(source, "real.png", "saved.png") ==
               ~s|#{name}("saved.png"#{descriptor})|
    end
  end

  test "at-keyword matching folds ASCII letters without changing Unicode lookalikes" do
    for name <- ["IMPORT", ~S|\49 MPORT|, ~S|I\4d PORT|] do
      source = ~s|@#{name} "theme.css";|
      assert css_values(source) == ["theme.css"]

      assert render_css(source, "theme.css", "saved.css") ==
               ~s|@#{name} "saved.css";|
    end

    for name <- ["İMPORT", "ＩＭＰＯＲＴ", ~S|\130 MPORT|] do
      source = ~s|@#{name} "theme.css";|
      assert css_values(source) == []
      assert render_css(source, "theme.css", "saved.css") == source
    end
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

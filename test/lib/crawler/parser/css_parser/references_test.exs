defmodule Crawler.Parser.CssParser.ReferencesTest do
  use ExUnit.Case, async: true

  import Crawler.CssReferenceHelpers

  test "url(), @import, and @font-face sources are references" do
    assert css_values("img { background: url(http://hello.world) }") == ["http://hello.world"]
    assert css_values("@font-face { src: url('icons.ttf') format('truetype'); }") == ["icons.ttf"]
    assert css_values("@import 'other.css';") == ["other.css"]
    assert css_values(~S|@import url("nested.css");|) == ["nested.css"]
    assert css_values(~S|body { background: url( "spaced.png" ); }|) == ["spaced.png"]
    assert css_values("@font-face { src: url( 'font.woff2' ); }") == ["font.woff2"]
  end

  test "data URLs are not references" do
    assert css_values("@font-face { src: url('data:application/blah'); }") == []
  end

  test "image-set() candidates are references, without data candidates" do
    for {css, expected} <- [
          {~s|image-set("wide.png" 1x, "narrow.png" 2x)|, ["wide.png", "narrow.png"]},
          {~s|image-set("wide.png" type("image/png") 1x)|, ["wide.png"]},
          {~s|image-set(url("a.png") 1x, "b.png" 2x)|, ["a.png", "b.png"]},
          {~s|image-set(wide.png 1x, narrow.png 2x)|, ["wide.png", "narrow.png"]},
          {~s|image-set(url("data:image/png;base64,abc") 1x, "b.png" 2x)|, ["b.png"]},
          {~s|image-set("DATA:image/png,aaa" 1x, "b.png" 2x)|, ["b.png"]},
          {~s|image-set("a.png" 1x, url("data:image/gif,xx") 2x, "b.png" 3x)|,
           ["a.png", "b.png"]},
          {~s|image-set("data:text/css,body{background:url('a.png')}" 1x, "b.png" 2x)|, ["b.png"]}
        ] do
      assert css_values("div { background: #{css}; }") == expected
    end
  end

  test "image() takes a quoted file or a url()" do
    for {css, expected} <- [
          {~s|image("wide.png")|, ["wide.png"]},
          {~s|image(ltr "left.png", #ccc)|, ["left.png"]},
          {~s|image(url("already.png"))|, ["already.png"]},
          {~s|image("data:image/png,aaa")|, []},
          {~s|image(wide.png)|, []}
        ] do
      assert css_values("div { background: #{css}; }") == expected
    end
  end
end

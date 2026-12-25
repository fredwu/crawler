defmodule Crawler.Charset.HTMLIncompleteTest do
  use ExUnit.Case, async: true

  alias Crawler.Charset
  alias Crawler.Charset.HTML
  alias Crawler.Charset.HTMLScanner

  # `Crawler.HTMLTokenScopeTest` has the other places where a tag can end early.
  test "an unfinished declaration neither selects a charset nor changes its source" do
    source = ~s|café<meta charset="latin1><meta charset='latin1'>|
    assert HTML.charset(source) == nil
    assert HTMLScanner.meta_spans(source) == []
    assert Charset.decode(source, %{content_type: "text/html"}) == source
  end

  test "a preceding complete Latin-1 meta is used while a trailing incomplete meta is unchanged" do
    suffix = ~s|<meta charset="latin1"|
    source = ~s|<meta charset="latin1">caf| <> <<0xE9>> <> suffix
    expected = ~s|<meta charset="utf-8">café| <> suffix

    assert HTMLScanner.meta_spans(source) == [{0, 23}]
    assert Charset.decode(source, %{content_type: "text/html"}) == expected
  end
end

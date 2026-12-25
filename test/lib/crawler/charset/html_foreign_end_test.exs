defmodule Crawler.Charset.HTMLForeignEndTest do
  use ExUnit.Case, async: true

  alias Crawler.Charset
  alias Crawler.Charset.HTMLScanner

  # `Crawler.HTMLForeignEndTest` has the other foreign roots and end tags.
  test "a literal charset in a script after a foreign break-out does not select Latin-1" do
    source = ~s|<svg></p><script/><meta charset="latin1"><a href="next">café</a>|

    assert HTMLScanner.meta_spans(source) == []
    assert Charset.decode(source, %{content_type: "text/html"}) == source
  end

  test "the real charset after that script closes selects Latin-1" do
    prefix = ~s|<svg></p><script/><meta charset="utf-8"></script>|
    source = prefix <> ~s|<meta charset="latin1"><p>caf| <> <<0xE9>> <> "</p>"
    expected = prefix <> ~s|<meta charset="utf-8"><p>café</p>|

    assert HTMLScanner.meta_spans(source) == [{byte_size(prefix), 23}]
    assert Charset.decode(source, %{content_type: "text/html"}) == expected
  end
end

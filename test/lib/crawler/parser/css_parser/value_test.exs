defmodule Crawler.Parser.CssParser.ValueTest do
  use ExUnit.Case, async: true

  import Crawler.ParseHelpers

  test "trivia keeps source order and byte offsets across whitespace and EOF comments" do
    source = " \t/* café */\r\n/**/\f/* unfinished"
    assert {"", finish, comments} = css_trivia(source, 7)
    assert finish == 7 + byte_size(source)

    assert Enum.map(comments, fn {start, length} ->
             binary_part(source, start - 7, length)
           end) == ["/* café */", "/**/", "/* unfinished"]
  end

  test "a large consecutive comment run retains every span and the following resource" do
    count = 16_000
    comments = String.duplicate("/**/", count)
    tail = "url(real.png)"
    spans = Enum.map(0..(count - 1), &{4 * &1, 4})

    assert {^tail, finish, ^spans} = css_trivia(comments <> tail, 0)
    assert finish == 4 * count
    assert css_comment_spans(comments <> tail) == spans

    assert css_list(css_scan(comments <> tail), :resources) == [
             %{start: finish + 4, length: 8, value: "real.png", quote: "", kind: :url}
           ]
  end
end

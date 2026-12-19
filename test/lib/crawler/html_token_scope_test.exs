defmodule Crawler.HTMLTokenScopeTest do
  use ExUnit.Case, async: true

  import Crawler.ParseHelpers

  alias Crawler.HTMLSpans
  alias Crawler.HTMLSpans.Context

  for source <- [
        "<a",
        "<a href=next",
        ~s|<a href="next"|,
        ~s|<a href="next|,
        "<img src=next.png",
        ~s|<img src='next.png|,
        "<base href=/wrong/",
        ~s|<meta charset="latin1"|,
        "</template",
        ~s|<script src="app.js"|
      ] do
    test "#{source} has no complete tag token at EOF" do
      source = unquote(source)
      assert markup_next(source, 0, false) == nil
      assert HTMLSpans.tags(source) == []
      assert html_base_tags(source) == []
    end
  end

  test "a complete preceding tag retains its byte span before an unfinished token" do
    prefix = ~s|é<a href="real">go</a>|
    source = prefix <> ~s|<a href="next><img src='literal'>|
    assert [anchor, closing] = HTMLSpans.tags(source)
    assert anchor.span == {2, byte_size(~s|<a href="real">|)}
    assert html_value(anchor, "href") == "real"
    assert closing.closing?
  end

  test "an ancestor closing tag cannot remove the current template scope" do
    source =
      ~s|<div><template></div><a href="inside">In</a></template><a href="outside">Out</a>|

    assert [inside, outside] = anchors(source)
    assert inside.in_template?
    refute outside.in_template?
  end

  test "closing a nested template leaves its outer template active" do
    source =
      ~s|<div><template><section><template></div></section><a href="inner">In</a>| <>
        ~s|</template><a href="outer">Outer</a></template><a href="outside">Out</a>|

    assert [inner, outer, outside] = anchors(source)
    assert inner.in_template?
    assert outer.in_template?
    refute outside.in_template?
  end

  test "a closing template token still closes the nearest template through table descendants" do
    source =
      ~s|<template><table><tr><td><a href="inside">In</a></template><a href="outside">Out</a>|

    assert [inside, outside] = anchors(source)
    assert inside.in_template?
    refute outside.in_template?
  end

  for {opening, closing} <- [
        {"<svg><foreignObject>", "</foreignObject></svg>"},
        {~s|<math><annotation-xml encoding="text/html">|, "</annotation-xml></math>"}
      ] do
    test "an outer foreign closing tag cannot cross a template inside #{opening}" do
      opening = unquote(opening)
      closing = unquote(closing)

      source =
        opening <>
          "<template>" <>
          closing <>
          ~s|<a href="inside">In</a>| <>
          "</template>" <> closing <> ~s|<a href="outside">Out</a>|

      assert [inside, outside] = anchors(source)
      assert inside.in_template?
      assert inside.namespace == :html
      refute outside.in_template?
      assert outside.namespace == :html
    end
  end

  test "a foreign template element closes before its enclosing HTML template" do
    source =
      ~s|<template><svg><template></template></svg><a href="inside">In</a>| <>
        ~s|</template><a href="outside">Out</a>|

    assert [inside, outside] = anchors(source)
    assert inside.in_template?
    refute outside.in_template?
  end

  for {namespace, barrier} <- [
        {:html, "object"},
        {:html, "table"},
        {:html, "select"},
        {:svg, "foreignobject"},
        {:math, "mtext"},
        {:math, "annotation-xml"}
      ] do
    test "an HTML ancestor is not in scope through #{namespace} #{barrier}" do
      stack = [node(unquote(barrier), unquote(namespace)), node("div", :html)]
      assert Context.advance(%{closing?: true, name: "div"}, :html, stack) == stack
    end
  end

  test "a foreign ancestor can close through other foreign elements" do
    stack = [node("title", :svg), node("svg", :svg), node("div", :html)]
    assert Context.namespace(%{closing?: true, name: "svg"}, stack) == :svg

    assert Context.advance(%{closing?: true, name: "svg"}, :svg, stack) ==
             [node("div", :html)]
  end

  test "table scope can close a table through a cell while retaining an outer template" do
    stack = [node("td", :html), node("table", :html), node("template", :html)]

    assert Context.advance(%{closing?: true, name: "table"}, :html, stack) ==
             [node("template", :html)]
  end

  test "unmatched and foreign-unmatched closing tags scale linearly" do
    for builder <- [
          fn n -> String.duplicate("<div>", n) <> String.duplicate("</span>", n) end,
          fn n -> "<svg>" <> String.duplicate("<g>", n) <> String.duplicate("</span>", n) end
        ] do
      one = min_reductions(fn -> HTMLSpans.tags(builder.(1_000)) end)
      two = min_reductions(fn -> HTMLSpans.tags(builder.(2_000)) end)

      assert two / one <= 2.4,
             "expected linear scaling for unmatched closing tags, got " <>
               "#{Float.round(two / one, 2)}x (#{one} -> #{two})"
    end
  end

  test "scope-blocked closing tags scale linearly and preserve scope boundaries" do
    for {prefix, close} <- [
          {"<p><table>", "</p>"},
          {"<p><button>", "</p>"},
          {"<li><ul>", "</li>"}
        ] do
      build = fn n ->
        prefix <>
          String.duplicate("<div>", n) <>
          String.duplicate(close, n) <>
          ~s|<a href="after">After</a>|
      end

      tags = HTMLSpans.tags(build.(10))
      anchor = Enum.find(tags, &(&1.name == "a" and not &1.closing?))
      assert anchor.namespace == :html
      refute anchor.in_template?

      one = min_reductions(fn -> HTMLSpans.tags(build.(1_000)) end)
      two = min_reductions(fn -> HTMLSpans.tags(build.(2_000)) end)

      assert two / one <= 2.4,
             "expected linear scaling for #{prefix}...#{close}, got " <>
               "#{Float.round(two / one, 2)}x (#{one} -> #{two})"
    end
  end

  test "valid long omitted-end-tag HTML with 3,000 li or p elements parses completely" do
    for tag <- ["li", "p"] do
      source =
        "<template>" <>
          String.duplicate("<#{tag}>item", 3_000) <>
          ~s|<a href="/inside">In</a></template><a href="/outside">Out</a>|

      tags = HTMLSpans.tags(source)
      opened = Enum.filter(tags, &(&1.name == tag and not &1.closing?))
      assert length(opened) == 3_000

      assert [inside, outside] = Enum.filter(tags, &(&1.name == "a" and not &1.closing?))
      assert inside.in_template?
      refute outside.in_template?
      assert inside.namespace == :html
      assert outside.namespace == :html
    end
  end

  defp min_reductions(fun) do
    1..3
    |> Enum.map(fn _ ->
      {:reductions, start} = Process.info(self(), :reductions)
      _ = fun.()
      {:reductions, stop} = Process.info(self(), :reductions)
      stop - start
    end)
    |> Enum.min()
  end

  defp anchors(source) do
    source
    |> HTMLSpans.tags()
    |> Enum.filter(&(&1.name == "a" and not &1.closing?))
  end

  defp node(name, namespace), do: %{name: name, namespace: namespace, html_children?: false}
end

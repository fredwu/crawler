defmodule Crawler.Parser.HTMLChildAssociationTest do
  use ExUnit.Case, async: true

  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans

  test "a template predecessor cannot leak live anchor discovery" do
    source =
      ~s|<template><a href="next">In<b>Template</b></a></template>| <>
        ~s|<a href="next">Out<b>Live</b></a><a href="next">Later</a>|

    anchors = live_reference_tags(source, %{})

    assert Enum.map(anchors, &{&1.name, &1.attrs}) == [
             {"a", [{"href", "next"}]},
             {"a", [{"href", "next"}]}
           ]
  end

  test "a foreign predecessor retains its namespace separately from a live HTML anchor" do
    source =
      ~s|<math><a href="next">Math<b>Foreign</b></a></math>| <>
        ~s|<a href="next">Out<b>Live</b></a>|

    anchors = live_reference_tags(source, %{})

    assert Enum.map(anchors, &{&1.name, &1.namespace, &1.attrs}) == [
             {"a", :math, [{"href", "next"}]},
             {"a", :html, [{"href", "next"}]}
           ]
  end

  test "duplicate attributes and raw script content stay isolated from nested markup" do
    script = ~s|<!--<script></script><a href="ignored">Hidden</a>-->|

    source =
      ~s|<template><a DATA-CRAWLER-SOURCE="user" href=next/>In</a></template>| <>
        ~s|<a DATA-CRAWLER-SOURCE="user" data-crawler-source="ignored" href=next/ href="ignored">Out| <>
        ~s|<b data-crawler-source-="nested">Bold</b>| <>
        ~s|<script data-crawler-source--="script">#{script}</script></a>|

    assert [
             %{
               name: "a",
               attrs: [{"data-crawler-source", "user"}, {"href", "next/"}],
               content: ""
             },
             %{name: "script", attrs: [{"data-crawler-source--", "script"}], content: ^script}
           ] = live_reference_tags(source, %{assets: ["js"]})
  end

  test "nested eligible elements and an EOF-complete tag preserve active attributes" do
    source =
      ~s|<template><div style="background:url(asset.png)"><a href="next">In</a></div></template>| <>
        ~s|<div style="background:url(asset.png)"><a href="next">Out</a></div>| <>
        ~s|<svg><a href="next"/></svg><a href="next">EOF|

    assert Enum.map(live_reference_tags(source, %{assets: ["css"]}), &{&1.name, &1.attrs}) == [
             {"div", [{"style", "background:url(asset.png)"}]},
             {"a", [{"href", "next"}]},
             {"a", [{"href", "next"}]},
             {"a", [{"href", "next"}]}
           ]
  end

  defp live_reference_tags(body, opts) do
    body
    |> HTMLSpans.tags()
    |> Enum.reject(&(&1.closing? or &1.in_template?))
    |> Enum.map(fn tag ->
      attrs =
        tag.attributes
        |> Enum.map(&{&1.name, &1.decoded})
        |> HTMLReferences.active_attributes()

      content = if tag.content_span, do: HTMLSpans.slice(body, tag.content_span), else: ""
      %{tag: tag, name: tag.name, namespace: tag.namespace, attrs: attrs, content: content}
    end)
    |> Enum.filter(&HTMLReferences.reference_element?(&1.tag, &1.attrs, opts))
  end
end

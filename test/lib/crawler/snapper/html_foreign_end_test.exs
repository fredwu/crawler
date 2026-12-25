defmodule Crawler.Snapper.HTMLForeignEndTest do
  use Crawler.OfflineLinkCase, async: true

  import Crawler.SnapshotHelpers, only: [saved_artifact: 2]
  import Crawler.TestHelpers, only: [tmp: 1]

  alias Crawler.Parser
  alias Crawler.Snapper

  # `Crawler.HTMLForeignEndTest` has the other foreign roots and end tags.
  test "apparent links in a script after a foreign break-out stay text in the saved source" do
    root = tmp("snapshot-foreign-end")
    source = ~s|<svg></p><script/><base href="/wrong/"><a href="next">literal</a>|

    assert discovered(source) == []
    assert rewrite(source, @page) == source

    assert {:ok, artifact} =
             Snapper.snap(source, %{
               url: @page,
               save_to: root,
               public_id: "foreignend000000000000001",
               content_type: "text/html",
               html_tag: "a",
               assets: [],
               depth: 1,
               max_depths: 3
             })

    assert File.read!(saved_artifact(root, artifact)) == <<0xEF, 0xBB, 0xBF>> <> source
  end

  test "only real links after that script closes are rewritten" do
    literal =
      ~s|<svg></p><script/><base href="/wrong/"><a href="next">Literal</a></script>|

    source = literal <> ~s|<base href="/docs/"><a href="next">Out</a>|
    target = "http://example.com/docs/next"

    assert discovered(source) == [target]
    assert rewrite(source, @page) == literal <> ~s|<base><a href="#{target}">Out</a>|
  end

  test "a foreign break-out keeps template links inert" do
    inert =
      ~s|<template><svg></p><script/><a href="next">Literal</a></script>| <>
        ~s|<a href="next">In</a></template>|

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
        assets: [],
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

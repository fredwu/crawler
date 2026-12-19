defmodule Crawler.Snapper.HTMLBoundariesTest do
  use Crawler.OfflineLinkCase, async: true

  import Crawler.ParseHelpers

  import Crawler.SnapshotHelpers, only: [saved_artifact: 2]
  import Crawler.TestHelpers, only: [tmp: 1]

  alias Crawler.Charset
  alias Crawler.HTMLSpans
  alias Crawler.Parser
  alias Crawler.Snapper

  for comment <- [
        "<!-->",
        "<!--->",
        ~s|<!-- <base href="/wrong/"><a href="next">literal</a> --!>|,
        ~s|<!-- outer <!-- <a href="next">literal</a> --!>|
      ] do
    test "#{comment} preserves its source and exposes the real base and link" do
      comment = unquote(comment)
      source = comment <> ~s|<base href="/docs/"><a href="next">real</a>|
      target = "http://example.com/docs/next"
      href = target

      assert discovered(source) == [target]

      assert [%{name: "a", attributes: [%{name: "href", decoded: "next"}]}] =
               source |> HTMLSpans.tags() |> Enum.filter(&(&1.name == "a" and not &1.closing?))

      assert rewrite(source, @page) == comment <> ~s|<base><a href="#{href}">real</a>|
    end
  end

  test "double-escaped base and link literals neither affect discovery nor change their source" do
    script =
      ~s|<script><!--<script></script><base href="/wrong/"><a href="next">literal</a>--></script>|

    source = script <> ~s|<base href="/docs/"><a href="next">real</a>|
    target = "http://example.com/docs/next"
    href = target

    assert discovered(source) == [target]
    assert rewrite(source, @page) == script <> ~s|<base><a href="#{href}">real</a>|
    assert [base] = html_base_tags(source)
    assert html_value(base, "href") == "/docs/"
  end

  test "a literal base in a script without a real closing tag remains inactive" do
    source = ~s|<script><!--<script></script><base href="/wrong/"><a href="next">literal</a>|
    assert discovered(source) == []
    assert rewrite(source, @page) == source
  end

  test "a script lookalike exposes real links after the escaped closing tag" do
    script = ~s|<script><!--<script!></script>|
    source = script <> ~s|<base href="/docs/"><a href="next">real</a>|
    target = "http://example.com/docs/next"
    href = target
    assert discovered(source) == [target]
    assert rewrite(source, @page) == script <> ~s|<base><a href="#{href}">real</a>|
  end

  test "ordinary comments and literal script markup do not expose inner tags" do
    source =
      ~s|<!-- <a href="next">literal</a> -->| <>
        ~s|<script><!--<script></script><meta charset="latin1">--></script>|

    assert [%{name: "script"}] = source |> HTMLSpans.tags() |> Enum.reject(& &1.closing?)
  end

  test "the saved UTF-8 document preserves alternate comments and double-escaped script literals" do
    root = tmp("snapshot-html-boundaries")
    page = "http://example.com/index.html"
    target = "http://example.com/docs/café"
    comment = ~s|<!-- <a href="café">literal</a> --!>|

    script =
      ~s|<script><!--<script></script><meta charset="latin1"><base href="/wrong/"><a href="café">literal</a>--></script>|

    source =
      comment <> script <> ~s|<meta charset="utf-8"><base href="/docs/"><a href="café">real</a>|

    assert Charset.decode(source, %{content_type: "text/html"}) == source

    [target_artifact, page_artifact] =
      for {url, body, public_id} <- [
            {target, "TARGET", "htmlboundary0000000000001"},
            {page, source, "htmlboundary0000000000002"}
          ] do
        assert {:ok, artifact} =
                 Snapper.snap(body, %{
                   url: url,
                   save_to: root,
                   public_id: public_id,
                   content_type: "text/html",
                   html_tag: "a",
                   assets: [],
                   depth: 1,
                   max_depths: 3
                 })

        artifact
      end

    href = target

    assert File.read!(saved_artifact(root, target_artifact)) == <<0xEF, 0xBB, 0xBF>> <> "TARGET"

    assert File.read!(saved_artifact(root, page_artifact)) ==
             <<0xEF, 0xBB, 0xBF>> <>
               comment <> script <> ~s|<meta charset="utf-8"><base><a href="#{href}">real</a>|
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

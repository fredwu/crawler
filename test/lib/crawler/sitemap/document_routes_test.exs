defmodule Crawler.Sitemap.DocumentRoutesTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis
  alias Crawler.Limits
  alias Crawler.Options
  alias Crawler.Sitemap.Document

  @url "https://example.test/maps/root.xml"
  @invalid {:error, :invalid_xml}

  # `robots` is the result of a sitemap that robots.txt names, and `page` that of
  # one that a page links to.
  @documents [
    {"a valid sitemap", "<urlset><url><loc>/a</loc></url></urlset>", {:urlset, ["/a"]},
     {:urlset, ["/a"]}},
    {"a document type", "<!DOCTYPE urlset><urlset><url><loc>/a</loc></url></urlset>",
     {:urlset, ["/a"]}, {:urlset, ["/a"]}},
    {"two hyphens in a comment", "<urlset><!-- a -- b --><url><loc>/a</loc></url></urlset>",
     {:urlset, ["/a"]}, {:urlset, ["/a"]}},
    {"a late declaration", ~s( <?xml version="1.0"?><urlset><url><loc>/a</loc></url></urlset>),
     {:urlset, ["/a"]}, {:urlset, ["/a"]}},
    {"text after the root", "<urlset><url><loc>/a</loc></url></urlset>junk", {:urlset, ["/a"]},
     {:urlset, ["/a"]}},
    {"text before the root", "junk<urlset><url><loc>/a</loc></url></urlset>", {:text, []},
     {:urlset, ["/a"]}},
    {"a raw ampersand", "<urlset><url><loc>/a?x=1&y=2</loc></url></urlset>",
     {:urlset, ["/a?x=1&y=2"]}, @invalid},
    {"an unknown entity", "<urlset><url><loc>/a?x=&nbsp;</loc></url></urlset>",
     {:urlset, ["/a?x=&nbsp;"]}, @invalid},
    {"a raw less-than sign", "<urlset><url><loc>/a</loc><note>1 < 2</note></url></urlset>",
     {:urlset, ["/a"]}, @invalid},
    {"an open root", "<urlset><url><loc>/a</loc></url>", {:urlset, ["/a"]}, @invalid},
    {"an open entry", "<urlset><url><loc>/a</loc><url><loc>/b</loc></url></urlset>",
     {:urlset, ["/a", "/b"]}, @invalid},
    {"a wrong end tag", "<urlset><url><loc>/a</loc></ulr></url></urlset>", {:urlset, ["/a"]},
     @invalid},
    {"a stray end tag", "<urlset></x><url><loc>/a</loc></url></urlset>", {:urlset, ["/a"]},
     @invalid},
    {"an unquoted attribute", "<urlset version=1><url><loc>/a</loc></url></urlset>",
     {:urlset, ["/a"]}, @invalid},
    {"a repeated attribute", ~s(<urlset a="1" a="2"><url><loc>/a</loc></url></urlset>),
     {:urlset, ["/a"]}, @invalid},
    {"an undeclared prefix",
     "<urlset><url><loc>/a</loc><image:image><image:loc>/i.jpg</image:loc></image:image></url></urlset>",
     {:urlset, ["/a", "/i.jpg"]}, @invalid},
    {"a feed with a raw ampersand",
     "<rss><channel><item><title>A & B</title><link>/a</link></item></channel></rss>",
     {:rss, ["/a"]}, @invalid},
    {"an open feed", "<rss><channel><item><link>/a</link></item></channel>", {:rss, ["/a"]},
     @invalid},
    {"generic XML", "<root><url><loc>/a</loc></url></root>", {:xml, ["/a"]}, {:xml, ["/a"]}},
    {"generic XML with an open root", "<root><url><loc>/a</loc></url>", {:xml, ["/a"]}, @invalid},
    {"XHTML with an open element",
     ~s(<html xmlns="http://www.w3.org/1999/xhtml"><url><loc>/a</loc></url><p>), {:xml, ["/a"]},
     @invalid},
    {"SVG with an open element", ~s(<svg xmlns="http://www.w3.org/2000/svg"><a href="/a">),
     {:xml, []}, @invalid}
  ]

  for {name, body, robots, page} <- @documents do
    test "#{name} has a known result on both routes" do
      assert robots_route(unquote(body)) == unquote(Macro.escape(robots))
      assert page_route(unquote(body)) == unquote(Macro.escape(page))
    end
  end

  defp robots_route(body), do: body |> Document.parse(@url, options()) |> summary()

  defp page_route(body) do
    opts = options()

    with {:ok, analysis} <- Analysis.analyze(body, Map.merge(opts, Limits.analysis(opts))) do
      seed = %{source_revision: analysis.revision, budget: analysis.budget}
      analysis |> Document.from_analysis(seed, opts) |> summary()
    end
  end

  defp options do
    Options.assign_defaults(%{
      url: @url,
      referrer_url: @url,
      document_url: @url,
      content_type: "application/xml"
    })
  end

  defp summary({:ok, document}), do: {document.kind, paths(document)}
  defp summary({:ok, document, _collection}), do: {document.kind, paths(document)}
  defp summary(error), do: error

  defp paths(document) do
    Enum.map(document.entries, &String.replace_prefix(&1.url, "https://example.test", ""))
  end
end

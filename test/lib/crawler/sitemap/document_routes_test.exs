defmodule Crawler.Sitemap.DocumentRoutesTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Charset
  alias Crawler.Limits
  alias Crawler.Options
  alias Crawler.Sitemap.Document

  @url "https://example.test/maps/root.xml"

  # A document that robots.txt names and a page that a link names have the same entries.
  @documents [
    {"a valid sitemap", "<urlset><url><loc>/a</loc></url></urlset>", {:urlset, ["/a"]}},
    {"a sitemap index", ~s(<sitemapindex xml:base="/m/"><sitemap><loc>a.xml</loc></sitemap>),
     {:sitemapindex, ["/m/a.xml"]}},
    {"a document type", "<!DOCTYPE urlset><urlset><url><loc>/a</loc></url></urlset>",
     {:urlset, ["/a"]}},
    {"a byte order mark", "\uFEFF<urlset><url><loc>/a</loc></url></urlset>", {:urlset, ["/a"]}},
    {"two hyphens in a comment", "<urlset><!-- a -- b --><url><loc>/a</loc></url></urlset>",
     {:urlset, ["/a"]}},
    {"a late declaration", ~s( <?xml version="1.0"?><urlset><url><loc>/a</loc></url></urlset>),
     {:urlset, ["/a"]}},
    {"text after the root", "<urlset><url><loc>/a</loc></url></urlset>junk", {:urlset, ["/a"]}},
    {"a raw ampersand", "<urlset><url><loc>/a?x=1&y=2</loc></url></urlset>",
     {:urlset, ["/a?x=1&y=2"]}},
    {"an unknown entity", "<urlset><url><loc>/a?x=&nbsp;</loc></url></urlset>",
     {:urlset, ["/a?x=&nbsp;"]}},
    {"a raw less-than sign", "<urlset><url><loc>/a</loc><note>1 < 2</note></url></urlset>",
     {:urlset, ["/a"]}},
    {"an open root", "<urlset><url><loc>/a</loc></url>", {:urlset, ["/a"]}},
    {"an open entry", "<urlset><url><loc>/a</loc><url><loc>/b</loc></url></urlset>",
     {:urlset, ["/a", "/b"]}},
    {"a wrong end tag", "<urlset><url><loc>/a</loc></ulr></url></urlset>", {:urlset, ["/a"]}},
    {"a stray end tag", "<urlset></x><url><loc>/a</loc></url></urlset>", {:urlset, ["/a"]}},
    {"an unquoted attribute", "<urlset version=1><url><loc>/a</loc></url></urlset>",
     {:urlset, ["/a"]}},
    {"a repeated attribute", ~s(<urlset a="1" a="2"><url><loc>/a</loc></url></urlset>),
     {:urlset, ["/a"]}},
    {"an undeclared prefix",
     "<urlset><url><loc>/a</loc><image:image><image:loc>/i.jpg</image:loc></image:image></url></urlset>",
     {:urlset, ["/a", "/i.jpg"]}},
    {"an image and a language",
     ~s(<urlset xmlns:x="http://www.w3.org/1999/xhtml"><url><loc>/a?a=1&amp;b=2</loc><x:link rel="alternate" href="/de"/></url></urlset>),
     {:urlset, ["/a?a=1&b=2", "/de"]}},
    {"a mixed address",
     "<urlset><url><loc> /a<![CDATA[&amp;]]><!-- no -->b&amp;c<?note no?>d </loc></url></urlset>",
     {:urlset, ["/a&amp;b&cd"]}},
    {"a feed with a raw ampersand",
     "<rss><channel><item><title>A & B</title><link>/a</link></item></channel></rss>",
     {:rss, ["/a"]}},
    {"an open feed", "<rss><channel><item><link>/a</link></item></channel>", {:rss, ["/a"]}},
    {"a feed with media",
     ~s(<rss xmlns:m="urn:media"><channel><link>/home</link><item><link>/a</link><enclosure url="/a.mp3"/><m:content url="/a.mp4"><m:thumbnail url="/a.jpg"/></m:content></item></channel></rss>),
     {:rss, ["/a", "/a.mp3", "/a.mp4", "/a.jpg"]}},
    {"a feed with permalinks",
     ~s(<rss><channel><item><guid>https://example.test/a</guid></item><item><guid isPermaLink="false">https://example.test/b</guid></item></channel></rss>),
     {:rss, ["/a"]}},
    {"an Atom feed",
     ~s(<a:feed xmlns:a="http://www.w3.org/2005/Atom" xml:base="/blog/"><a:entry xml:base="news/"><a:link xml:base="../posts/" href="a"/><a:content src="/b"><p>A &lt; B</p><a:link href="/no"/></a:content></a:entry></a:feed>),
     {:atom, ["/blog/posts/a", "/b"]}},
    {"an RDF feed", ~s(<r:RDF xmlns:r="urn:rdf"><item><link>/a</link></item></r:RDF>),
     {:rdf, ["/a"]}}
  ]

  for {name, body, expected} <- @documents do
    test "#{name} has the same entries on both routes" do
      assert robots_route(unquote(body)) == unquote(Macro.escape(expected))
      assert page_route(unquote(body)) == unquote(Macro.escape(expected))
    end
  end

  # A page with another root is still analyzed strictly.
  @others [
    {"generic XML", "<root><url><loc>/a</loc></url></root>", nil},
    {"generic XML with an open root", "<root><url><loc>/a</loc></url>", :invalid_xml},
    {"XHTML", ~s(<html xmlns="http://www.w3.org/1999/xhtml"><url><loc>/a</loc></url></html>),
     nil},
    {"XHTML with an open element",
     ~s(<html xmlns="http://www.w3.org/1999/xhtml"><url><loc>/a</loc></url><p>), :invalid_xml},
    {"SVG", ~s(<svg xmlns="http://www.w3.org/2000/svg"><url><loc>/a</loc></url></svg>), nil},
    {"SVG with an open element", ~s(<svg xmlns="http://www.w3.org/2000/svg"><a href="/a">),
     :invalid_xml},
    {"a sitemap in another element", "<root><urlset><url><loc>/a</loc></url></urlset></root>",
     nil},
    {"text before a sitemap", "junk<urlset><url><loc>/a</loc></url></urlset>", nil},
    {"markup without an element", "<!-- none -->", nil}
  ]

  for {name, body, error} <- @others do
    test "#{name} has no entries on both routes" do
      assert {kind, []} = robots_route(unquote(body))
      assert kind in [:xml, :text]
      assert page_route(unquote(body)) == unquote(error && {:error, error})
    end
  end

  test "a direct analysis stays strict for a sitemap" do
    opts = %{content_type: "application/xml"}
    assert {:ok, analysis} = Analysis.analyze("<urlset><url/></urlset>", opts)
    assert Analysis.sitemap_document(analysis) == nil

    for body <- ["<urlset><url></urlset>", "<rss>&nbsp;</rss>"] do
      assert Analysis.analyze(body, opts) == {:error, :invalid_xml}
      seed = Budget.new(analysis.limits)
      assert Analysis.analyze(body, opts, seed) == {:error, :invalid_xml}
    end
  end

  test "only a page with an XML or feed type is read as a sitemap" do
    body = "<urlset><url></urlset>"

    for type <- ["application/xhtml+xml", "image/svg+xml"] do
      assert page_route(body, type) == {:error, :invalid_xml}
    end

    for type <- ["text/xml", "application/rss+xml", "application/atom+xml; charset=utf-8"] do
      assert page_route(body, type) == {:urlset, []}
    end
  end

  test "each reader has its own token limit" do
    sitemap = "<urlset><url><loc>/a</loc></url></urlset>"
    generic = "<root><url><loc>/a</loc></url></root>"
    type = "application/xml"

    for body <- [sitemap, generic],
        do: assert({:ok, _} = Analysis.analyze(body, %{content_type: type, max_xml_tokens: 7}))

    assert page_route(generic, type, %{max_xml_tokens: 6}) == {:error, {:limit, :xml_tokens}}
    assert page_route(sitemap, type, %{max_xml_tokens: 6}) == {:urlset, ["/a"]}
    assert robots_route(sitemap, %{max_xml_tokens: 6}) == {:urlset, ["/a"]}

    assert page_route(generic, type, %{max_control_tokens: 6}) == nil
    error = {:error, {:limit, :max_control_tokens}}
    assert page_route(sitemap, type, %{max_control_tokens: 6}) == error
    assert robots_route(sitemap, %{max_control_tokens: 6}) == error
  end

  defp robots_route(body, limits \\ %{}) do
    with {:ok, document} <- Document.parse(body, @url, options("application/xml", limits)),
         do: summary(document)
  end

  defp page_route(body, type \\ "application/xml", limits \\ %{}) do
    opts = options(type, limits)
    analysis_limits = Limits.analysis(opts)
    opts = Map.merge(opts, analysis_limits)

    with {:ok, text, budget} <- Charset.decode_result(body, opts, Budget.new(analysis_limits)),
         {:ok, analysis} <- Analysis.analyze_page(text, opts, budget) do
      document = Analysis.sitemap_document(analysis)
      document && summary(document)
    end
  end

  defp options(type, limits) do
    %{url: @url, referrer_url: @url, content_type: type}
    |> Map.merge(limits)
    |> Options.assign_defaults()
  end

  defp summary(document) do
    paths =
      for entry <- Document.entries(document),
          do: String.replace_prefix(entry.url, "https://example.test", "")

    {document.kind, paths}
  end
end

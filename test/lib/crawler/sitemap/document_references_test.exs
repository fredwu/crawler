defmodule Crawler.Sitemap.DocumentReferencesTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Limits
  alias Crawler.Options

  @url "https://example.test/feeds/root.xml"
  @names ~s|xmlns:h="http://www.w3.org/1999/xhtml" xmlns:s="http://www.w3.org/2000/svg" xmlns:q="http://www.w3.org/1999/xlink"|

  # A well-formed document has the references that strict analysis gives it.
  @valid [
    {"a stylesheet instruction",
     ~s|<?xml-stylesheet type="text/css" href="a&amp;b.css"?><?xml-stylesheet type="text/xsl" href="no.xsl"?><rss/>|,
     ["https://example.test/feeds/a&b.css"]},
    {"links and images in a feed",
     ~s|<feed #{@names} xml:base="/b/"><entry><link href="no"/><content type="xhtml"><h:div xml:base="c/"><h:a href="page?a=1&amp;b=2">x</h:a><h:img src="i.png" srcset="1.png 1x, 2.png 2x"/></h:div></content><h:a href="after"/></entry></feed>|,
     [
       "https://example.test/b/c/page?a=1&b=2",
       "https://example.test/b/c/i.png",
       "https://example.test/b/c/1.png",
       "https://example.test/b/c/2.png",
       "https://example.test/b/after"
     ]},
    {"styles and scripts",
     ~s|<rss #{@names}><h:style>a{background:url&#40;"a&amp;b.png")}<![CDATA[b{background:url(c.png)}]]></h:style><s:script type="module">import "./m.js";</s:script><h:style type="text/plain">@import "no.css";</h:style><x style="background:url('d&#46;png')"/><style>@import "no.css";</style></rss>|,
     [
       "https://example.test/feeds/a&b.png",
       "https://example.test/feeds/c.png",
       "https://example.test/feeds/m.js",
       "https://example.test/feeds/d.png"
     ]},
    {"white space in an attribute",
     "<rss #{@names}><h:a href=' a\tb\r\nc '/><h:style>\r\na{background:url(d.png)}</h:style></rss>",
     ["https://example.test/feeds/a%20b%20c", "https://example.test/feeds/d.png"]},
    {"name spaces and templates",
     ~s|<rss xmlns="http://www.w3.org/1999/xhtml" #{@names}><a href="a"/><g xmlns=""><a href="no"/></g><s:image q:href="b.png"/><template><a href="no"/></template><s:use href="c.svg#x"/></rss>|,
     [
       "https://example.test/feeds/a",
       "https://example.test/feeds/b.png",
       "https://example.test/feeds/c.svg"
     ]},
    {"language versions of a page",
     ~s|<urlset #{@names}><url><loc>/a</loc><h:link rel="alternate" hreflang="de" href="/de"/></url></urlset>|,
     []}
  ]

  for {name, body, urls} <- @valid do
    test "#{name} are references as in strict analysis" do
      {:ok, strict} = Analysis.analyze(unquote(body), options())
      {occurrences, _output} = result = archive(strict)
      assert archive(page(unquote(body))) == result
      assert Enum.map(occurrences, & &1.url) == unquote(urls)
    end
  end

  test "a malformed feed keeps its text, and its references are replaced in place" do
    body =
      ~s|<?xml-stylesheet type="text/css" href="a.css"?><feed #{@names} a=1><title>A & B</title>| <>
        ~s|<content><h:p><h:img src="i.png?a&b&nbsp;"><h:a href=c>1 < 2</h:a></content>| <>
        ~s|<h:style>a{background:url(d.png)}<!-- & --> b > c</h:style><h:a href="e"|

    assert Analysis.analyze(body, options()) == {:error, :invalid_xml}
    {occurrences, output} = archive(page(body))

    assert Enum.map(occurrences, & &1.value) == ["a.css", "i.png?a&b&nbsp;", "d.png", "e"]

    # A value without quotes stays as it is.
    assert output ==
             body
             |> String.replace(~s|"a.css"|, ~s|"/saved/0"|)
             |> String.replace(~s|"i.png?a&b&nbsp;"|, ~s|"/saved/1"|)
             |> String.replace("url(d.png)", "url(/saved/2)")
             |> String.replace(~s|"e"|, ~s|"/saved/3"|)
  end

  test "the references that a page keeps count as facts of its analysis" do
    body = "<rss #{@names}>" <> String.duplicate(~s|<h:a href="a"/>|, 20) <> "</rss>"
    assert {:ok, _analysis} = analyze_page(body, %{max_analysis_facts: 200})
    assert analyze_page(body, %{max_analysis_facts: 40}) == {:error, {:limit, :lexical_facts}}
  end

  defp page(body) do
    assert {:ok, analysis} = analyze_page(body)
    assert analysis.budget.scratch == 0
    analysis
  end

  defp analyze_page(body, limits \\ %{}) do
    opts = options(limits)
    Analysis.analyze_page(body, opts, Budget.new(Limits.analysis(opts)))
  end

  # The references of a document, and the document with each one saved under its number.
  defp archive(analysis) do
    {:ok, collection} = Analysis.occurrences_result(analysis, options())
    occurrences = collection.occurrences
    numbers = occurrences |> Enum.map(& &1.id) |> Enum.with_index() |> Map.new()

    {:ok, bound} = Analysis.bind(collection, &{:target, &1.id})
    resolver = &{:local, "/saved/#{numbers[&1.id]}"}
    {:ok, output} = Analysis.render(analysis, bound, resolver)
    {Enum.map(occurrences, &Map.take(&1, [:value, :url, :span])), output}
  end

  defp options(limits \\ %{}) do
    opts =
      %{url: @url, content_type: "application/xml", assets: ["css", "js", "images"]}
      |> Map.merge(limits)
      |> Options.assign_defaults()

    Map.merge(opts, Limits.analysis(opts))
  end
end

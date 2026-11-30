defmodule Crawler.Analysis.MemoryChargeDocumentsTest do
  # The same as `Crawler.Analysis.MemoryChargeTest`, for the other kinds of documents.
  use ExUnit.Case, async: true
  use Crawler.QuietVM

  import Crawler.MemoryChargeHelpers

  @svg %{content_type: "image/svg+xml"}
  @xhtml %{content_type: "application/xhtml+xml"}
  @xml %{content_type: "application/xml"}
  @manifest %{content_type: "application/manifest+json", fetch_kind: :manifest}
  @rules %{content_type: "application/speculationrules+json", fetch_kind: :speculation_rules}
  @source_map %{content_type: "application/json", fetch_kind: :source_map}

  @svg_root ~S|<svg xmlns:xlink="http://www.w3.org/1999/xlink">|
  # {name, {open, unit, sizes, close}}.
  @drawings [
    {"elements", {"<svg>", "<g/>", [512, 3_000], "</svg>"}},
    {"closed elements", {"<svg>", "<g></g>", [400, 3_000], "</svg>"}},
    {"texts", {"<svg>", "<g>a</g>", [400, 3_000], "</svg>"}},
    {"paths", {"<svg>", ~S|<path d="M0"/>|, [78, 3_000], "</svg>"}},
    {"shapes", {"<svg>", ~S|<rect x="1" y="2" width="3" height="4"/>|, [78, 3_000], "</svg>"}},
    {"fills", {"<svg>", ~S|<path fill="red" d="M0"/>|, [111, 512, 1_100], "</svg>"}},
    {"fill URLs", {"<svg>", ~S|<path fill="url(x~.svg#a)"/>|, [111, 340, 400], "</svg>"}},
    {"styles", {"<svg>", ~S|<p style="color:red"/>|, [340, 512, 1_100], "</svg>"}},
    {"uses", {"<svg>", ~S|<use href="a~.svg#b"/>|, [340, 760, 1_650], "</svg>"}},
    {"images", {@svg_root, ~S|<image xlink:href="a~.png"/>|, [164, 400, 1_100], "</svg>"}},
    {"script elements", {"<svg>", ~S|<script href="a~.js"/>|, [164, 700, 1_650], "</svg>"}},
    {"style elements with references",
     {"<svg>", "<style>a&gt;b</style>", [400, 3_000], "</svg>"}},
    {"character data", {"<svg>", "<style><![CDATA[a{b:c}]]></style>", [400, 1_100], "</svg>"}},
    {"references in values", {"<svg>", ~S|<a href="a&amp;b&lt;c"/>|, [78, 340, 1_100], "</svg>"}},
    {"references in text", {"<svg>", "a&amp;b", [3_000], "</svg>"}},
    {"line endings in text", {"<svg>", "a\r\nb", [3_000], "</svg>"}},
    {"stylesheets", {"", ~S|<?xml-stylesheet href="a~.css" type="text/css"?>|, [400], "<svg/>"}},
    {"bases", {"<svg>", ~S|<g xml:base="a~/"><a href="b"/></g>|, [164, 340, 1_100], "</svg>"}},
    {"bases of references", {"<svg>", ~S|<a xml:base="a~/" href="b"/>|, [340, 1_100], "</svg>"}},
    {"name spaces", {"<svg>", ~S|<g xmlns:a~="b"/>|, [400, 1_100], "</svg>"}},
    {"prefixes",
     {~S|<s:svg xmlns:s="http://www.w3.org/2000/svg">|, "<s:g/>", [3_000], "</s:svg>"}},
    {"upper case", {"<svg>", ~S|<PATH FILL="X"/>|, [400, 3_000], "</svg>"}},
    {"long names",
     {"<svg>", ~S|<abcdefghijklmnopqrstuvwxyz abcdefghijklmnopqrstuvwxyz="x"/>|, [400, 3_000],
      "</svg>"}},
    {"templates",
     {~S|<svg xmlns:h="http://www.w3.org/1999/xhtml">|,
      ~S|<h:template><a href="x"/></h:template>|, [400, 1_650], "</svg>"}},
    {"open elements", {"<svg>", "<g>", [111, 250], {"</g>", "</svg>"}}},
    {"open bases", {"<svg>", ~S|<g xml:base="a/">|, [78, 250], {"</g>", "</svg>"}}},
    {"open name spaces", {"<svg>", ~S|<g xmlns:a~="b">|, [50, 250], {"</g>", "</svg>"}}},
    {"one tag with attributes", {"<svg ", ~S|a~="" |, [400, 1_000], "/>"}},
    {"one tag with fills", {"<svg ", ~S|fill~="x" |, [400, 1_000], "/>"}},
    {"one value with references", {~S|<a href="|, "&amp;", [400, 3_000], ~S|"/>|}},
    {"one value with line endings", {~S|<a href="|, "\r\n", [400, 3_000], ~S|"/>|}},
    {"one style with references", {"<svg><style>", "&amp;", [400, 3_000], "</style></svg>"}}
  ]
  @xhtml_pages [
    {"links", {"<html><body>", ~S|<a href="x">y</a>|, [400, 760], "</body></html>"}},
    {"list links", {"<html>", ~S|<li><a href="/p~">Page ~</a></li>|, [400, 760], "</html>"}},
    {"paragraphs", {"<html>", "<p>lorem</p>", [400, 3_000], "</html>"}},
    {"images",
     {"<html>", ~S|<img src="a~.png" srcset="b~.png 1x, c~.png 2x" alt="x"/>|, [24, 400, 1_650],
      "</html>"}},
    {"relation tokens",
     {"<html>", ~S|<link href="x" rel="a b c d e f g h"/>|, [400, 1_650], "</html>"}},
    {"styles", {"<html>", ~S|<p style="color:red">x</p>|, [50, 512], "</html>"}},
    {"script elements", {"<html>", "<script>a('x')</script>", [400, 1_650], "</html>"}},
    {"documents",
     {"<html>", ~S|<iframe srcdoc="&lt;a href=x>"></iframe>|, [10, 400, 1_100], "</html>"}},
    {"attributes",
     {"<html>", ~S|<a href="x" onclick="f" class="a" id="q" title="t">y</a>|, [400, 1_100],
      "</html>"}},
    {"import maps",
     {"<html>", ~S|<script type="importmap">{"imports":{"a~":"./b~"}}</script>|, [50, 400],
      "</html>"}},
    {"refreshes",
     {"<html>", ~S|<meta http-equiv="refresh" content="0;url=x"/>|, [50, 400], "</html>"}},
    {"bases", {"<html>", ~S|<base href="x~"/>|, [400, 760], "</html>"}},
    {"URLs that need folds", {"<html>", ~S|<a href="../b%20c"/>|, [400, 760], "</html>"}},
    {"fragments",
     {"<html>", ~S|<a href="x#abcdefghijklmnopqrstuvwxyzabcdef"/>|, [164, 400], "</html>"}}
  ]
  @documents [
    {"sitemap",
     {"<urlset>", "<url><loc>https://example.test/p~</loc></url>", [164, 400, 1_100], "</urlset>"}},
    {"feed items",
     {"<rss>", "<item><title>a</title><link>/~</link><guid>b~</guid></item>", [10, 50, 400],
      "</rss>"}},
    {"feed entries",
     {"<feed>", ~S|<entry><link rel="alternate" href="/a~"/></entry>|, [50, 400, 1_100],
      "</feed>"}},
    {"empty texts", {"<a>", "<loc></loc>", [400, 1_650], "</a>"}},
    {"texts in parts", {"<a>", "<loc><![CDATA[a]]>b</loc>", [400, 1_650], "</a>"}},
    {"contents", {"<a>", ~S|<content url="  "/>|, [400, 1_650], "</a>"}},
    {"one text in parts", {"<loc>", "<b/>a", [400, 3_000], "</loc>"}},
    {"one text with references", {"<loc>", "&lt;", [400, 3_000], "</loc>"}},
    {"elements", {"<a>", "<b/>", [512, 1_650], "</a>"}},
    {"closed elements", {"<a>", "<b></b>", [400, 512], "</a>"}}
  ]
  @manifests [
    {"icons", {~S|{"icons":[|, ~S|{"src":"/i/~.png","sizes":"1x1"},|, [78, 512, 3_000], "{}]}"}},
    {"shortcuts",
     {~S|{"shortcuts":[|, ~S|{"url":"/a~","icons":[{"src":"b~"}]},|, [512, 3_000], "{}]}"}},
    {"strings", {~S|{"icons":[|, ~S|"a~",|, [164, 3_000], "0]}"}},
    {"long strings",
     {~S|{"icons":[|, ~s|"#{String.duplicate("a", 65)}",|, [500, 512, 3_000], "0]}"}},
    {"numbers", {~S|{"icons":[|, "1.5e3,", [512, 3_000], "0]}"}},
    {"long numbers", {~S|{"icons":[|, "12345678901234567890123,", [512, 3_000], "0]}"}},
    {"objects", {~S|{"icons":[|, ~S|{"src":1},|, [512, 3_000], "{}]}"}},
    {"escapes", {~S|{"icons":[|, ~S|"\n\u0061",|, [78, 512, 3_000], "0]}"}},
    {"surrogates", {~S|{"icons":[|, ~S|"\ud83d\ude00",|, [512, 3_000], "0]}"}},
    {"one escaped string", {~S|{"src":"|, "\\n", [3_000], ~S|"}|}}
  ]
  @rule_lists [
    {"URLs", {~S|{"prefetch":[{"urls":[|, ~S|"/p~",|, [340, 3_000], ~S|"/"]}]}|}},
    {"rules", {~S|{"prerender":[|, ~S|{"urls":["/p~"]},|, [340, 3_000], "{}]}"}},
    {"fragments",
     {~S|{"prefetch":[{"urls":[|, ~S|"a#abcdefghijklmnopqrstuvwxyzabcdef",|, [340, 3_000],
      ~S|"/"]}]}|}}
  ]
  @source_maps [
    {"sources", {~S|{"version":3,"sources":[|, ~S|"a~.js",|, [512, 3_000], ~S|"a"]}|}},
    {"sections",
     {~S|{"version":3,"sections":[|, ~S|{"map":{"version":3,"sources":["a~.js"]}},|, [340, 3_000],
      "{}]}"}},
    {"URLs of sections",
     {~S|{"version":3,"sections":[|, ~S|{"url":"a~.map"},|, [400, 1_650], "{}]}"}},
    {"contents",
     {~S|{"version":3,"sources":["a"],"sourcesContent":[|, ~S|"let a",|, [1_650, 3_000],
      ~S|"a"]}|}}
  ]

  for {kind, options, long} <- [
        {"drawing", @svg, @drawings},
        {"XHTML page", @xhtml, @xhtml_pages},
        {"document", @xml, @documents},
        {"manifest", @manifest, @manifests},
        {"rule list", @rules, @rule_lists},
        {"source map", @source_map, @source_maps}
      ] do
    for {name, {open, unit, sizes, close}} <- long do
      @options options
      @source {open, unit, List.wrap(sizes), close}

      quiet_test "the charge of a #{kind} covers its heap: #{name}" do
        {open, unit, sizes, close} = @source

        for size <- sizes,
            do: assert_covered(open <> repeat(unit, size) <> closing(close, size), @options)
      end
    end
  end
end

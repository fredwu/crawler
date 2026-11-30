defmodule Crawler.Analysis.MemoryChargeTest do
  # A charge must cover what the work holds: its heap and its binaries. Each text
  # below is the worst found for one part of the scanners, by construction or by a
  # search. A collection copies the live data to a second heap, which the charge
  # also covers, except that a heap can grow twice between two looks at it. So the
  # work also runs in a process that may not have more than `@copying` times its
  # charge with that heap: the VM ends a process that exceeds its limit.
  use ExUnit.Case, async: true
  use Crawler.QuietVM

  alias Crawler.Analysis
  alias Crawler.Parser.Callbacks

  # The charge is at least 2 % above the heap and the binaries. The lowest margin
  # that a sweep over 12 sizes per text found is 13 %, on x86.
  @margin 1.02
  # 99.5 % of the sweep need a factor of at most 1, and one of the texts below 1.2.
  @copying 1.25
  @module %{content_type: "text/javascript", javascript_goal: :module}
  @classic %{content_type: "text/javascript", javascript_goal: :script}
  @css %{content_type: "text/css"}
  @html %{content_type: "text/html"}
  @svg %{content_type: "image/svg+xml"}
  @xhtml %{content_type: "application/xhtml+xml"}
  @xml %{content_type: "application/xml"}
  @manifest %{content_type: "application/manifest+json", fetch_kind: :manifest}
  @rules %{content_type: "application/speculationrules+json", fetch_kind: :speculation_rules}
  @source_map %{content_type: "application/json", fetch_kind: :source_map}
  @unlimited %{
    max_bytes: 10_485_760,
    max_total_bytes: 2_000_000_000,
    max_output_bytes: 2_000_000_000,
    max_facts: 10_000_000,
    max_regions: 10_000_000,
    max_occurrences: 10_000_000,
    max_edits: 10_000_000,
    max_xml_tokens: 10_000_000
  }

  # {name, unit, repeats}. `~` in a unit becomes its number.
  @scripts [
    {"empty", "", [1]},
    {"parens", "(", [300, 5_000]},
    {"closed parens", "()", [5_000]},
    {"functions", "function(", [300, 3_000]},
    {"methods", "class A{m(a){", [300, 1_500]},
    {"class fields", "class{x=", [300, 3_000]},
    {"static blocks", "{static{class B", [1_000]},
    {"computed keys", "{async*[", [300, 2_000]},
    {"arrows", "a=>", [300, 5_000]},
    {"generators", "function ****", [2_000]},
    {"conditions", "a?", [300, 5_000]},
    {"for headers", "for(", [2_000]},
    {"templates", "`${", [200, 1_000]},
    {"templates in parameters", "function(`${()", [300]},
    {"unbalanced lists", "a=>function(]],", [300, 2_000]},
    {"unbalanced parameters", "[[[a=>function(]]]])`${[]", [200]},
    {"strings", "'';", [300, 10_000]},
    {"strings of one letter", "a('b');", [20_000]},
    {"strings in code", "foo.bar(a,b)+'x';z=x?y:1;\n", [300, 7_692, 20_000]},
    {"comments", "a/**/", [161, 2_000, 18_967]},
    {"notes", "//# sourceMappingURL=a\n", [100, 2_000]},
    {"names", "abc ", [5_000]},
    {"escaped names", "\\u0061", [20_000]},
    {"other letters", "é", [20_000]},
    {"failed expressions", "/[", [5_000]},
    {"anchors", "new import ", [5_000]},
    {"import sites", "import(", [300, 3_000]},
    {"script sites", "importScripts(", [2_000]},
    {"imports", "import \"./m~.js\";\n", [80, 857, 2_000]},
    {"import calls", "import(\"a~\")\n", [500, 2_000]},
    {"escaped imports", "import \"./\\x6d~.js\";\n", [500, 1_500]},
    {"fragments", "import \"./m~.js#ffffffffffffffffffffffffffffff\";\n", [500]},
    {"workers", "new Worker(\"./m~.js\");\n", [80, 1_088]},
    {"constructed workers", "new Worker(new URL(\"./m~.js\",import.meta.url));\n", [500]},
    {"URLs", "new URL(\"./m~.js\",import.meta.url);\n", [500, 1_500]}
  ]
  @sheets [
    {"empty", "", [1]},
    {"comments", "/**/", [300, 10_000, 100_000]},
    {"functions", "f(", [204, 5_000]},
    {"blocks", "a{", [204, 5_000]},
    {"strings", "'a' ", [5_000]},
    {"escapes", "\\61 ", [5_000]},
    {"URLs", ".c~{background:url(/i/~.png)}", [63, 1_088, 1_753]},
    {"data URLs", "a{background:url(data:image/png;base64,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAA)}",
     [300]},
    {"fonts", "@font-face{src:url(a) url('b')}", [300, 857]},
    {"imports", "@import 'a';", [50, 1_088]},
    {"image sets", "a{background:image-set(a~.b,", [300]},
    {"variables", "a{--c~:url(~.png)}", [63, 1_088]},
    {"plain variables", "a{--a:1}", [300, 2_000]},
    {"variable uses", "a{background:var(--a)}", [300, 1_739]},
    {"variables with uses", "a{--a:1;background:var(--a,url(~.png))}", [300, 1_381]},
    {"fallbacks", "a{background:var(--a,", [39, 500]},
    {"nested fallbacks", "a{background:var(--a,var(--b,var(--c~,url(~.png))))}", [300, 1_500]},
    {"aliases", "a{--c~:var(--d,url(~.png)) var(--e)}", [63, 1_088]},
    {"short URLs", ".a{b:url(c)}", [63, 800, 8_000]},
    {"short variables", "a{--b:c}", [63, 800, 10_000]},
    {"long names",
     "a{--nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn~:url(x~)}",
     [63, 800]},
    {"registrations", "@property --a{syntax:'<url>';initial-value:url(q)}", [300, 1_381]},
    {"notes", "/*# sourceMappingURL=a*/", [100, 2_000]}
  ]
  @pages [
    {"empty", "", [1]},
    {"links", "<a href=x>", [63, 1_079, 1_739]},
    {"list links", "<li><a href=\"/p~\">Page ~</a></li>", [300, 1_026, 2_000]},
    {"links in text", "<p>lorem ipsum dolor<a href=/a/b/c.html>", [1_079]},
    {"names", "<a name=x>", [300, 5_000]},
    {"fragments", "<a href='x#abcdefghijklmnopqrstuvwxyzabcdefghijklmnop'>", [15, 39, 834]},
    {"long URLs", "<a href='/abcdefgh/abcdefgh/abcdefgh/abcdefgh/abcdefgh/abcdefgh/~'>",
     [125, 1_059]},
    {"URLs that need folds", "<a href='../b%20c'>", [39, 834, 1_344]},
    {"relation tokens", "<link href=x rel='a b c d e f g h'>", [128, 675, 1_381]},
    {"integrity", "<script src=x integrity=sha256-a></script>", [10, 300, 735, 1_000]},
    {"images", "<img src=a~.png srcset='b~.png 1x, c~.png 2x' alt=x>", [78, 657]},
    {"backgrounds", "<td background=x>", [330, 1_000]},
    {"refreshes", "<meta http-equiv=refresh content='0;url=x'>", [99, 834]},
    {"character references", "<a href='a&amp;b&lt;c'>", [50, 675, 1_088]},
    {"styles", "<p style='color:red'>x</p>", [259, 1_370]},
    {"style elements", "<style>a{b:url(c)}</style>", [254, 657]},
    {"script elements", "<script>a('x')</script>", [62, 834]},
    {"documents", "<iframe srcdoc='&lt;a href=x>'></iframe>", [39, 62, 657]},
    {"drawings", "<svg><path fill=red d=M0>", [300, 1_381]},
    {"open elements", "<div class=a>", [416, 5_000]},
    {"open custom elements", "<my-elem data-x=1>", [63, 532, 4_000]},
    {"upper case", "<DIV CLASS=X>", [419, 4_000]},
    {"rows", "<tr><td class=a>1</td><td class=b>2</td></tr>", [1_079, 2_804]},
    {"templates", "<template><a href=x>", [205, 2_000]},
    {"attributes", "<a href=x onclick='f()' class='a b' id=q data-a=1 title=t>y</a>", [49, 1_059]}
  ]
  # {name, text} of one long token or list.
  @long_scripts [
    {"literal", {"import('", "x", 300_000, "')"}},
    {"escaped literal", {"import('", "\\x61", 60_000, "')"}},
    {"escaped worker", {"new Worker(new URL('", "\\x61", 20_000, "',import.meta.url))"}},
    {"name", {"", "a", 300_000, ""}},
    {"escaped name", {"", "\\u0061", 40_000, ""}},
    {"number", {"", "1", 300_000, ""}},
    {"open string", {"'", "x", 300_000, ""}},
    {"open template", {"`", "x", 300_000, ""}},
    {"open comment", {"/*", "x", 300_000, ""}},
    {"arguments", {"importScripts(", "'a',", 2_000, ")"}}
  ]
  @long_sheets [
    {"escaped string", {"'", "\\61 ", 60_000, "'"}},
    {"URL", {"a{background:url(", "x", 10_000, ")}"}},
    {"image set", {"a{background:image-set(", "a.b,", 1_088, ")}"}},
    {"URLs of one variable", {"a{--a:", "url(b~) ", 2_000, "}"}},
    {"aliases of one variable", {"a{--a:", "var(--b~) ", 2_000, "}"}},
    {"uses of one value", {"a{background:", "var(--b~) ", 2_000, "}"}},
    {"name of a variable", {"a{--", "a", 100_000, ":url(b)}"}},
    {"fallback list", {"a{background:", "var(--a,", 200, "url(x)"}},
    {"variable chain", {"a{", "--v~:var(--v~);", 1_000, "}"}}
  ]
  @long_pages [
    {"attributes of one tag", {"<p ", "b ", 4_522, ">"}},
    {"duplicate attributes", {"<a ", "href=x ", 1_000, ">"}},
    {"references of one value", {"<a href='", "&amp;", 1_088, "'>"}},
    {"candidates of one value", {"<img srcset='", "a 1x,", 2_208, "'>"}},
    {"relations of one value", {"<link href=x rel='", "a ", 5_000, "'>"}},
    {"type", {"<script src=x type='", "a", 20_000, "'></script>"}},
    {"document", {"<iframe srcdoc=\"", "&lt;a href=x&gt;", 408, "\">"}},
    {"name", {"<", "A", 300_000, ">"}},
    {"import map",
     {~S|<script type=importmap>{"imports":{|, ~S|"a~":"./b~.js",|, [340, 3_000],
      ~S|"b":""}}</script>|}},
    {"import map of prefixes",
     {~S|<script type=importmap>{"imports":{|, ~S|"./a~/":"./b~/",|, [111, 3_000],
      ~S|"b":""}}</script>|}},
    {"import map of scopes",
     {~S|<script type=importmap>{"scopes":{|, ~S|"/s~/":{"a":"./b~.js"},|, [340, 1_650],
      ~S|"b":{}}}</script>|}},
    {"import map that a script uses",
     {~S|<script type=importmap>{"imports":{|, ~S|"a~":"./b~.js",|, [405, 760, 3_000],
      ~S|"b":""}}</script><script type=module>import "a1";</script>|}},
    {"list of rules",
     {~S|<script type=speculationrules>{"prefetch":[{"urls":[|, ~S|"/p~",|, [340, 3_000],
      ~S|"/"]}]}</script>|}},
    {"run of import maps",
     {"", ~S|<script type=importmap>{"imports":{"a~":"./b~.js"}}</script>|, [400, 1_650], ""}},
    {"run of rules",
     {"", ~S|<script type=speculationrules>{"prefetch":[{"urls":["/p~"]}]}</script>|, [340, 400],
      ""}}
  ]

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

  for {kind, options, cases, long} <- [
        {"script", @module, @scripts, @long_scripts},
        {"stylesheet", @css, @sheets, @long_sheets},
        {"page", @html, @pages, @long_pages},
        {"drawing", @svg, [], @drawings},
        {"XHTML page", @xhtml, [], @xhtml_pages},
        {"document", @xml, [], @documents},
        {"manifest", @manifest, [], @manifests},
        {"rule list", @rules, [], @rule_lists},
        {"source map", @source_map, [], @source_maps}
      ] do
    for {name, unit, sizes} <- cases do
      @options options
      @unit unit
      @sizes sizes
      quiet_test "the charge of a #{kind} covers its heap: #{name}" do
        for size <- @sizes, do: assert_covered(repeat(@unit, size), @options)
      end
    end

    for {name, {open, unit, sizes, close}} <- long do
      @options options
      @source {open, unit, List.wrap(sizes), close}
      name = if cases == [], do: name, else: "one long #{name}"

      quiet_test "the charge of a #{kind} covers its heap: #{name}" do
        {open, unit, sizes, close} = @source

        for size <- sizes,
            do: assert_covered(open <> repeat(unit, size) <> closing(close, size), @options)
      end
    end
  end

  quiet_test "the charge of a classic worker script covers its heap" do
    options = Map.put(@classic, :worker_base, "https://example.test/worker.js")
    assert_covered("importScripts(" <> String.duplicate("'a',", 2_000) <> ")", options)
  end

  describe "under the default limits," do
    quiet_test "a minified script of 1 MB is analyzed" do
      unit =
        ~S|function a(e,t){var n=e.b,r={k:t?1:0};return n.map(x=>x+"str")&&r}| <> "t.q(/a/g);"

      assert {budget, _occurrences} = analyzed(fill(unit, 1_000_000), @module)
      assert budget.peak <= 20_000_000
    end

    quiet_test "a bundle of 1 MB with 200 imports is analyzed" do
      code = fill(~S|e.exports=function(t){return t.a?n(12):"b"},|, 4_950)
      source = Enum.map_join(1..200, "\n", &~s|import "./chunk-#{&1}.js";#{code}|)
      assert byte_size(source) > 990_000
      assert {_budget, 200} = analyzed(source, @module)
    end

    quiet_test "a page of 1 MB with 2,000 links is analyzed" do
      text = String.duplicate("lorem ipsum dolor sit amet ", 16)
      source = Enum.map_join(1..2_000, &~s|<p>See <a href="/wiki/Topic_#{&1}">it</a> #{text}</p>|)
      assert byte_size(source) > 950_000
      assert {_budget, 2_000} = analyzed(source, @html)
    end

    quiet_test "a stylesheet of 500 KB with 1,000 URLs is analyzed" do
      rule = ~S|.b:hover>.c[d="e"]{color:#fff;margin:0 1px 1rem;font:12px/1.5 "Arial"}|

      source =
        Enum.map_join(1..1_000, &(".u#{&1}{background:url(/i/#{&1}.png)}" <> fill(rule, 480)))

      assert byte_size(source) > 500_000
      assert {_budget, 1_000} = analyzed(source, @css)
    end

    quiet_test "a drawing of 100 KB is analyzed" do
      path = "M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm1 15h-2v-6h2v6z"

      for unit <- [
            ~s|<path d="#{path}"/>|,
            ~s|<symbol id="a" viewBox="0 0 24 24"><path fill="none" d="#{path}"/></symbol>|,
            ~s|<g><path class="st0" style="fill:#FF0000;stroke:#000" d="#{path}"/></g>|,
            ~s|<path fill="#ff0000" stroke="none" d="#{path}"/>|,
            ~s|<use href="#icon" x="10" y="20"/>|
          ] do
        assert {_budget, _count} =
                 analyzed("<svg>" <> fill(unit, 100_000) <> "</svg>", @svg)
      end
    end

    quiet_test "a feed of 100 KB is analyzed" do
      prose = String.duplicate("&lt;p&gt;lorem ipsum&lt;/p&gt;", 20)

      items =
        Enum.map_join(1..150, fn n ->
          "<item><title>Post #{n}</title><link>/posts/#{n}</link><guid>/posts/#{n}</guid>" <>
            "<description>#{prose}</description></item>"
        end)

      source = "<rss><channel>#{items}</channel></rss>"
      assert byte_size(source) > 100_000
      assert {_budget, 0} = analyzed(source, @xml)
    end

    quiet_test "a manifest of 20 KB is analyzed" do
      icons =
        Enum.map_join(1..220, ",", fn n ->
          ~s|{"src":"/icons/icon-#{n}.png","sizes":"192x192","type":"image/png","purpose":"any"}|
        end)

      source = ~s|{"name":"A","start_url":"/","icons":[#{icons}]}|
      assert byte_size(source) > 15_000
      assert {budget, 221} = analyzed(source, @manifest)
      assert budget.peak < 4_000_000
    end

    quiet_test "a source map of 1 MB is analyzed" do
      sources = Enum.map_join(1..300, ",", &~s|"../src/components/file-#{&1}.ts"|)
      names = Enum.map_join(1..20_000, ",", &~s|"name#{&1}"|)
      contents = Enum.map_join(1..300, ",", fn _n -> ~s|"#{fill("const a = b\\n", 1_500)}"| end)

      source =
        ~s|{"version":3,"sources":[#{sources}],"names":[#{names}],| <>
          ~s|"mappings":"#{fill("AAAA,SAASA;", 400_000)}","sourcesContent":[#{contents}]}|

      assert byte_size(source) > 1_000_000
      assert {budget, 0} = analyzed(source, @source_map)
      assert budget.peak < 2_000_000
    end

    quiet_test "a page with an import map of 100 entries is analyzed" do
      entries =
        Enum.map_join(
          1..100,
          ",",
          &~s|"pkg-#{&1}":"https://cdn.example.test/pkg-#{&1}@1.2/index.js"|
        )

      source =
        ~s|<script type=importmap>{"imports":{#{entries}}}</script>| <>
          fill("<p>lorem ipsum</p>", 10_000) <>
          ~s|<script type=module>import "pkg-1";import "pkg-100";</script>|

      assert {budget, 2} = analyzed(source, @html)
      assert budget.peak < 1_000_000
    end

    quiet_test "a shop page of 300 KB takes less than 2.5 MB" do
      source =
        "<link rel=stylesheet href=/a.css><script src=/a.js></script><style>" <>
          fill(".a:hover{color:#fff;margin:0 1px}", 60_000) <>
          "</style><script>" <>
          fill(~S|function a(e,t){return t.q(/a/g)};|, 155_000) <>
          "</script><ul>" <> cards(110) <> "</ul>"

      assert byte_size(source) > 300_000
      assert {budget, 552} = analyzed(source, @html)
      assert budget.peak < 2_500_000
    end

    # Each card has five references.
    quiet_test "a shop page of 1 MB that has only cards is analyzed" do
      source = cards(1_250)
      assert byte_size(source) > 1_000_000
      assert {budget, 6_250} = analyzed(source, @html)
      assert budget.peak < 19_000_000

      {{budget, held}, live, heap} = traced(fn -> measure(&prepare/2, source, options(@html)) end)
      assert heap + max(held, live - byte_size(source)) < budget.peak
    end

    quiet_test "a page of 5,000 plain links is analyzed" do
      source = repeat(~s|<p><a href="/p/~">page ~</a></p>\n|, 5_000)
      assert {budget, 5_000} = analyzed(source, @html)
      assert budget.peak < 16_000_000
    end

    quiet_test "a stylesheet of 2 MB without references is analyzed" do
      assert {_budget, 0} = analyzed(fill(".a-1{margin:1rem!important}", 2_000_000), @css)
    end
  end

  # The results of the phases before it are on the heap, and the garbage of the
  # phases is not.
  quiet_test "the charge of a rendering covers its heap" do
    for {name, source, options} <- [
          {"cards", cards(20), @html},
          {"many cards", cards(400), @html},
          {"links", repeat(~s|<li><a href="/p~">Page ~</a></li>|, 1_500), @html},
          {"one link", "<a href=x>", @html},
          {"references", repeat(~s|<a href="a&amp;b~">|, 800), @html},
          {"styles", repeat(~s|<p style="background:url(a~.png)">|, 400), @html},
          {"sheet", repeat(".c~{background:url(/i/~.png)}", 800), @css},
          {"documents", repeat("<iframe srcdoc='&lt;a href=x~>'></iframe>", 200), @html},
          {"drawing", "<svg>" <> repeat(~s|<use href="a~.svg#b"/>|, 600) <> "</svg>", @svg},
          {"bases", "<svg>" <> repeat(~s|<a xml:base="a~/" href="b"/>|, 400) <> "</svg>", @svg},
          {"imports", repeat(~s|import "./m~.js";\n|, 1_000), @module},
          {"icons", ~s|{"icons":[| <> repeat(~s|{"src":"/i/~.png"},|, 800) <> "{}]}", @manifest}
        ],
        target <- [:local, :online] do
      {peak, heap, binaries} = rendered(source, options(options), target)

      assert @margin * (heap + binaries) <= peak,
             "#{name} to #{target} hold #{heap} bytes of heap and #{binaries} of binaries, and " <>
               "are charged #{peak}"
    end
  end

  quiet_test "an analysis fits exactly in its peak, and not in one byte less" do
    for {source, options} <- [
          {~s|import "./a.js";f(function(a){return{b:[`c${a}`]}})/*d*/|, @module},
          {~s|a{--b:url(c);background:var(--b,url(d))}/*e*/@import "f";|, @css},
          {~s|<p><a href="b&amp;c" rel="d">e</a><style>f{g:url(h)}</style>|, @html},
          {~s|<svg><g xml:base="a/"><a href="b&amp;c"/></g><style>d&gt;e</style></svg>|, @svg},
          {~s|<rss><item><link>a&amp;b</link><guid>c</guid></item></rss>|, @xml},
          {~S|{"icons":[{"src":"a\\n","sizes":"b"},{"src":"c"}],"d":[1,{}]}|, @manifest},
          {~S|<script type=importmap>{"imports":{"a":"b","c/":"./d/"}}</script>|, @html}
        ] do
      {budget, _binaries} = prepared(source, options)

      assert {_budget, _binaries} =
               prepared(source, Map.put(options, :max_total_bytes, budget.peak))

      assert prepared(source, Map.put(options, :max_total_bytes, budget.peak - 1)) ==
               {:error, {:limit, :analysis_bytes}}
    end
  end

  # A heap that cannot be made smaller, because its process keeps data of its own, is
  # not collected for each step that it grows.
  quiet_test "the data of a caller does not make an analysis collect again and again" do
    options = options(@html)
    source = String.duplicate("<iframe srcdoc='&lt;a href=x>'></iframe>", 500)

    moved =
      for cells <- Enum.take_every(40_000..65_000, 2_500) do
        {{kept, 1}, words} = moved(fn -> keeping(cells, source, options) end)
        {words / kept, kept}
      end

    assert {times, _kept} = Enum.max(moved)
    assert times < 120, inspect(Enum.max(moved))
  end

  defp keeping(cells, source, options) do
    data = Enum.to_list(1..cells)
    :erlang.garbage_collect()
    {:ok, analysis} = Analysis.analyze(source, options)
    {2 * length(data), map_size(Map.take(analysis.regions, [analysis.root]))}
  end

  # The words that the collections of the work move.
  defp moved(work) do
    task = Task.async(fn -> receive(do: (:start -> work.())) end)
    :erlang.trace(task.pid, true, [:garbage_collection])
    send(task.pid, :start)
    result = Task.await(task, 60_000)
    delivered = :erlang.trace_delivered(task.pid)
    {result, moved_words(task.pid, delivered, 0)}
  end

  defp moved_words(pid, delivered, words) do
    receive do
      {:trace, ^pid, :gc_major_end, info} ->
        moved_words(pid, delivered, words + info[:heap_size])

      {:trace, ^pid, _event, _info} ->
        moved_words(pid, delivered, words)

      {:trace_delivered, ^pid, ^delivered} ->
        words
    end
  end

  # What the owner gives back must not be on its heap any more.
  quiet_test "a phase that ends leaves no garbage behind" do
    for source <- [String.duplicate("(", 5_000), String.duplicate("f('a');", 5_000)] do
      {heap, budget} =
        in_process(fn ->
          {:ok, analysis} = Analysis.analyze(source, options(@module))
          {Process.info(self(), :total_heap_size), analysis.budget}
        end)

      assert 8 * elem(heap, 1) <= budget.retained + 65_536
    end
  end

  quiet_test "a phase that fails leaves no garbage behind" do
    limited = Map.put(options(@svg), :max_total_bytes, 1_500_000)

    {:total_heap_size, words} =
      in_process(fn ->
        source = "<svg>" <> String.duplicate(~s|<a href="x"/>|, 1_000) <> "</svg>"
        assert Analysis.analyze(source, limited) == {:error, {:limit, :analysis_bytes}}
        Process.info(self(), :total_heap_size)
      end)

    assert 8 * words < 65_536
  end

  quiet_test "a phase that raises or throws leaves no garbage behind" do
    for stop <- [&throw/1, &raise(inspect(&1)), &exit/1] do
      {:total_heap_size, words} =
        in_process(fn ->
          try do
            Crawler.Analysis.Budget.sweeping(fn ->
              stop.(length(Enum.to_list(1..50_000)))
            end)
          rescue
            error in RuntimeError -> assert error.message == "50000"
          catch
            kind, value -> assert {kind, value} in [{:throw, 50_000}, {:exit, 50_000}]
          end

          Process.info(self(), :total_heap_size)
        end)

      assert 8 * words < 65_536
    end
  end

  # The heap has room for the work, so only its binaries grow.
  quiet_test "a phase leaves no dropped binary behind" do
    value = String.duplicate("a", 500_000) <> "&amp;"
    source = ~s(<svg xmlns="http://www.w3.org/2000/svg" data-x="#{value}"/>)
    parent = self()

    :erlang.spawn_opt(
      fn ->
        {:ok, analysis} = Analysis.analyze(source, options(@svg))
        {:binary, binaries} = Process.info(self(), :binary)
        sizes = for {_id, bytes, _count} <- binaries, uniq: true, do: bytes
        send(parent, {:held, Enum.sum(sizes) - byte_size(source), analysis.budget.retained})
      end,
      [:link, min_heap_size: 2_000_000]
    )

    assert_receive {:held, held, retained}, 5_000
    assert held < retained + 65_536
  end

  # Each collection reads the results that the caller keeps.
  quiet_test "a caller that keeps the results of small documents is not collected for each" do
    options = options(@html)

    collections =
      in_process(fn ->
        parent = self()

        counter =
          spawn_link(fn ->
            send(parent, {:major, count_major(0)})
          end)

        :erlang.trace(self(), true, [:garbage_collection, {:tracer, counter}])

        kept =
          for _ <- 1..500, do: elem(Analysis.analyze("<a href=x>y</a>", options), 1)

        :erlang.trace(self(), false, [:garbage_collection])
        send(counter, :stop)
        assert length(kept) == 500
        assert_receive {:major, count}
        count
      end)

    assert collections < 250
  end

  defp count_major(count) do
    receive do
      {:trace, _pid, :gc_major_end, _info} -> count_major(count + 1)
      {:trace, _pid, _event, _info} -> count_major(count)
      :stop -> count
    end
  end

  quiet_test "the functions of the caller run with its own garbage collection" do
    options = options(@html)

    swept = fn ->
      {:garbage_collection, info} = Process.info(self(), :garbage_collection)
      info[:fullsweep_after]
    end

    in_process(fn ->
      Process.flag(:fullsweep_after, 7)
      {:ok, analysis} = Analysis.analyze("<a href=x>y</a>", options)
      {:ok, collection} = Analysis.occurrences_result(analysis, options)
      {:ok, collection} = Analysis.bind(collection, fn _occurrence -> swept.() end)
      assert [%{target: 7}] = collection.occurrences

      assert {:ok, "<a href=7>y</a>", _stats} =
               Analysis.render_with_stats(analysis, collection, fn _occurrence ->
                 {:local, Integer.to_string(swept.())}
               end)

      assert_raise RuntimeError, fn ->
        Analysis.bind(collection, fn _ref -> raise "failed" end)
      end

      assert swept.() == 7
    end)
  end

  # A document reserves the policy of its largest tag before its walk. The script
  # reads that policy again, beside the references that were found until then.
  quiet_test "the policy of an inline script is reserved when it is read" do
    page = fn type ->
      String.duplicate("<a href=x>", 300) <> "<script type='#{type}'>a</script>"
    end

    [short, long] =
      for type <- ["module", "module" <> String.duplicate(" ", 4_000)] do
        in_process(fn ->
          {:ok, analysis} = Analysis.analyze(page.(type), options(@html))
          {:ok, collection} = Analysis.occurrences_result(analysis, options(@html))
          collection.budget.peak
        end)
      end

    assert long - short > 900_000

    attribute = %{name: "language", decoded: String.duplicate("a", 10_000)}
    assert Analysis.policy_scratch(%{attributes: [attribute]}) > 100_000
  end

  # A script that nothing reads has no policy to read again.
  quiet_test "the policy of a disabled inline script is not reserved" do
    spaces = String.duplicate(" ", 4_000)
    source = String.duplicate("<a href=x>", 300) <> "<script type='module#{spaces}'>a</script>"
    options = Map.merge(options(@html), %{assets: [], max_total_bytes: 3_200_000})

    in_process(fn ->
      assert {:ok, analysis} = Analysis.analyze(source, options)
      assert {:ok, collection} = Analysis.occurrences_result(analysis, options)
      assert length(collection.occurrences) == 300
    end)
  end

  quiet_test "the measure of live binaries sees one that the work drops" do
    {:done, live, _heap} =
      traced(fn ->
        binary = :crypto.strong_rand_bytes(200_000)
        :erlang.garbage_collect()
        assert byte_size(binary) == 200_000
        :done
      end)

    assert live in 200_000..400_000
  end

  # The policy reads each robots tag of a page again, one at a time.
  quiet_test "the robots policy of a page takes the memory of one tag" do
    options = options(@html)

    [{few, _heap}, {many, heap}] =
      for count <- [100, 10_000] do
        {:ok, analysis} = Analysis.analyze(String.duplicate("<meta name=x>", count), options)
        analysis = %{analysis | budget: %{analysis.budget | peak: analysis.budget.retained}}

        work = fn ->
          {:ok, collection} = Analysis.occurrences_result(analysis, options)
          {:ok, _groups, _members, collection} = Callbacks.prepare(analysis, options, collection)
          collection.budget.peak - analysis.budget.retained
        end

        {charge, _live, heap} = traced(work)
        {charge, heap}
      end

    assert many == few
    assert heap < many
  end

  # The reservation of a tag fails before the tag is read.
  quiet_test "a tag of a page is read only when its memory is reserved" do
    value = String.duplicate("&amp;", 2_000)
    policy = {Crawler.HTMLSpans, :reference_tag_at, 3}

    for source <- ["<base href='#{value}'>", "<meta name=robots content='#{value}'>"] do
      {:ok, analysis} = Analysis.analyze(source, options(@html))
      budget = analysis.budget
      limit = budget.retained + 300_000
      analysis = %{analysis | budget: %{budget | limit: limit, peak: budget.retained}}
      :erlang.trace_pattern(policy, true, [:local, :call_count])

      assert Analysis.occurrences_result(analysis, options(@html)) ==
               {:error, {:limit, :analysis_bytes}}

      assert :erlang.trace_info(policy, :call_count) == {:call_count, 0}
      :erlang.trace_pattern(policy, false, [:local, :call_count])
    end
  end

  # A deep nest is refused where its levels exceed the limit, so the text behind
  # that place costs nothing.
  quiet_test "the levels of a script are paid before they are built" do
    limited = Map.put(options(@module), :max_total_bytes, 2_000_000)
    deep = String.duplicate("(", 1_000)

    reductions =
      for tail <- [1_000, 1_000_000] do
        source = deep <> String.duplicate(" a", tail)

        in_process(fn ->
          {:reductions, start} = Process.info(self(), :reductions)
          assert Analysis.analyze(source, limited) == {:error, {:limit, :analysis_bytes}}
          {:reductions, stop} = Process.info(self(), :reductions)
          stop - start
        end)
      end

    # Only the check that the text is UTF-8 reads it all.
    assert [short, long] = reductions
    assert long < short + 2_000_000
  end

  defp assert_covered(source, options) do
    options = options(options)

    for {phase, work} <- phases(options) do
      {{budget, held}, live, heap} =
        traced(fn -> measure(work, source, options) end)

      binaries = max(held, live - byte_size(source))

      assert @margin * (heap + binaries) <= budget.peak,
             "#{phase} of #{byte_size(source)} bytes holds #{heap} bytes of heap and #{binaries} " <>
               "of binaries, and is charged #{budget.peak}"

      words = trunc(@copying * (budget.peak - binaries) / 8)

      assert survives?(fn -> work.(source, options) end, words),
             "#{phase} of #{byte_size(source)} bytes is charged #{budget.peak} bytes, and needs " <>
               "#{@copying} times that to be collected"
    end
  end

  defp prepared(source, options) do
    in_process(fn -> measure(&prepare/2, source, options(options)) end)
  end

  # The charge of a rendering, with the heap and the binaries that it holds.
  defp rendered(source, options, target) do
    test = self()

    task =
      Task.async(fn ->
        {:ok, {analysis, _groups, _members, collection}, _budget} = prepare(source, options)
        {:ok, bound} = Analysis.bind(collection, & &1.region)
        # The phases before it were charged more at a time.
        analysis = %{analysis | budget: %{analysis.budget | peak: analysis.budget.retained}}
        bound = %{bound | budget: %{bound.budget | peak: bound.budget.retained}}
        before = binaries()
        {:garbage_collection_info, start} = Process.info(self(), :garbage_collection_info)
        :erlang.trace(self(), true, [:garbage_collection, {:tracer, test}])
        resolver = &resolve(&1, target)
        {:ok, body, stats} = Analysis.render_with_stats(analysis, bound, resolver)
        {:garbage_collection_info, stop} = Process.info(self(), :garbage_collection_info)
        :erlang.trace(self(), false, [:garbage_collection])
        held = Map.drop(binaries(), Map.keys(before))
        assert is_binary(body) and bound.budget.limit > stats.budget.peak
        heap = max(heap_bytes(start), heap_bytes(stop))
        {stats.budget.peak, heap, Enum.sum(Map.values(held))}
      end)

    {peak, heap, binaries} = Task.await(task, 60_000)
    delivered = :erlang.trace_delivered(task.pid)
    {_live, heap} = collected(task.pid, delivered, {0, heap})
    {peak, heap, binaries}
  end

  defp resolve(occurrence, :online), do: {:online, occurrence.url}
  defp resolve(occurrence, :local), do: {:local, "files/#{occurrence.region}/a&b.html"}

  defp binaries do
    {:binary, binaries} = Process.info(self(), :binary)
    for {id, bytes, _count} <- binaries, into: %{}, do: {id, bytes}
  end

  defp cards(count) do
    card =
      ~s|<li class="card" data-id="~"><a href="/products/~"><img src="/i/~.jpg" | <>
        ~s|srcset="/i/~-1.jpg 1x, /i/~-2.jpg 2x" alt="Item"></a><h3><a href="/products/~">| <>
        ~s|Item ~</a></h3><p class="price">$12.00</p>#{fill("lorem ipsum ", 600)}</li>|

    repeat(card, count)
  end

  # Runs the work, and returns with its result the most bytes of binaries that were
  # alive after one of its collections, and the most bytes of its heap. The size of
  # the binaries before a collection counts one once for each reference, so it says
  # nothing. A binary that the work drops before it returns counts. The process that
  # first uses a module also loads it, and holds its code, so another process does
  # the work before.
  defp traced(work) do
    in_process(work)

    task =
      Task.async(fn ->
        receive do: (:start -> :ok)
        result = work.()
        {:garbage_collection_info, info} = Process.info(self(), :garbage_collection_info)
        {result, info}
      end)

    :erlang.trace(task.pid, true, [:garbage_collection])
    send(task.pid, :start)
    {result, last} = Task.await(task, 60_000)
    delivered = :erlang.trace_delivered(task.pid)
    {live, heap} = collected(task.pid, delivered, {0, heap_bytes(last)})
    {result, live, heap}
  end

  defp collected(pid, delivered, {live, heap}) do
    receive do
      {:trace, ^pid, event, info} ->
        heap = max(heap, heap_bytes(info))

        live =
          if event in [:gc_minor_end, :gc_major_end],
            do: max(live, 8 * (info[:bin_vheap_size] + info[:bin_old_vheap_size])),
            else: live

        collected(pid, delivered, {live, heap})

      {:trace_delivered, ^pid, ^delivered} ->
        {live, heap}
    end
  end

  defp heap_bytes(info),
    do: 8 * (info[:heap_block_size] + info[:old_heap_block_size] + info[:mbuf_size])

  # The binaries that the process refers to, without the source.
  defp measure(work, source, options) do
    case work.(source, options) do
      {:ok, _result, budget} ->
        {:binary, binaries} = Process.info(self(), :binary)
        bytes = for {id, bytes, _count} <- binaries, uniq: true, do: {id, bytes}
        sum = bytes |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        {budget, max(sum - byte_size(source), 0)}

      error ->
        error
    end
  end

  defp analyze(source, options) do
    with {:ok, analysis} <- Analysis.analyze(source, options),
         do: {:ok, analysis, analysis.budget}
  end

  # What follows needs more than the terms of a stylesheet, which the groups read.
  defp phases(%{content_type: "text/css"}),
    do: [analysis: &analyze/2, groups: &group/2, all: &prepare/2]

  defp phases(_options), do: [analysis: &analyze/2, all: &prepare/2]

  defp group(source, options) do
    with {:ok, analysis} <- Analysis.analyze(source, options),
         {:ok, groups} <- Analysis.css_groups_result(analysis, options),
         do: {:ok, {analysis, groups}, groups.budget}
  end

  defp prepare(source, options) do
    with {:ok, analysis} <- Analysis.analyze(source, options),
         {:ok, groups} <- Analysis.css_groups_result(analysis, options),
         {:ok, collection} <- Analysis.occurrences_result(analysis, options, groups),
         {:ok, groups, members, collection} <- Callbacks.prepare(analysis, options, collection),
         do: {:ok, {analysis, groups, members, collection}, collection.budget}
  end

  defp analyzed(source, options) do
    defaults = Crawler.Limits.validate!(%{})
    limits = Map.merge(defaults, Map.new(Crawler.Limits.analysis(defaults)))

    in_process(fn ->
      case prepare(source, Map.merge(options(options), limits)) do
        {:ok, {_analysis, _groups, _members, collection}, budget} ->
          {budget, length(collection.occurrences)}

        error ->
          error
      end
    end)
  end

  defp options(options) do
    @unlimited
    |> Map.merge(%{
      url: "https://example.test/dir/page",
      referrer_url: "https://example.test/dir/page",
      assets: ["js", "css", "images"]
    })
    |> Map.merge(options)
  end

  defp repeat(unit, size) do
    if String.contains?(unit, "~"),
      do: Enum.map_join(1..size, &String.replace(unit, "~", Integer.to_string(&1))),
      else: String.duplicate(unit, size)
  end

  defp closing({unit, close}, size), do: String.duplicate(unit, size) <> close
  defp closing(close, _size), do: close

  defp fill(unit, bytes), do: String.duplicate(unit, div(bytes, byte_size(unit)) + 1)

  defp in_process(work), do: work |> Task.async() |> Task.await(60_000)

  defp survives?(work, words) do
    limit = %{size: words, kill: true, error_logger: false}

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          {:ok, _result, _budget} = work.()
          exit(:survived)
        end,
        [:monitor, max_heap_size: limit]
      )

    receive do
      {:DOWN, ^monitor, :process, ^pid, :survived} -> true
      {:DOWN, ^monitor, :process, ^pid, :killed} -> false
      {:DOWN, ^monitor, :process, ^pid, reason} -> flunk("the work failed: #{inspect(reason)}")
    end
  end
end

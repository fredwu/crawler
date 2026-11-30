defmodule Crawler.Analysis.MemoryChargePagesTest do
  # The same as `Crawler.Analysis.MemoryChargeTest`, for pages.
  use ExUnit.Case, async: true
  use Crawler.QuietVM

  import Crawler.MemoryChargeHelpers

  @html %{content_type: "text/html"}

  # {name, unit, repeats}. `~` in a unit becomes its number.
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

  for {name, unit, sizes} <- @pages do
    @unit unit
    @sizes sizes
    quiet_test "the charge of a page covers its heap: #{name}" do
      for size <- @sizes, do: assert_covered(repeat(@unit, size), @html)
    end
  end

  for {name, {open, unit, sizes, close}} <- @long_pages do
    @source {open, unit, List.wrap(sizes), close}

    quiet_test "the charge of a page covers its heap: one long #{name}" do
      {open, unit, sizes, close} = @source

      for size <- sizes,
          do: assert_covered(open <> repeat(unit, size) <> closing(close, size), @html)
    end
  end
end

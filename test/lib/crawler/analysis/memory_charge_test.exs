defmodule Crawler.Analysis.MemoryChargeTest do
  # A charge must cover what the work holds: its heap and its binaries. Each text
  # below is the worst found for one part of the scanners, by construction or by a
  # search. A collection copies the live data to a second heap, which the charge
  # also covers, except that a heap can grow twice between two looks at it. So the
  # work also runs in a process that may not have more than `@copying` times its
  # charge with that heap: the VM ends a process that exceeds its limit.
  use ExUnit.Case, async: true
  use Crawler.QuietVM

  import Crawler.MemoryChargeHelpers

  @module %{content_type: "text/javascript", javascript_goal: :module}
  @css %{content_type: "text/css"}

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
  for {kind, options, cases, long} <- [
        {"script", @module, @scripts, @long_scripts},
        {"stylesheet", @css, @sheets, @long_sheets}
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

      quiet_test "the charge of a #{kind} covers its heap: one long #{name}" do
        {open, unit, sizes, close} = @source

        for size <- sizes,
            do: assert_covered(open <> repeat(unit, size) <> closing(close, size), @options)
      end
    end
  end
end

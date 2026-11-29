defmodule Crawler.Analysis.MemoryChargeTest do
  # A charge must cover what the work holds. Each text below is the worst found
  # for one part of the scanners, by construction or by a search. The work runs
  # in a process that may not have a larger heap than its charge: the VM counts
  # the live data, the garbage, and the room of a collection, and ends a process
  # that exceeds its limit. The heap of a process does not depend on the load of
  # the machine or on its cores, so these tests give one result per VM version.
  use ExUnit.Case, async: true

  alias Crawler.Analysis
  alias Crawler.Parser.Callbacks

  # The charge is at least 2 % above the heap and the binaries. The lowest
  # margin that a sweep over 40 sizes per text found is 5 %.
  @margin 1.02
  @module %{content_type: "text/javascript", javascript_goal: :module}
  @classic %{content_type: "text/javascript", javascript_goal: :script}
  @css %{content_type: "text/css"}
  @html %{content_type: "text/html"}
  @unlimited %{
    max_bytes: 10_485_760,
    max_total_bytes: 2_000_000_000,
    max_output_bytes: 2_000_000_000,
    max_facts: 10_000_000,
    max_regions: 10_000_000,
    max_occurrences: 10_000_000,
    max_edits: 10_000_000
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
    {"comments", "/**/", [300, 10_000]},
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
    {"registrations", "@property --a{syntax:'<url>';initial-value:url(q)}", [300, 1_381]},
    {"notes", "/*# sourceMappingURL=a*/", [100, 2_000]}
  ]
  @pages [
    {"empty", "", [1]},
    {"links", "<a href=x>", [63, 1_079, 1_739]},
    {"list links", "<li><a href=\"/p~\">Page ~</a></li>", [300, 1_026, 2_000]},
    {"links in text", "<p>lorem ipsum dolor<a href=/a/b/c.html>", [1_079]},
    {"names", "<a name=x>", [300, 5_000]},
    {"fragments", "<a href='x#abcdefghijklmnopqrstuvwxyzabcdefghijklmnop'>", [39, 834]},
    {"long URLs", "<a href='/abcdefgh/abcdefgh/abcdefgh/abcdefgh/abcdefgh/abcdefgh/~'>",
     [125, 1_059]},
    {"URLs that need folds", "<a href='../b%20c'>", [39, 834, 1_344]},
    {"relation tokens", "<link href=x rel='a b c d e f g h'>", [128, 675, 1_381]},
    {"integrity", "<script src=x integrity=sha256-a></script>", [300, 1_000]},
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
    {"name", {"<", "A", 300_000, ">"}}
  ]

  for {kind, options, cases, long} <- [
        {"script", @module, @scripts, @long_scripts},
        {"stylesheet", @css, @sheets, @long_sheets},
        {"page", @html, @pages, @long_pages}
      ] do
    for {name, unit, sizes} <- cases do
      @options options
      @unit unit
      @sizes sizes
      test "the charge of a #{kind} covers its heap: #{name}" do
        for size <- @sizes, do: assert_covered(repeat(@unit, size), @options)
      end
    end

    for {name, {open, unit, size, close}} <- long do
      @options options
      @source {open, unit, size, close}
      test "the charge of a #{kind} covers its heap: one long #{name}" do
        {open, unit, size, close} = @source
        assert_covered(open <> repeat(unit, size) <> close, @options)
      end
    end
  end

  test "the charge of a classic worker script covers its heap" do
    options = Map.put(@classic, :worker_base, "https://example.test/worker.js")
    assert_covered("importScripts(" <> String.duplicate("'a',", 2_000) <> ")", options)
  end

  describe "under the default limits," do
    test "a minified script of 1 MB is analyzed" do
      unit =
        ~S|function a(e,t){var n=e.b,r={k:t?1:0};return n.map(x=>x+"str")&&r}| <> "t.q(/a/g);"

      assert {budget, _occurrences} = analyzed(fill(unit, 1_000_000), @module)
      assert budget.peak <= 20_000_000
    end

    test "a bundle of 1 MB with 200 imports is analyzed" do
      code = fill(~S|e.exports=function(t){return t.a?n(12):"b"},|, 4_950)
      source = Enum.map_join(1..200, "\n", &~s|import "./chunk-#{&1}.js";#{code}|)
      assert byte_size(source) > 990_000
      assert {_budget, 200} = analyzed(source, @module)
    end

    test "a page of 1 MB with 2,000 links is analyzed" do
      text = String.duplicate("lorem ipsum dolor sit amet ", 16)
      source = Enum.map_join(1..2_000, &~s|<p>See <a href="/wiki/Topic_#{&1}">it</a> #{text}</p>|)
      assert byte_size(source) > 950_000
      assert {_budget, 2_000} = analyzed(source, @html)
    end

    test "a stylesheet of 500 KB with 1,000 URLs is analyzed" do
      rule = ~S|.b:hover>.c[d="e"]{color:#fff;margin:0 1px 1rem;font:12px/1.5 "Arial"}|

      source =
        Enum.map_join(1..1_000, &(".u#{&1}{background:url(/i/#{&1}.png)}" <> fill(rule, 480)))

      assert byte_size(source) > 500_000
      assert {_budget, 1_000} = analyzed(source, @css)
    end

    test "a stylesheet of 2 MB without references is analyzed" do
      assert {_budget, 0} = analyzed(fill(".a-1{margin:1rem!important}", 2_000_000), @css)
    end
  end

  test "an analysis fits exactly in its peak, and not in one byte less" do
    for {source, options} <- [
          {~s|import "./a.js";f(function(a){return{b:[`c${a}`]}})/*d*/|, @module},
          {~s|a{--b:url(c);background:var(--b,url(d))}/*e*/@import "f";|, @css},
          {~s|<p><a href="b&amp;c" rel="d">e</a><style>f{g:url(h)}</style>|, @html}
        ] do
      {budget, _binaries} = prepared(source, options)

      assert {_budget, _binaries} =
               prepared(source, Map.put(options, :max_total_bytes, budget.peak))

      assert prepared(source, Map.put(options, :max_total_bytes, budget.peak - 1)) ==
               {:error, {:limit, :analysis_bytes}}
    end
  end

  # A deep nest is refused where its levels exceed the limit, so the text behind
  # that place costs nothing.
  test "the levels of a script are paid before they are built" do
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

    for {phase, work} <- [analysis: &analyze/2, all: &prepare/2] do
      {budget, binaries} = in_process(fn -> measure(work, source, options) end)
      words = trunc((budget.peak - binaries) / @margin / 8)

      assert survives?(fn -> work.(source, options) end, words),
             "#{phase} of #{byte_size(source)} bytes exceeds its charge of #{budget.peak} bytes"
    end
  end

  defp prepared(source, options) do
    in_process(fn -> measure(&prepare/2, source, options(options)) end)
  end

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

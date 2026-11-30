defmodule Crawler.Analysis.JavascriptScalingTest do
  use ExUnit.Case, async: true

  import Crawler.ParseHelpers, only: [js_specifier_spans: 1]

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans
  alias Crawler.Parser.JsParser.Calls
  alias Crawler.Parser.JsParser.Scanner

  @url "https://example.test/app.js"
  @opts %{
    url: @url,
    referrer_url: @url,
    content_type: "text/javascript",
    javascript_goal: :module,
    assets: ["js"],
    max_total_bytes: 2_000_000_000
  }
  @forms [
    ~s|import("@");|,
    ~s|import(new URL("@", import.meta.url));|,
    ~s|new Worker("@");|,
    ~s|new Worker("@", {type: "module"});|,
    ~s|new Worker(new URL("@", import.meta.url));|,
    ~s|new URL("@", import.meta.url);|,
    ~s|navigator.serviceWorker.register("@");|,
    ~s|CSS.paintWorklet.addModule("@");|,
    ~s|import "@";|,
    ~s|export * from "@";|
  ]

  # Reductions of the calling process measure the work deterministically, so the
  # bounds do not depend on machine load. A linear scan gives a ratio below 4,
  # and an n log n scan stays below 5; the quadratic scan gives about 14.
  test "JavaScript URL extraction work grows about linearly with the call count" do
    for form <- @forms do
      {_lexical, small} = reductions(form, 2_000)
      {_lexical, large} = reductions(form, 8_000)

      assert large < 6 * small,
             "8k of #{form} used #{large} reductions, #{Float.round(large / small, 1)}x the 2k calls"
    end
  end

  test "JavaScript URL extraction costs at most twice the lexical scan" do
    for form <- @forms do
      {lexical, extraction} = reductions(form, 2_000)

      assert extraction <= 2 * lexical,
             "#{form} used #{extraction} reductions, #{Float.round(extraction / lexical, 1)}x the scan"
    end
  end

  # A list that closes out of order is copied, but not counted for each token.
  test "the work of a token does not depend on the depth of unbalanced text" do
    [shallow, deep] =
      for depth <- [100, 1_600] do
        source =
          String.duplicate("(", depth) <> "(a=>function(]])" <> String.duplicate("a ", 5_000)

        budget = %{Budget.unlimited() | limit: 2_000_000_000}
        work(fn -> {:ok, _scan, _budget} = Scanner.scan_result(source, :module, budget) end)
      end

    assert 2 * deep < 3 * shallow
  end

  # Each unit opens levels that no text closes, or that text closes in another
  # order. Linear work doubles with the text, and quadratic work grows 4 times.
  test "the work of nested and unbalanced text grows linearly" do
    for {open, close} <- [
          {"{a:b,c:{", "}}"},
          {"class A{m(a){", "a;"},
          {"class{x=", "?b:c"},
          {"{async*[", "a;"},
          {"function(", ")"},
          {"a?{b:", "a;"},
          {"function(){]", "a;"},
          {"[[[a=>function(]]]])", ""},
          {"`${(a=>{", "})}`"},
          {"new Worker('a',{type:'module',x:", "})"},
          {"new Worker(new URL('a',import.meta.url),{", ")"},
          {"importScripts('a',", ")"}
        ] do
      [one, two, four] = for count <- [400, 800, 1_600], do: nested_work(open, close, count)
      assert two < 3 * one, "#{open} takes #{Float.round(two / one, 1)}x the work for 2x the text"

      assert four < 6 * one,
             "#{open} takes #{Float.round(four / one, 1)}x the work for 4x the text"
    end
  end

  # A state that closes levels comes back at the end of each template, and loses
  # the same levels again.
  test "levels that a template restores are not closed one by one again" do
    for {deep, unit} <- [
          {"[a=>", "`${]}`"},
          {"(a?", "`${]}`"},
          {"(a=>", "function(]);"},
          {"{class ", "`${]}`"}
        ] do
      [shallow, nested] =
        for depth <- [50, 1_600] do
          source = String.duplicate(deep, depth)
          whole = scan_work(source <> String.duplicate(unit, 2_000))
          whole - scan_work(source)
        end

      assert nested < 2 * shallow
    end
  end

  test "a paren that unbalanced text closes early ends an argument list" do
    for {source, specs} <- [
          {"importScripts('a',{)})", ["a"]},
          {"importScripts('a',(})) ;importScripts('b')", ["a", "b"]},
          {"importScripts('a' [})])", []}
        ] do
      options = %{@opts | max_total_bytes: 2_000_000}
      options = Map.merge(options, %{javascript_goal: :script, worker_base: @url})
      assert {:ok, analysis} = Analysis.analyze(source, options)
      assert {:ok, refs} = Analysis.occurrences(analysis, options)
      assert Enum.map(refs, & &1.value) == specs, source
    end
  end

  test "a script without calls needs almost no extraction work" do
    {lexical, extraction} = reductions(~s|callee("@");|, 2_000, 0)
    assert 20 * extraction < lexical
  end

  test "the fact limit ends the search for calls at the first site that exceeds it" do
    source = String.duplicate("new Worker(", 2_000)
    limits = %{max_total_bytes: 100_000_000, max_facts: 1, max_regions: 10}
    budget = Budget.new(Map.merge(limits, %{max_occurrences: 10, max_edits: 10}))
    scan = {mask(source), [], []}
    spans = &Calls.spans_result(source, :module, scan, &1)
    limited = work(fn -> {:error, {:limit, :lexical_facts}} = spans.(budget) end)
    whole = work(fn -> {:ok, _calls, _budget} = spans.(Budget.unlimited()) end)
    assert 20 * limited < whole
  end

  # The fixture has no string spans, so this is about pairing the parens only.
  test "the parens of unclosed and nested calls are paired without rescanning the source" do
    for {open, close} <- [
          {~s|importScripts(|, ""},
          {~s|new Worker("a",|, ""},
          {~s|new Worker("a", f(|, "))"}
        ] do
      small = call_reductions(open, close, 1_000)
      large = call_reductions(open, close, 4_000)
      assert large < 6 * small, "#{open} grew #{Float.round(large / small, 1)}x for 4x the calls"
    end
  end

  test "failed regular expressions do not rescan the rest of their line" do
    for text <- ["/[", "/[a]/[", "=/[/a/", "/\\/[\\]"] do
      small = scan_reductions(text, 1_000)
      large = scan_reductions(text, 4_000)

      assert large < 6 * small,
             "#{inspect(text)} grew #{Float.round(large / small, 1)}x for 4x the text"
    end
  end

  test "a regular expression after a failed one on the same line still hides its text" do
    for {line, specs} <- [
          {~S|a=/[; b=/import("x")/;|, []},
          {~S|a=/[]; b=/[/]import("x")/;|, []},
          {~S|a=/[/]; b=/\/import("x")/;|, ["x"]},
          {~S|a=/[; import("x"); b=/y|, ["x"]},
          {~S|a=/[]; import("x"); b=[/y|, ["x"]}
        ] do
      assert specs(line) == specs, line
      assert specs(line <> "\nimport('z')") == specs ++ ["z"], line
    end
  end

  test "HTML tag scanning grows about linearly with the open element count" do
    for tag <- ["<div>", "<p style=color:red>", "<svg>", "<template>"] do
      small = tag_reductions(tag, 1_000)
      large = tag_reductions(tag, 4_000)

      assert large < 6 * small,
             "#{tag} grew #{Float.round(large / small, 1)}x for 4x the elements"
    end
  end

  defp specs(source), do: source |> js_specifier_spans() |> Enum.map(&elem(&1, 3))

  defp scan_reductions(text, count) do
    text |> String.duplicate(count) |> scan_work()
  end

  defp nested_work(open, close, count) do
    source = String.duplicate(open, count) <> String.duplicate(close, count)

    work(fn ->
      {:ok, scan, budget} = Scanner.scan_result(source, :module, Budget.unlimited())
      {:ok, _calls, _budget} = Calls.spans_result(source, :module, scan, budget)
    end)
  end

  defp scan_work(source) do
    scan = &Scanner.scan_result(source, :module, &1)
    work(fn -> {:ok, _scan, _budget} = scan.(Budget.unlimited()) end)
  end

  defp tag_reductions(tag, count) do
    source = String.duplicate(tag, count)
    work(fn -> assert length(HTMLSpans.tags(source)) == count end)
  end

  defp work(fun) do
    run(fn ->
      {:reductions, start} = Process.info(self(), :reductions)
      fun.()
      {:reductions, stop} = Process.info(self(), :reductions)
      stop - start
    end)
  end

  defp call_reductions(open, close, count) do
    source = String.duplicate(open, count) <> String.duplicate(close, count)
    scan = {mask(source), [], []}
    spans = &Calls.spans_result(source, :module, scan, &1)
    work(fn -> {:ok, _calls, _budget} = spans.(Budget.unlimited()) end)
  end

  defp mask(source), do: Regex.replace(~r/[A-Za-z]/, source, "_")

  defp reductions(form, count, found \\ nil) do
    source = Enum.map_join(1..count, "\n", &String.replace(form, "@", "./m#{&1}.js"))

    run(fn ->
      {:reductions, start} = Process.info(self(), :reductions)
      {:ok, analysis} = Analysis.analyze(source, @opts)
      {:reductions, scanned} = Process.info(self(), :reductions)
      {:ok, refs} = Analysis.occurrences(analysis, @opts)
      {:reductions, stop} = Process.info(self(), :reductions)
      assert length(refs) == (found || count)
      {scanned - start, stop - scanned}
    end)
  end

  # A new process keeps the garbage of one measurement out of the next one.
  defp run(fun), do: fun |> Task.async() |> Task.await(30_000)
end

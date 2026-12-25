defmodule Crawler.Analysis.MemoryWorkTest do
  use ExUnit.Case, async: true
  use Crawler.QuietVM

  import Crawler.MemoryChargeHelpers

  alias Crawler.Analysis
  alias Crawler.Parser.Callbacks

  @margin Crawler.MemoryChargeHelpers.margin()
  @module %{content_type: "text/javascript", javascript_goal: :module}
  @classic %{content_type: "text/javascript", javascript_goal: :script}
  @css %{content_type: "text/css"}
  @html %{content_type: "text/html"}
  @svg %{content_type: "image/svg+xml"}
  @xml %{content_type: "application/xml"}
  @manifest %{content_type: "application/manifest+json", fetch_kind: :manifest}
  @source_map %{content_type: "application/json", fetch_kind: :source_map}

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
    assert Crawler.Analysis.Core.policy_scratch(%{attributes: [attribute]}) > 100_000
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
    policy = {Crawler.HTMLSpans.Util, :reference_tag_at, 3}

    for source <- ["<base href='#{value}'>", "<meta name=robots content='#{value}'>"] do
      {:ok, analysis} = Analysis.analyze(source, options(@html))
      budget = analysis.budget
      limit = budget.retained + 300_000
      analysis = %{analysis | budget: %{budget | limit: limit, peak: budget.retained}}
      assert :erlang.trace_pattern(policy, true, [:local, :call_count]) == 1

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
end

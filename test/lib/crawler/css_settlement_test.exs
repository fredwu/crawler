defmodule Crawler.CssSettlementTest do
  use Crawler.TestCase, async: false

  import Crawler.ParseHelpers

  alias Crawler.Execution
  alias Crawler.Parser.CssParser.Variables
  alias Crawler.Parser.CssSheets
  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.Store.Retained

  test "already-scanned groups preserve opaque identities and settle later definitions" do
    opts = options("css-bundle")
    group = {:srcdoc, opts.url, opts.url, <<1, 2, 3>>}
    source = :crypto.hash(:sha256, "source")

    definitions =
      css_sheet(css_scan(":root{--bg:url(found.png)}"), :definitions, opts.url, 0)

    uses = css_sheet(css_scan("a{background:var(--bg)}"), :uses, opts.url, 1)

    bundle = [
      %{
        style_group: group,
        source_revision: source,
        sheets: Enum.map([definitions, uses], &Map.put(&1, :imports, []))
      }
    ]

    assert {:ok, context} = CssSheets.resolve_groups(opts, bundle)
    assert [%{value: "found.png"}] = context.css_tokens.definitions
    assert context.css_tokens.uses == []
    assert context.css_revision != nil
  end

  # An execution that waited for the rest of its credit with a part already granted to
  # the cache could not be seen to wait for itself, so it waited until its deadline.
  for limit <- [80_000, 120_000, 160_000] do
    test "a group that #{limit} bytes cannot pay reports the limit without waiting" do
      opts = Map.put(options("css-unfunded"), :max_retained_bytes, unquote(limit))
      opts = %{opts | max_body: 20_000, attempt_timeout: 1_000}

      assert {:error, {:limit, :max_retained_bytes}} =
               Execution.run(opts, fn owned ->
                 resolve(owned, "a{background:var(--x,url(one.png))}")
               end)

      refute Enum.any?(:sys.get_state(Store).resources.receipts, fn {_ref, receipt} ->
               receipt.run == {opts.scope, opts.generation}
             end)
    end
  end

  # A sheet that comes between the description of a group and the registration that it
  # was made for makes the group larger than what was reserved for its snapshot.
  test "a group that grows before a sheet joins it is described again" do
    opts = options("css-grows")
    hold_described(opts)

    task =
      Task.async(fn ->
        Execution.run(opts, &resolve(&1, "b{background:var(--b,url(late.png))}"))
      end)

    assert_receive {:described, pid}

    assert :ok =
             Execution.run(opts, fn owned ->
               for n <- 1..12,
                   do: {:ok, _} = resolve(sheet(owned, n), "a{background:url(#{n}.png)}")

               :ok
             end)

    # The other execution does not settle the group for this one.
    wait(fn ->
      executions = Map.values(:sys.get_state(Store).executions)
      assert [%{worker: ^pid}] = Enum.filter(executions, &(&1.opts.scope == opts.scope))
    end)

    resume(pid)
    assert {:ok, context} = Task.await(task)
    assert [%{value: "late.png"}] = context.css_tokens.root
  end

  defp sheet(opts, n), do: %{opts | url: "https://css.test/grow/#{n}.css"}

  # Holds the first execution that asks for a group's description.
  defp hold_described(opts) do
    hook = make_ref()
    test = self()
    group = opts.style_group

    held = fn
      nil, {:in, {:"$gen_call", {pid, _}, {:describe, _, {_, _, ^group}}}}, _process ->
        true = :erlang.suspend_process(pid)
        send(test, {:described, pid})
        :done

      state, _event, _process ->
        state
    end

    :ok = :sys.install(CssSheets, {hook, held, nil})
    on_exit(fn -> :sys.remove(CssSheets, hook) end)
  end

  # The result was committed and its pictures count as emitted, so it is the one to use.
  test "a result that a newer revision follows at once keeps the pictures that it names" do
    opts = options("css-followed")
    set = %{opts | url: "https://css.test/b/set.css"}
    use = %{opts | url: "https://css.test/a/use.css"}

    assert {:ok, _} = Execution.run(set, &resolve(&1, ":root{--bg:url(shown.png)}"))

    assert {:ok, context} =
             Execution.run(use, fn owned ->
               hook = follow(owned)
               result = resolve(owned, "a{background:var(--bg)}")
               :sys.remove(CssSheets, hook)
               result
             end)

    assert [%{base_url: "https://css.test/a/use.css", token: %{value: "shown.png"}}] =
             context.css_references.root
  end

  # Tells the Store of another revision when the cache receives a result.
  defp follow(opts) do
    hook = make_ref()

    followed = fn
      state, {:in, {:crawler_resource_delivery, _, _, _, _, {:commit, _, _, _, _}}}, _process ->
        owned = Map.drop(opts, [:execution_lease])
        Store.notify_css_revision(owned, opts.style_group, {make_ref(), 1_000}, nil)
        :sys.get_state(Store)
        state

      state, _event, _process ->
        state
    end

    :ok = :sys.install(CssSheets, {hook, followed, nil})
    hook
  end

  # The stylesheet of the earlier one was dropped, with the references that it has.
  test "a revision whose result comes after that of a later one is superseded" do
    opts = options("css-earlier")
    hold_registered(opts)

    earlier =
      Task.async(fn ->
        Execution.run(sheet(opts, 1), &resolve(&1, "a{background:var(--a,url(earlier.png))}"))
      end)

    assert_receive {:held, pid}

    # As if it had announced its revision while a third one had the group.
    key = {{opts.scope, opts.generation}, opts.style_group}
    wait(fn -> assert is_map_key(:sys.get_state(Store).css_jobs, key) end)
    :sys.replace_state(Store, fn state -> put_in(state.css_jobs[key].owner, nil) end)

    assert {:ok, context} =
             Execution.run(
               sheet(opts, 2),
               &resolve(&1, "b{background:var(--b,url(later.png))}")
             )

    pictures = context.css_references |> Map.values() |> List.flatten()
    assert Enum.map(pictures, & &1.token.value) == ["earlier.png"]
    resume(pid)
    assert {:ok, _context} = Task.await(earlier)
  end

  # Holds the first execution that registers a sheet of the group.
  defp hold_registered(opts) do
    hook = make_ref()
    test = self()
    group = opts.style_group

    held = fn
      nil, {:in, {:crawler_resource_delivery, _, _, pid, _, register}}, _process
      when elem(register, 0) == :register ->
        if elem(register, 1).style_group == group do
          true = :erlang.suspend_process(pid)
          send(test, {:held, pid})
          :done
        end

      state, _event, _process ->
        state
    end

    :ok = :sys.install(CssSheets, {hook, held, nil})
    on_exit(fn -> :sys.remove(CssSheets, hook) end)
  end

  defp resume(pid) do
    :sys.replace_state(CssSheets, fn state ->
      true = :erlang.resume_process(pid)
      state
    end)
  end

  # Two executions announce their revisions before the first of them schedules its own.
  # A runner settles the later one, again and again if the Store wanted the earlier.
  for owned? <- [false, true] do
    test "a revision that is scheduled late does not replace the later (owner: #{owned?})" do
      opts = options("css-late")
      cache = make_ref()
      key = {{opts.scope, opts.generation}, opts.style_group}
      announce = &Store.notify_css_revision(&1, opts.style_group, {cache, &2}, nil)
      revision = fn -> :sys.get_state(Store).css_jobs[key].revision end

      Execution.run(opts, fn owned ->
        announce.(owned, 1)
        announce.(owned, 2)
        test = self()

        schedule = fn owned ->
          send(test, Store.schedule_css(owned, opts.style_group, {cache, 1}))
        end

        if unquote(owned?), do: Execution.run(opts, schedule), else: schedule.(owned)
        expected = if unquote(owned?), do: :queued, else: :compute
        assert_receive {:ok, ^expected}
        assert revision.() == {cache, 2}
        announce.(owned, 3)
        assert revision.() == {cache, 3}
      end)
    end
  end

  # The credit that a group reserves first pays for a small part of `:max_css_work`.
  test "a group that needs more work than its first credit pays for resolves" do
    body = Enum.map_join(1..800, &"a#{&1}{background:var(--x#{&1},url(#{&1}.png))}")
    opts = %{options("css-wide") | max_analysis_bytes: 41_943_040}

    assert {:error, {:limit, {:css_graph, :work}}} =
             Execution.run(opts, &resolve(%{&1 | max_css_work: 1_024}, body))

    opts = %{options("css-wide") | max_analysis_bytes: 41_943_040, max_css_work: 100_000}
    opts = Map.merge(opts, %{max_css_pictures: 5_000, max_css_depth: 256})
    assert {:ok, context} = Execution.run(opts, &resolve(&1, body))
    assert length(context.css_tokens |> Map.values() |> List.flatten()) == 800
    assert_no_snapshot_owner(opts)
  end

  # A computation that its credit cannot pay ends, and is done again with more of it.
  for {name, body, retained} <- [
        {"that its first credit pays", "a{background:var(--x,url(a.png))}", 64_000_000},
        {"that needs more than its first credit", :many, 64_000_000},
        {"that the budget can pay a part of", :many, 8_000_000},
        {"that the budget cannot pay", :more, 8_000_000}
      ] do
    test "a computation #{name} has no more than its grant" do
      rules = fn count ->
        Enum.map_join(1..count, &"a#{&1}{background:var(--x#{&1},url(#{&1}.png))}")
      end

      body =
        case unquote(body) do
          :many -> rules.(100)
          :more -> rules.(1_500)
          body -> body
        end

      opts =
        Map.merge(options("css-granted"), %{
          max_retained_bytes: unquote(retained),
          max_analysis_bytes: 41_943_040,
          max_css_work: 100_000,
          max_css_pictures: 10_000,
          max_css_depth: 256
        })

      {result, computed} = granted(fn -> Execution.run(opts, &resolve(&1, body)) end)

      if unquote(body) == :more,
        do: assert({:error, {:limit, :max_retained_bytes}} = result),
        else: assert({:ok, _context} = result)

      assert computed != []
      for {needed, capacity} <- computed, do: assert(needed <= capacity)
    end
  end

  test "the context of the committed result has no more than its grant either" do
    opts = Map.merge(options("css-recommitted"), %{max_analysis_bytes: 41_943_040})
    opts = Map.merge(opts, %{max_css_work: 100_000, max_css_pictures: 10_000})
    body = "a{background:var(--x,url(a.png))}"
    assert {:ok, context} = Execution.run(opts, &resolve(&1, body))
    {result, computed} = granted(fn -> Execution.run(opts, &resolve(&1, body)) end)
    assert result == {:ok, context}
    assert [{needed, capacity}] = computed
    assert needed <= capacity
  end

  # A sheet that replaces the one before it names other pictures.
  test "a group keeps the pictures of its last revision, and is charged for them" do
    opts = Map.put(options("css-replaced"), :max_css_pictures, 1_000)

    for count <- [1, 12] do
      for n <- 1..count do
        name = String.duplicate("long-name-#{n}-", 40)
        rules = for m <- 1..8, do: "a#{m}{background:var(--x#{m},url(#{name}#{m}.png))}"
        assert {:ok, _context} = Execution.run(opts, &resolve(&1, Enum.join(rules)))
      end

      run = {opts.scope, opts.generation}

      wait(fn ->
        refute is_map_key(
                 :sys.get_state(CssSheets).jobs,
                 {opts.scope, opts.generation, opts.style_group}
               )
      end)

      group = :sys.get_state(CssSheets).scopes[run].groups[opts.style_group]

      urls =
        for %{token: %{value: value}} <- group.outcome.pictures,
            do: "https://css.test/dir/" <> value

      assert Enum.sort(group.emitted) == Enum.sort(urls)

      receipt = receipt_record(group.output_receipt)
      assert {:ok, kept} = Retained.bytes({group.outcome, group.emitted}, 10_000_000)
      assert receipt.actual >= kept
    end
  end

  # The registration of a failed import has no sheet, so its receipt ends with its revision.
  test "a group is charged for the imports that failed and the sheets that joined" do
    opts = Map.put(options("css-failed"), :max_css_pictures, 1_000)

    assert {:ok, _context} =
             Execution.run(opts, &resolve(&1, "a{background:var(--x,url(a.png))}"))

    for count <- [1, 40] do
      for n <- 1..count do
        url = "https://css.test/" <> String.duplicate("missing-#{n}-", 60)
        assert CssSheets.settle(%{opts | url: url}) |> is_list()
      end

      run = {opts.scope, opts.generation}
      key = {opts.scope, opts.generation, opts.style_group}
      wait(fn -> refute is_map_key(:sys.get_state(CssSheets).jobs, key) end)
      group = :sys.get_state(CssSheets).scopes[run].groups[opts.style_group]
      assert MapSet.size(group.failed) >= count

      receipts = [group.output_receipt | Map.keys(group.receipts)]
      charged = receipts |> Enum.map(&receipt_record(&1).actual) |> Enum.sum()
      held = Map.take(group, [:outcome, :emitted, :failed, :joined, :pending, :sheets, :slots])
      assert {:ok, kept} = Retained.bytes(held, 10_000_000)
      assert charged >= kept
    end
  end

  test "a picture that a revision names again is found again" do
    opts = Map.put(options("css-again"), :max_css_pictures, 1_000)
    set = %{opts | url: "https://css.test/b/set.css"}
    use = %{opts | url: "https://css.test/a/use.css"}
    assert {:ok, _} = Execution.run(use, &resolve(&1, "a{background:var(--bg)}"))

    for name <- ["one", "two", "one"] do
      assert {:ok, context} = Execution.run(set, &resolve(&1, ":root{--bg:url(#{name}.png)}"))
      assert [%{value: value, base: "https://css.test/a/use.css"}] = context.css_tokens.root
      assert value == name <> ".png"
    end
  end

  # What each computation could take beside its input, and the last grant before it.
  defp granted(fun) do
    patterns = [
      {{Store, :resources, 2}, :returned},
      {{Variables, :analyze_result, 4}, :called},
      {{CssSheets, :project_result, 5}, :called}
    ]

    for {mfa, kind} <- patterns do
      Code.ensure_loaded!(elem(mfa, 0))
      match = if kind == :returned, do: [{:_, [], [{:return_trace}]}], else: true
      :erlang.trace_pattern(mfa, match, [:local])
    end

    :erlang.trace(self(), true, [:call, :set_on_spawn])

    try do
      result = fun.()
      {result, computed([], nil)}
    after
      :erlang.trace(self(), false, [:all])
      for {mfa, _kind} <- patterns, do: :erlang.trace_pattern(mfa, false, [:local])
    end
  end

  defp computed(found, capacity) do
    receive do
      {:trace, _pid, :return_from, {Store, :resources, 2}, {:ok, receipts}} ->
        computed(found, Enum.find_value(receipts, capacity, &granted_capacity/1))

      {:trace, _pid, :call, {_module, _function, arguments}} ->
        case List.last(arguments) do
          %{limit: limit, retained: retained} when is_integer(limit) ->
            computed([{limit - retained, capacity} | found], capacity)

          _ ->
            computed(found, capacity)
        end

      {:trace, _pid, _event, _} ->
        computed(found, capacity)

      {:trace, _pid, _event, _, _} ->
        computed(found, capacity)
    after
      100 -> Enum.reverse(found)
    end
  end

  defp granted_capacity({_receipt, capacity}), do: capacity
  defp granted_capacity(_receipt), do: nil

  defp resolve(opts, source) do
    sheet = css_sheet(css_scan(source), :root, opts.url, 0)

    CssSheets.resolve_groups(opts, [
      %{
        style_group: opts.style_group,
        source_revision: :crypto.hash(:sha256, source),
        sheets: [Map.put(sheet, :imports, [])]
      }
    ])
  end

  defp scratch(%{scope: scope, generation: generation}) do
    for {ref, %{kind: :scratch, run: {^scope, ^generation}}} <-
          :sys.get_state(Store).resources.receipts,
        do: ref
  end

  test "cached CSS context commits actual output without replacing its retained graph", _c do
    opts = options("css-cached-output")

    assert :ok =
             Execution.run(opts, fn owned ->
               source = "a{background:url(one.png)}"

               sheet =
                 css_sheet(css_scan(source), :root, owned.url, 0)
                 |> Map.put(:imports, [])

               bundle = [
                 %{
                   style_group: owned.style_group,
                   source_revision: :crypto.hash(:sha256, source),
                   sheets: [sheet]
                 }
               ]

               prior = scratch(owned)
               assert {:ok, fresh} = CssSheets.resolve_groups(owned, bundle)
               [fresh_output] = scratch(owned) -- prior
               assert_no_snapshot_owner(owned)

               group =
                 :sys.get_state(CssSheets).scopes[{owned.scope, owned.generation}].groups[
                   owned.style_group
                 ]

               assert group.output_receipt == fresh_output
               before = scratch(owned)
               assert {:ok, cached} = CssSheets.resolve_groups(owned, bundle)
               assert cached === fresh
               assert_no_snapshot_owner(owned)
               [cached_output] = scratch(owned) -- before
               state = :sys.get_state(Store)
               fresh_receipt = state.resources.receipts[fresh_output]
               cached_receipt = state.resources.receipts[cached_output]
               assert is_integer(fresh_receipt.actual)
               assert is_integer(cached_receipt.actual)
               assert cached_receipt.actual < cached_receipt.capacity
               assert {:ok, bytes} = Retained.bytes(cached, cached_receipt.actual)
               assert bytes <= cached_receipt.actual
               assert Authority.resource_current?(cached_output, owned.execution_lease, self())

               current =
                 :sys.get_state(CssSheets).scopes[{owned.scope, owned.generation}].groups[
                   owned.style_group
                 ]

               assert current.output_receipt === fresh_output
               assert current.outcome === group.outcome
               :ok
             end)
  end

  defp assert_no_snapshot_owner(opts) do
    refute Enum.any?(:sys.get_state(Store).resources.receipts, fn {_ref, receipt} ->
             receipt.kind == :css_snapshot and receipt.lease == opts.execution_lease and
               Map.has_key?(receipt.holders, self())
           end)
  end

  test "an admitted graph executes outside the cache and an unrelated scope can progress" do
    opts = options("css-held")
    observer = self()

    task =
      Task.async(fn ->
        Execution.run(opts, fn owned ->
          snapshot = stage(owned, "a{background:var(--missing,url(held.png))}")
          assert {:ok, :compute} = Store.schedule_css(owned, owned.style_group, snapshot.revision)
          send(observer, {:held_snapshot, self(), snapshot.revision, snapshot.snapshot_receipt})
          receive do: (:release -> :ok)
          finish(snapshot, owned)
        end)
      end)

    assert_receive {:held_snapshot, executor, _revision, _receipt}
    refute executor == Process.whereis(CssSheets)
    other = options("css-other")

    assert {:ok, [%{value: "other.png"}]} =
             resolve_stylesheet(other, "a{background:var(--none,url(other.png))}")

    send(executor, :release)
    assert Task.await(task) == :ok
  end

  test "the managed resolver calls the graph from its admitted executor" do
    opts = options("css-graph-process")
    observer = self()
    :erlang.trace_pattern({Variables, :analyze_result, 4}, true, [:local])

    try do
      assert {:ok, _context} =
               Execution.run(opts, fn owned ->
                 :erlang.trace(self(), true, [:call, {:tracer, observer}])

                 sheet =
                   css_sheet(
                     css_scan("a{background:var(--missing,url(trace.png))}"),
                     :root,
                     owned.url,
                     0
                   )
                   |> Map.put(:imports, [])

                 CssSheets.resolve_groups(owned, [
                   %{
                     style_group: owned.style_group,
                     source_revision: :crypto.hash(:sha256, "trace"),
                     sheets: [sheet]
                   }
                 ])
               end)

      assert_receive {:trace, executor, :call,
                      {Variables, :analyze_result, [_sheets, _fallbacks, _limits, _budget]}}

      refute executor == Process.whereis(CssSheets)
      refute executor == Process.whereis(Store)
    after
      :erlang.trace_pattern({Variables, :analyze_result, 4}, false, [:local])
    end
  end

  test "a superseded graph leaves one latest settlement and never publishes the old fallback" do
    opts = options("css-coalesced")
    observer = self()

    task =
      Task.async(fn ->
        Execution.run(opts, fn owned ->
          snapshot = stage(owned, "a{background:var(--late,url(old-fallback.png))}")
          assert {:ok, :compute} = Store.schedule_css(owned, owned.style_group, snapshot.revision)
          send(observer, {:held_snapshot, self(), snapshot.revision, snapshot.snapshot_receipt})
          receive do: (:release -> finish(snapshot, owned))
        end)
      end)

    assert_receive {:held_snapshot, executor, first_revision, _receipt}
    later = %{opts | url: "https://css.test/tokens/late.css"}

    sheet =
      css_sheet(css_scan(":root{--late:url(final.png)}"), :root, later.url, 0)
      |> Map.put(:imports, [])

    assert {:ok, context} =
             CssSheets.resolve_groups(later, [
               %{
                 style_group: opts.style_group,
                 source_revision: :crypto.hash(:sha256, "late"),
                 sheets: [sheet]
               }
             ])

    assert context.css_tokens.root == []
    key = {{opts.scope, opts.generation}, opts.style_group}
    assert Map.has_key?(:sys.get_state(Store).css_jobs, key)
    assert Enum.count(:sys.get_state(Store).css_jobs, fn {entry, _} -> entry == key end) == 1
    runners = Process.whereis(Crawler.CssRunners)
    :erlang.trace(runners, true, [:procs, {:tracer, self()}])

    try do
      send(executor, :release)
      assert {:superseded, latest} = Task.await(task)
      refute latest == first_revision
      cache_key = {opts.scope, opts.generation, opts.style_group}
      wait(fn -> refute Map.has_key?(:sys.get_state(CssSheets).jobs, cache_key) end)
      assert_receive {:trace, ^runners, :spawn, _runner, _}
    after
      :erlang.trace(runners, false, [:all])
    end

    group =
      :sys.get_state(CssSheets).scopes[{opts.scope, opts.generation}].groups[opts.style_group]

    assert MapSet.to_list(group.emitted) == ["https://css.test/dir/final.png"]
  end

  test "reset terminates the snapshot executor and releases its charge after DOWN" do
    opts = options("css-held-reset")
    observer = self()

    task =
      Task.async(fn ->
        Execution.run(opts, fn owned ->
          snapshot = stage(owned, "a{background:var(--missing,url(retained.png))}")
          assert {:ok, :compute} = Store.schedule_css(owned, owned.style_group, snapshot.revision)
          send(observer, {:held_snapshot, self(), snapshot.revision, snapshot.snapshot_receipt})
          receive do: (:release -> finish(snapshot, owned))
        end)
      end)

    assert_receive {:held_snapshot, executor, _revision, receipt}
    monitor = Process.monitor(executor)
    assert record = receipt_record(receipt)
    assert Map.has_key?(record.holders, executor)
    Store.drop_scope(opts.scope)
    refute Authority.current?(opts.scope, opts.generation, nil)
    assert Task.await(task) == {:error, :stale}
    assert_receive {:DOWN, ^monitor, :process, ^executor, :killed}
    wait(fn -> assert receipt_record(receipt) == nil end)
  end

  test "queued registration backing remains charged after producer death until the cache consumes it" do
    opts = options("css-queued-backing")
    cache = Process.whereis(CssSheets)
    :sys.suspend(cache)
    on_exit(fn -> if Process.alive?(cache), do: :sys.resume(cache) end)
    observer = self()

    caller =
      spawn(fn ->
        Execution.run(opts, fn owned ->
          prepared = prepared(owned, "a{background:var(--missing,url(queued.png))}")
          {:ok, facts} = Store.reserve_resource(owned, :css_facts, prepared.bytes, cache)

          {:ok, snapshot} =
            Store.reserve_resource(owned, :css_snapshot, 4 * prepared.bytes, cache)

          {:ok, output} =
            Store.reserve_resource(
              owned,
              :scratch,
              4 * prepared.bytes + 128 * owned.max_css_work,
              cache
            )

          :ok = Store.retain_resource(facts, Process.whereis(Store), %{})
          owned = Map.put(owned, :css_obligation_receipt, facts)

          {:ok, delivery} =
            Store.deliver_resource(
              facts,
              cache,
              {:register, owned,
               Map.put(prepared, :capacities, %{
                 snapshot: 4 * prepared.bytes,
                 output: 4 * prepared.bytes + 128 * owned.max_css_work
               }), snapshot, output, :resolve}
            )

          send(observer, {:queued_registration, self(), facts, delivery})
          receive do: (:never -> :ok)
        end)
      end)

    assert_receive {:queued_registration, executor, receipt, delivery}
    Process.exit(caller, :kill)
    wait(fn -> refute Process.alive?(executor) end)

    wait(fn ->
      record = receipt_record(receipt)
      assert record != nil
      assert record.holders[cache].status == :abandoned
    end)

    {:messages, messages} = Process.info(cache, :messages)

    delivery_index =
      Enum.find_index(messages, fn
        {:crawler_resource_delivery, ^receipt, _, _, ^delivery, _} -> true
        _ -> false
      end)

    abandon_index =
      Enum.find_index(messages, fn
        {:crawler_resource_abandon, ^receipt, _} -> true
        _ -> false
      end)

    assert is_integer(delivery_index)
    assert is_integer(abandon_index)
    assert delivery_index < abandon_index
    :sys.resume(cache)
    wait(fn -> assert receipt_record(receipt) == nil end)
    refute Map.has_key?(:sys.get_state(CssSheets).scopes, {opts.scope, opts.generation})

    refute Map.has_key?(
             :sys.get_state(CssSheets).jobs,
             {opts.scope, opts.generation, opts.style_group}
           )
  end

  test "cache death releases only cache holders and leaves Store and unrelated queues alive" do
    opts = options("css-cache-down")
    observer = self()

    task =
      Task.async(fn ->
        Execution.run(opts, fn owned ->
          snapshot = stage(owned, "a{background:var(--missing,url(retained.png))}")
          send(observer, {:held_snapshot, self(), snapshot.revision, snapshot.snapshot_receipt})
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive {:held_snapshot, executor, _revision, receipt}
    store = Process.whereis(Store)
    cache = Process.whereis(CssSheets)
    assert :ok = Supervisor.terminate_child(Crawler, CssSheets)
    assert Process.whereis(Store) == store
    assert Process.alive?(executor)
    assert Map.has_key?(receipt_record(receipt).holders, executor)
    assert {:ok, restarted} = Supervisor.restart_child(Crawler, CssSheets)
    refute cache == restarted
    send(executor, :release)
    assert Task.await(task) == :ok
    wait(fn -> assert receipt_record(receipt) == nil end)
  end

  test "absolute expiry revokes a held snapshot executor before it can commit" do
    opts = %{options("css-deadline") | attempt_timeout: 100}
    observer = self()

    task =
      Task.async(fn ->
        Execution.run(opts, fn owned ->
          snapshot = stage(owned, "a{background:var(--missing,url(expired.png))}")
          send(observer, {:held_snapshot, self(), snapshot.revision, snapshot.snapshot_receipt})
          receive do: (:never -> :ok)
        end)
      end)

    assert_receive {:held_snapshot, executor, _revision, receipt}
    assert Task.await(task) == {:error, {:deadline, :attempt}}
    refute Process.alive?(executor)
    wait(fn -> assert receipt_record(receipt) == nil end)
    assert Process.alive?(Process.whereis(Store))
    assert Process.alive?(Process.whereis(CssSheets))
  end

  defp options(label) do
    scope = unique_scope(label)
    on_exit(fn -> Store.dispose_scope(scope) end)

    %{
      scope: scope,
      generation: Store.generation(scope),
      queue: nil,
      url: "https://css.test/dir/#{label}.css",
      style_group: {:group, label},
      max_body: 262_144,
      max_analysis_bytes: 2_000_000,
      max_css_work: 1_000,
      attempt_timeout: 5_000,
      respect_robots: false
    }
  end

  defp prepared(opts, body) do
    revision = :crypto.hash(:sha256, body)
    id = {revision, :root, opts.url}

    sheet =
      css_sheet(css_scan(body), id, opts.url, 0)
      |> Map.merge(%{region_id: :root, source_revision: revision, imports: []})

    prepared = %{
      style_group: opts.style_group,
      source_revision: revision,
      sheets: [sheet],
      failed: [],
      joined: [opts.url]
    }

    {:ok, bytes} = Retained.bytes(prepared, opts.max_analysis_bytes)
    Map.put(prepared, :bytes, bytes + 16_384)
  end

  defp stage(opts, body) do
    prepared = prepared(opts, body)
    cache = Process.whereis(CssSheets)

    {:ok, descriptor} =
      GenServer.call(cache, {:describe, opts, {opts.scope, opts.generation, opts.style_group}})

    {:ok, facts} = Store.reserve_resource(opts, :css_facts, prepared.bytes, cache)

    {:ok, snapshot} =
      Store.reserve_resource(opts, :css_snapshot, descriptor.bytes + 2 * prepared.bytes, cache)

    {:ok, output} =
      Store.reserve_resource(
        opts,
        :scratch,
        descriptor.bytes + 2 * prepared.bytes + 128 * opts.max_css_work,
        cache
      )

    :ok = Store.retain_resource(facts, Process.whereis(Store), %{})
    opts = Map.put(opts, :css_obligation_receipt, facts)

    {:ok, ref} =
      Store.deliver_resource(
        facts,
        cache,
        {:register, opts,
         Map.put(prepared, :capacities, %{
           snapshot: descriptor.bytes + 2 * prepared.bytes,
           output: descriptor.bytes + 2 * prepared.bytes + 128 * opts.max_css_work
         }), snapshot, output, :resolve}
      )

    receive do
      {:crawler_resource_delivery, ^snapshot, _lease, _origin, ^ref, {:snapshot, payload}} ->
        Map.put(payload, :snapshot_receipt, snapshot)

      {^ref, error} ->
        flunk("snapshot rejected: #{inspect(error)}")
    after
      2_000 -> flunk("snapshot was not delivered")
    end
  end

  defp finish(snapshot, opts) do
    sheets = snapshot.group.sheets |> Map.values() |> Enum.sort_by(& &1.order)
    outcome = Variables.analyze(sheets, true, graph_revision: snapshot.revision)

    urls =
      Enum.map(outcome.pictures, fn picture ->
        {:ok, url} = Crawler.URL.resolve(picture.token.value, picture.base_url)
        url
      end)
      |> Enum.uniq()

    result = %{outcome: outcome, urls: urls, emit?: true}

    with {:ok, bytes} <- Retained.bytes(result, snapshot.output_capacity),
         :ok <- Store.commit_resource(snapshot.output_receipt, bytes),
         {:ok, ref} <-
           Store.deliver_resource(
             snapshot.output_receipt,
             snapshot.cache,
             {:commit, opts, {opts.scope, opts.generation, opts.style_group}, snapshot.revision,
              Map.put(result, :bytes, bytes)}
           ) do
      receive do
        {^ref, :ok} ->
          Store.complete_css(
            opts.execution_lease,
            opts.style_group,
            snapshot.revision,
            {:ok, snapshot.revision}
          )

        {^ref, error} ->
          error
      after
        2_000 -> flunk("commit was not acknowledged")
      end
    end
  end

  defp receipt_record(receipt), do: :sys.get_state(Store).resources.receipts[receipt]
end

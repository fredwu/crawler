defmodule Crawler.Store.IdleSourcesTest do
  # In a VM of its own because the tests look at all sources that the Store holds.
  use Crawler.OwnVM, case: Crawler.TestCase

  alias Crawler.Frontier.Ring
  alias Crawler.Store
  alias Crawler.Store.CreditWaits
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.SourceManager
  alias Crawler.StoreCookieHelpers
  alias Crawler.StoreInspection

  @body 1_000_000

  setup do
    empty_store()
    :persistent_term.put(__MODULE__, {self(), %{}})
    on_exit(fn -> :persistent_term.erase(__MODULE__) end)
    :ok
  end

  describe "without a lack of memory" do
    test "no source goes, and nothing is requested twice" do
      crawl = crawl(["/a", "/b", "/c"])
      assert in_memory() == ["/a", "/b", "/c"]
      refer(crawl, "/a")
      refer(crawl, "/b")
      assert in_memory() == ["/a", "/b", "/c"]
      assert requests() == ["/a", "/b", "/c"]
    end

    test "a reservation that fits takes nothing from anyone" do
      crawl(["/a", "/b"])
      assert {:ok, _, _} = reserve(free() - 12_000_000)
      assert in_memory() == ["/a", "/b"]
    end
  end

  describe "when memory is short" do
    test "the source that was used the longest time ago goes first" do
      crawl = crawl(["/a", "/b", "/c"])
      refer(crawl, "/a")
      assert evict(1) == ["/a", "/c"]
      assert evict(1) == ["/a"]
      assert evict(1) == []
    end

    test "a reservation takes only what it needs, before it waits" do
      crawl(["/a", "/b", "/c", "/d"])
      update(&elem(SourceManager.make_room(&1, {:none, :none}, free(&1) + 3_900_000), 1))
      wait(fn -> assert :sys.get_state(Store).source_caches == %{} end)
      assert in_memory() == ["/a", "/b", "/c", "/d"]

      # One and a half megabytes are missing.
      assert {:ok, _, _} = reserve(free() - 4_500_000)
      assert in_memory() == ["/c", "/d"]
    end

    test "a reservation takes caches first, and no source for what they refund" do
      crawl(["/a", "/b", "/c", "/d"])
      assert {:ok, _, _} = reserve(free() - 4_500_000)
      assert in_memory() == ["/a", "/b", "/c", "/d"]
    end

    # A turn looks at some of the caches. Those that an execution uses are in its way.
    test "no source goes before all caches have been looked at" do
      crawl(["/a"])
      in_store(&look_first/1)
    end

    # It would otherwise wait for as long as others give caches up.
    test "an analysis that has waited long takes what there is" do
      crawl(["/a"])
      spawn_filler(1_000_000, fn _owned -> :ok end)

      in_store(fn state ->
        [{_, row}] = Map.to_list(state.source_caches)
        rows = for _ <- 1..100, do: {make_ref(), %{row | links: Ring.put(Ring.new(), 1)}}
        order = ring(Enum.map(rows, &elem(&1, 0)))
        state = %{state | source_caches: Map.new(rows), source_cache_order: order}
        [{lease, %{arena: arena}}] = Map.to_list(state.executions)

        reserve = fn current ->
          ResourceManager.reserve_up_to(
            current,
            arena,
            lease,
            :analysis,
            65_000_000,
            self(),
            &Crawler.Store.SourceManager.make_room/3
          )
        end

        assert {{:error, {:limit, :max_retained_bytes}}, _} = reserve.(state)
        pressed = %{state | resources: Resources.press(state.resources, arena)}
        assert {{:ok, receipt, _capacity}, reserved} = reserve.(pressed)
        released = Resources.release(reserved.resources, receipt, self())
        ResourceManager.transition(reserved, released)
      end)
    end

    defp look_first(state) do
      [{id, row}] = Map.to_list(state.source_caches)
      used = %{row | links: Ring.put(Ring.new(), make_ref())}
      rows = for _ <- 1..100, do: {make_ref(), used}
      caches = Map.new([{id, row} | rows])
      order = ring(Enum.map(rows, &elem(&1, 0)) ++ [id])
      state = %{state | source_caches: caches, source_cache_order: order}

      run = {:none, :none}
      wanted = free(state) + 500_000
      assert {:more, next} = SourceManager.make_room(state, run, wanted)
      assert sources(next) == ["/a"]
      assert {:more, next} = SourceManager.make_room(next, run, wanted)
      assert is_map_key(next.source_cache_due, id)
      assert sources(next) == ["/a"]

      # So does a wait, and the room that a job leaves when it has ended.
      full = %{state | resources: %{state.resources | limit: state.resources.used + 500_000}}
      assert {false, next} = SourceManager.relieve_wait(full, run)
      assert sources(next) == ["/a"]
      assert sources(SourceManager.relieve(full, row.run)) == ["/a"]

      # None of the others can be given up, so the source goes with its cache.
      order = ring(Enum.map(rows, &elem(&1, 0)))
      state = %{state | source_cache_order: order}
      assert {:more, next} = SourceManager.make_room(state, run, wanted)
      assert sources(next) == ["/a"]
      assert {_found, next} = SourceManager.make_room(next, run, wanted)
      assert sources(next) == []
    end

    test "an analysis does not take less while refunds are on their way" do
      crawl(for(index <- 1..20, do: "/#{index}"))
      free = free()
      test = self()

      in_execution(fn owned ->
        for _ <- 1..16,
            do: {:ok, _} = Store.reserve_resource(owned, :scratch, div(free - 24_000_000, 16))

        send(test, Store.reserve_resource_up_to(owned, :analysis, 20_000_000))
      end)

      assert_receive {:ok, _, 20_000_000}
    end

    test "what caches still refund is not taken a second time" do
      crawl(["/a", "/b", "/c", "/d"])
      free = free()

      # Both ask before the refund of the first.
      update(fn state ->
        {:more, state} = SourceManager.make_room(state, {:none, :none}, free + 1_900_000)
        assert free(state) == free
        {:more, again} = SourceManager.make_room(state, {:none, :none}, free + 1_900_000)
        assert again.source_cache_order == state.source_cache_order
        again
      end)

      wait(fn -> assert map_size(:sys.get_state(Store).source_caches) == 2 end)
      wait(fn -> assert free() >= free + 1_900_000 end)
      assert in_memory() == ["/a", "/b", "/c", "/d"]
      assert :sys.get_state(Store).source_cache_due == %{}
    end

    test "an execution that has to wait takes the oldest ones first" do
      crawl(["/a", "/b", "/c"])
      free = free()

      in_execution(fn owned ->
        {:ok, _} = Store.reserve_resource(owned, :scratch, free - 9_000_000)
        {:ok, _} = Store.reserve_resource(owned, :scratch, 8_000_000)
        {:ok, _} = Store.reserve_resource(owned, :scratch, 5_000_000)
      end)

      assert in_memory() == []
      assert waits() == %{}
    end

    test "an execution that cannot begin takes them too" do
      ["/a", "/b"] |> crawl() |> drop_caches()
      fill_all()
      assert in_execution(fn _owned -> :began end) == :ok
      assert in_memory() == []
    end

    test "a completed job leaves room for small growth that cannot wait" do
      crawl = crawl(for(index <- 1..12, do: "/#{index}"))
      drop_caches(crawl)
      assert free() < 16_777_216
      update(&SourceManager.relieve(&1, {crawl.scope, crawl.generation}))
      assert free() >= 16_777_216
      assert "/12" in in_memory()
      refute "/1" in in_memory()
    end

    test "a page that its caller still holds stays" do
      page =
        Crawler.Fetcher.fetch(%{
          scope: make_ref(),
          url: url("/a"),
          html_tag: "img",
          respect_robots: false,
          max_body: 1_100_000,
          req_options: [plug: &__MODULE__.respond/1]
        })

      assert byte_size(page.body) == @body
      assert evict(1) == ["/a"]
    end

    test "a source whose caches are in use stays" do
      crawl(["/a"])
      [{id, %{links: links}}] = Map.to_list(:sys.get_state(Store).source_caches)
      used = Ring.put(links, make_ref())
      update(&put_in(&1.source_caches[id].links, used))
      assert evict(1) == ["/a"]
      update(&put_in(&1.source_caches[id].links, links))
      assert evict(1) == []
    end

    test "a worker that cannot begin takes them too" do
      crawl = crawl(for(index <- 1..14, do: "/#{index}"))
      fill_all()

      # Their caches would be enough.
      for _ <- 1..2, do: update(&SourceManager.relieve(&1, {crawl.scope, crawl.generation}))
      wait(fn -> assert :sys.get_state(Store).source_caches == %{} end)
      fill_all()
      assert length(in_memory()) == 14
      assert {:ok, %{state: :succeeded}} = Crawler.run_status(crawl(["/c"]))
      assert "/c" in in_memory()
      refute "/1" in in_memory()
    end

    # An adapter that returns a whole body reserves the body limit before it asks.
    test "the reservation of a whole body does not need all of them gone" do
      crawl(for(index <- 1..40, do: "/#{index}"))
      wait(fn -> assert :sys.get_state(Store).source_caches == %{} or free() < 33_554_432 end)
      count = length(in_memory())
      assert count > 30
      assert {:ok, %{state: :succeeded}} = Crawler.run_status(crawl(["/a"], max_body: 10_485_760))
      assert "/a" in in_memory()
      assert length(in_memory()) >= count - 20
    end

    test "each run only gives up its own for its own cap" do
      crawl(["/a"])
      capped = crawl(["/b", "/c"], max_retained_bytes: 20_000_000)
      run = {capped.scope, capped.generation}
      free = 20_000_000 - run(:sys.get_state(Store), capped).used
      update(&StoreInspection.evict_oldest(&1, run, free + 500_000))
      assert in_memory() == ["/a", "/c"]
    end

    test "a job that can still use a source keeps it" do
      hold("/b")
      crawl = crawl(["/a"], [], false)
      wait(fn -> assert in_memory() == ["/a"] end)
      {:ok, _} = Crawler.crawl_reference(url("/b"), crawl)
      assert_receive {:held, "/b", handler}

      # One worker, so it waits for that.
      {:ok, _} = Crawler.crawl_reference(url("/a"), other(crawl))
      assert evict(1) == ["/a"]
      send(handler, :go)
      await_idle(crawl)
      wait(fn -> refute executes?(crawl) end)
      assert requests() == ["/a", "/b"]
      assert evict(1) == ["/a"]
    end

    test "a page that a store keeps for the user stays" do
      crawl = crawl(["/a", "/b"], store: Store)
      assert evict(10 * @body) == ["/a", "/b"]
      for path <- ["/a", "/b"], do: assert(byte_size(page(crawl, path).body) == @body)
    end

    test "the caches of a source go with it, and everything is refunded" do
      crawl = crawl(["/page"], assets: [], max_depths: 1)
      assert map_size(:sys.get_state(Store).source_caches) == 1
      assert evict(1) == []

      wait(fn ->
        state = :sys.get_state(Store)
        assert state.source_caches == %{}
        assert state.source_cache_bytes == 0
        assert Enum.all?(state.resources.receipts, fn {_, r} -> r.kind not in [:analysis] end)
        assert run(state, crawl) == nil
      end)
    end
  end

  describe "after a source went" do
    test "a later reference sends its own request, once" do
      crawl = crawl(["/a"])
      assert evict(1) == []
      refer(crawl, "/a")
      assert requests() == ["/a", "/a"]
      assert in_memory() == ["/a"]
      refer(crawl, "/a", :script)
      assert requests() == ["/a", "/a"]
    end

    for evict? <- [false, true] do
      @tag evict?: evict?
      test "a followed reference is not followed again with other cookies, gone: #{evict?}", c do
        crawl = crawl(["/a"])
        completed = Store.ops_count(crawl.scope)
        if c.evict?, do: assert(evict(1) == [])

        # Cookies of another site change nothing about the request.
        :ok =
          StoreCookieHelpers.save_cookies(
            crawl.scope,
            "https://other.test/",
            ["id=1"],
            crawl.generation
          )

        {:ok, same} = Crawler.crawl_reference(url("/a"), crawl)
        assert same.target_handle == crawl.target_handle
        await_idle(crawl)
        assert requests() == ["/a"]
        assert Store.ops_count(crawl.scope) == completed
      end
    end

    test "a page is counted once" do
      crawl = crawl(["/page"], assets: [])
      completed = Store.ops_count(crawl.scope)
      evict(1)
      refer(crawl, "/page")
      assert Store.ops_count(crawl.scope) == completed
    end

    test "a forced crawl starts as without it" do
      crawl = crawl(["/a"])
      evict(1)
      {:ok, forced} = Crawler.crawl(url("/a"), Map.put(crawl, :force, true))
      await_idle(forced)
      assert requests() == ["/a", "/a"]
      assert forced.generation != crawl.generation
    end

    test "a paused crawl requests it when it is resumed" do
      crawl = crawl(["/a"])
      Crawler.pause(crawl)
      assert evict(1) == []
      {:ok, _} = Crawler.crawl_reference(url("/a"), other(crawl))
      assert requests() == ["/a"]
      Crawler.resume(crawl)
      wait(fn -> assert requests() == ["/a", "/a"] end)
      await_idle(crawl)
    end
  end

  describe "in an archive" do
    setup do
      {:ok, parent} = archive_parent()
      %{root: Path.join(parent, "archive")}
    end

    test "a later reference reads the staged bytes, whatever the site serves now", c do
      crawl = open_archive(c, "/a")
      assert evict(1) == []
      assert staged(crawl) == ["/a"]
      serve("/a", "another version")
      assert refer_open(crawl, "/a") == :succeeded
      assert close_archive(crawl) == :ready
      assert requests() == ["/a", "/gate"]
      assert @body in sizes(c.root)
      refute byte_size("another version") in sizes(c.root)
    end

    test "evicting and reinterpreting a userinfo URL keeps its raw witness", c do
      target = "http://user:pass@idle.test/a"
      crawl = open_archive(c, target, "/a")
      assert evict(1) == []
      state = :sys.get_state(Store)
      %{staged: staged} = source(state, crawl, target)
      assert staged.witness.physical_witness.final_url == target
      assert :erts_debug.flat_size(staged) * 8 + byte_size(staged.head) <= staged.bytes
      serve("/a", "another version")
      assert refer_open(crawl, target) == :succeeded
      assert close_archive(crawl) == :ready
      assert requests() == ["/a", "/gate"]
      assert @body in sizes(c.root)
    end

    test "evicting detaches sub-binary witness strings and keeps long content types", c do
      long_subtype = String.duplicate("a", 130)

      raw_buffer =
        :binary.copy("X", 8_192) <> "application/vnd." <> long_subtype <> :binary.copy("Y", 8_192)

      long_type = binary_part(raw_buffer, 8_192, byte_size("application/vnd.") + 130)
      assert :binary.referenced_byte_size(long_type) > byte_size(long_type)

      serve("/a", :binary.copy("b", @body), long_type)
      crawl = open_archive(c, "/a")
      assert evict(1) == []
      state = :sys.get_state(Store)
      %{staged: staged} = source(state, crawl, "/a")
      witness_type = staged.witness.physical_witness.content_type
      assert witness_type == long_type
      assert :binary.referenced_byte_size(witness_type) == byte_size(witness_type)
      assert :erts_debug.flat_size(staged) * 8 + byte_size(staged.head) <= staged.bytes
      serve("/a", "another version", long_type)
      assert refer_open(crawl, "/a") == :succeeded
      assert close_archive(crawl) == :ready
      assert requests() == ["/a", "/gate"]
    end

    test "the charge is what is kept to read them, and ends with the run", c do
      crawl = open_archive(c, "/a")
      before = :sys.get_state(Store)
      held = before.resources.used
      evict(1)
      state = :sys.get_state(Store)
      %{staged: staged} = source(state, crawl, "/a")
      assert held - state.resources.used > @body
      assert staged.bytes > 512 + byte_size(staged.head)
      assert staged.witness.physical_witness.final_url == url("/a")
      key = {crawl.scope, crawl.generation}
      was = Map.get(before.source_cache_run_bytes, key, 0)

      wait(fn ->
        state = :sys.get_state(Store)

        assert state.source_cache_bytes in [
                 staged.bytes,
                 before.source_cache_bytes + staged.bytes
               ]

        assert state.source_cache_run_bytes[key] in [staged.bytes, was + staged.bytes]
      end)

      assert :erts_debug.flat_size(staged) * 8 + byte_size(staged.head) <= staged.bytes
      assert close_archive(crawl) == :ready
      Crawler.stop(crawl)

      wait(fn ->
        state = :sys.get_state(Store)
        assert state.source_cache_bytes == 0
        assert state.source_cache_run_bytes == %{}
        assert state.resources.used == 0
      end)
    end

    test "staged bytes that have changed are not used", c do
      crawl = open_archive(c, "/a")
      evict(1)
      path = staged_path(crawl)
      File.chmod!(path, 0o600)
      File.write!(path, :binary.copy("y", @body))
      assert refer_open(crawl, "/a") == :failed
      refute close_archive(crawl) == :ready
      assert requests() == ["/a", "/gate"]
      refute File.exists?(c.root)
    end

    test "a text that was decoded for the archive is not decoded again", c do
      serve("/a", "<p>caf\xE9</p>", "text/html; charset=windows-1252")
      crawl = open_archive(c, "/a")
      evict(1)
      assert staged(crawl) == ["/a"]
      assert refer_open(crawl, "/a") == :succeeded
      assert close_archive(crawl) == :ready
      assert requests() == ["/a", "/gate"]
      texts = for path <- files(c.root), do: File.read!(path)
      assert Enum.any?(texts, &(&1 =~ "café"))
      refute Enum.any?(texts, &(&1 =~ "cafÃ©"))
    end

    test "a response that the archive does not have is requested again", c do
      crawl = open_archive(c, "/a")

      # A job that ended before it staged anything.
      update(fn state ->
        key = {crawl.scope, crawl.generation}
        put_in(state.exports[key].helper.manifest.responses, %{})
      end)

      evict(1)
      assert staged(crawl) == []
      state = :sys.get_state(Store)
      assert %{status: :vacant, source: nil, evicted?: true} = representation(state, crawl, "/a")
      Crawler.stop(crawl)
    end

    test "the source of a job that a limit ended is read from the stage too", c do
      crawl = open_archive(c, "/a")

      # The job staged it before a limit ended it.
      update(fn state ->
        id = representation_id(state, crawl, "/a")
        owner = state.scheduler.representations[id].owner
        limited = Crawler.Job.Outcome.new(:limited, {:limit, :analysis_bytes})
        state = put_in(state.scheduler.frontier.jobs[owner].outcome, limited)
        unused = Ring.put(state.scheduler.unused, id)
        SourceManager.release_unused(put_in(state.scheduler.unused, unused), 1)
      end)

      assert in_memory() == []
      assert staged(crawl) == ["/a"]
      Crawler.stop(crawl)
    end

    test "a response that cookies made stale is requested again, and its stage record goes", c do
      crawl = open_archive(c, "/a")
      evict(1)

      update(fn state ->
        id = representation_id(state, crawl, "/a")
        %{source: source} = value = state.scheduler.representations[id]
        stale = %{source.reuse | dependency: {:redirect_jar, make_ref()}}
        value = %{value | source: %{source | reuse: stale}}
        put_in(state.scheduler.representations[id], value)
      end)

      {:ok, _} = Crawler.crawl_reference(url("/a"), other(crawl))
      wait(fn -> assert Enum.count(requests(), &(&1 == "/a")) == 2 end)
      wait(fn -> assert staged(crawl) == [] end)
      Crawler.stop(crawl)
    end

    test "a write that is not done holds its source", c do
      crawl = open_archive(c, "/a")
      state = :sys.get_state(Store)
      %{receipt: receipt} = source(state, crawl, "/a")
      update(&%{&1 | holds: Crawler.Store.Holds.put(&1.holds, receipt, :export)})
      assert evict(1) == ["/a"]
      update(&%{&1 | holds: Crawler.Store.Holds.drop(&1.holds, receipt, :export)})
      assert evict(1) == []
      Crawler.stop(crawl)
    end

    test "a crawl that is cancelled while it reads leaves nothing behind", c do
      crawl = open_archive(c, "/a")
      evict(1)
      %{filesystem: filesystem} = :sys.get_state(Store).exports[{crawl.scope, crawl.generation}]
      reader = read_gate()
      {:ok, _} = Crawler.crawl_reference(url("/a"), other(crawl))
      assert_receive {:reading, ^reader, executor}
      monitors = for pid <- [executor, filesystem], do: Process.monitor(pid)
      Crawler.stop(crawl)
      for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _, _})

      wait(fn ->
        state = :sys.get_state(Store)
        assert {state.resources.used, state.source_cache_bytes} == {0, 0}
        assert state.executions == %{}
      end)
    end
  end

  test "a stall waits for what the caches refund before it gives up a source" do
    crawl(["/a", "/b"])

    in_store(fn state ->
      assert {:freed, state} = SourceManager.give_up(state, :store, 1)
      assert sources(state) == ["/a", "/b"]
      assert map_size(state.source_cache_due) == 2
      refute CreditWaits.quiet?(state, :store)
    end)
  end

  test "a stall gives up the idle sources before a wait" do
    ["/a", "/b"] |> crawl() |> drop_caches()
    assert CreditWaits.quiet?(:sys.get_state(Store), :store)
    update(fn state -> elem({:freed, _} = SourceManager.give_up(state, :store, 1), 1) end)
    assert in_memory() == []
    update(fn state -> elem({:none, _} = SourceManager.give_up(state, :store, 1), 1) end)
  end

  describe "when the oldest sources are protected" do
    # More than a turn looks at.
    setup do
      crawl = crawl(["/a"])
      update(&elem(SourceManager.make_room(&1, {:none, :none}, free(&1) + 900_000), 1))
      wait(fn -> assert :sys.get_state(Store).source_caches == %{} end)
      assert in_memory() == ["/a"]
      state = :sys.get_state(Store)
      kept = for _ <- 1..600, do: make_ref()
      ids = kept ++ [representation_id(state, crawl, "/a")]
      update(&put_in(&1.scheduler.sources, ring(ids)))
      on_exit(fn -> update(&put_in(&1.scheduler.sources, state.scheduler.sources)) end)
    end

    test "a wait gets what a later one gives" do
      free = free()

      in_execution(fn owned ->
        for _ <- 1..16,
            do: {:ok, _} = Store.reserve_resource(owned, :scratch, div(free - 600_000, 16))

        {:ok, _} = Store.reserve_resource(owned, :scratch, 800_000)
      end)

      assert in_memory() == []
    end

    test "an execution that cannot begin gets what a later one gives" do
      ledger = ResourceManager.ledger(:sys.get_state(Store))
      on_exit(fn -> update(&put_in(&1.resources.limit, ledger.limit)) end)
      update(&put_in(&1.resources.limit, ledger.used + ledger.budget.global))
      assert in_execution(fn _owned -> :began end) == :ok
      assert in_memory() == []
    end

    test "the look at all of them takes more than one turn, and ends" do
      update(fn state ->
        assert {:more, state} = SourceManager.give_up(state, :store, 1)
        assert {:more, state} = SourceManager.give_up(state, :store, 1)
        assert {:freed, state} = SourceManager.give_up(state, :store, 1)
        assert sources(state) == []
        assert {:none, state} = SourceManager.give_up(state, :store, 1)
        state
      end)
    end

    # Those of another run are put back.
    test "the look at sources that stay in the order ends" do
      state = :sys.get_state(Store)
      [{id, value}] = Enum.filter(state.scheduler.representations, &ready?/1)
      ids = [id | for(_ <- 1..299, do: make_ref())]
      state = put_in(state.scheduler.representations, Map.new(ids, &{&1, value}))
      state = put_in(state.scheduler.sources, ring(ids))
      assert {:more, state} = SourceManager.give_up(state, {:none, :none}, 1)
      assert Ring.size(state.scheduler.sources) == 300
      assert {:none, _state} = SourceManager.give_up(state, {:none, :none}, 1)
    end

    test "the look begins again when something else changed meanwhile" do
      state = :sys.get_state(Store)
      assert {:more, state} = SourceManager.give_up(state, :store, 1)
      assert {1, 345} = state.source_scan
      state = put_in(state.scheduler.sources, ring(for(_ <- 1..700, do: make_ref())))
      assert {:more, state} = SourceManager.give_up(state, :store, 2)
      assert {2, 444} = state.source_scan
    end
  end

  defp ready?({_id, value}), do: match?(%{status: :ready, source: %{receipt: _}}, value)
  defp ring(ids), do: Enum.reduce(ids, Ring.new(), &Ring.put(&2, &1))

  test "one turn gives up a bounded number of sources" do
    crawl = crawl(for(index <- 1..100, do: "/s#{index}"))
    run = {crawl.scope, crawl.generation}
    update(&StoreInspection.evict_oldest(&1, run, 67_108_864))
    assert length(in_memory()) == 36
  end

  # The requests of a crawl with one worker come in order.
  defp crawl([first | rest], opts \\ [], idle? \\ true) do
    defaults = [
      scope: make_ref(),
      assets: ["images"],
      html_tag: "img",
      javascript_goal: :script,
      workers: 1,
      max_depths: 5,
      respect_robots: false,
      retries: 0,
      max_body: 1_100_000,
      req_options: [plug: &__MODULE__.respond/1]
    ]

    {:ok, crawl} = start_crawl(url(first), Keyword.merge(defaults, opts))
    if idle?, do: await_idle(crawl)

    for path <- rest do
      {:ok, _} = Crawler.crawl_reference(url(path), crawl)
      await_idle(crawl)
    end

    # What the last execution held is free when it has ended.
    if idle?, do: wait(fn -> refute executes?(crawl) end)

    crawl
  end

  # The same response for another context.
  defp other(crawl, goal \\ :module), do: Map.put(crawl, :javascript_goal, goal)

  defp refer(crawl, path, goal \\ :module) do
    {:ok, _} = Crawler.crawl_reference(url(path), other(crawl, goal))
    await_idle(crawl)
  end

  # An archive closes when its crawl has nothing left to do.
  defp open_archive(c, path, request_path \\ nil) do
    request_path = request_path || path
    hold("/gate")
    crawl = archive(c, path)

    # Two workers send their requests in any order.
    assert_receive {:request, ^request_path}
    send(self(), {:request, request_path})
    {:ok, _} = Crawler.crawl_reference(url("/gate"), crawl)
    assert_receive {:held, "/gate", gate}
    Process.put(:gate, gate)
    wait(fn -> assert idle_source?(crawl, path) end)
    crawl
  end

  defp archive(c, path),
    do: crawl([path], [save_to: c.root, workers: 2], false)

  defp idle_source?(crawl, path) do
    state = :sys.get_state(Store)
    id = representation_id(state, crawl, path)
    id && Crawler.Store.Scheduler.idle_source?(state.scheduler, id) and quiet?(state, crawl, id)
  end

  defp quiet?(state, crawl, id) do
    export = state.exports[{crawl.scope, crawl.generation}]
    is_map_key(export.helper.manifest.responses, id) and export.custody == %{}
  end

  defp refer_open(crawl, path) do
    {:ok, reference} = Crawler.crawl_reference(url(path), other(crawl))
    outcome = wait(fn -> assert StoreInspection.target_outcome(reference.target_handle) end)
    outcome.status
  end

  defp close_archive(crawl) do
    send(Process.get(:gate), :go)

    wait(fn ->
      assert {:ok, %{state: state}} = Crawler.export_status(crawl)
      assert state in [:ready, :failed, :limited, :cancelled]
      state
    end)
  end

  defp archive_parent do
    name = "idle-sources-" <> Base.encode16(:crypto.strong_rand_bytes(8))
    parent = Path.join(physical_tmp(), name)
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    {:ok, parent}
  end

  defp files(root),
    do: root |> Path.join("**") |> Path.wildcard() |> Enum.filter(&File.regular?/1)

  defp sizes(root), do: for(path <- files(root), do: File.stat!(path).size)

  defp staged_path(crawl) do
    export = :sys.get_state(Store).exports[{crawl.scope, crawl.generation}]
    [plan] = for {_, %{kind: :source} = plan} <- export.helper.staged, do: plan
    receipt = :sys.get_state(export.filesystem).receipt
    Path.join([receipt.stage, "source", plan.path])
  end

  # The next read of a staged source waits here.
  defp read_gate do
    test = self()
    ref = make_ref()
    hook = make_ref()

    callback = fn
      :armed, {:in, {:"$gen_call", {worker, _}, {:execution, _, {:export, _, command}}}}, _
      when elem(command, 0) == :filesystem ->
        :erlang.suspend_process(worker)
        send(test, {:reading, ref, worker})
        :done

      state, _event, _ ->
        state
    end

    :ok = :sys.install(Store, {hook, callback, :armed})
    on_exit(fn -> :sys.remove(Store, hook) end)
    ref
  end

  defp url("http://" <> _ = full), do: full
  defp url(path), do: "http://idle.test" <> path

  defp hold(path), do: configure(path, :hold)
  defp serve(path, body, type \\ "image/png"), do: configure(path, {body, type})

  defp configure(path, value) do
    {test, paths} = :persistent_term.get(__MODULE__)
    :persistent_term.put(__MODULE__, {test, Map.put(paths, path, value)})
  end

  def respond(conn) do
    {test, paths} = :persistent_term.get(__MODULE__)
    path = conn.request_path
    send(test, {:request, path})
    {body, type} = answer(paths[path], path, test)
    conn |> Plug.Conn.put_resp_header("content-type", type) |> Plug.Conn.send_resp(200, body)
  end

  defp answer(:hold, path, test) do
    send(test, {:held, path, self()})

    receive do
      :go -> {"gate", "image/png"}
    end
  end

  defp answer({_body, _type} = response, _path, _test), do: response
  defp answer(nil, "/page", _test), do: {"<p>page</p>", "text/html"}
  defp answer(nil, "/s" <> _, _test), do: {"small", "image/png"}
  defp answer(nil, _path, _test), do: {:binary.copy("x", @body), "image/png"}

  defp requests do
    receive do
      {:request, path} ->
        Process.put(:requests, requested() ++ [path])
        requests()
    after
      0 -> requested()
    end
  end

  defp requested, do: Process.get(:requests, [])

  defp update(callback) do
    :sys.replace_state(Store, callback)
    :ok
  end

  # What the Store alone holds only the Store can give up. It keeps its state.
  defp in_store(callback) do
    test = self()

    update(fn state ->
      result =
        try do
          {:ok, callback.(state)}
        rescue
          error -> {:error, error, __STACKTRACE__}
        end

      send(test, {:in_store, result})
      state
    end)

    assert_receive {:in_store, result}
    with {:error, error, stacktrace} <- result, do: reraise(error, stacktrace)
  end

  # Makes `bytes` more room, and tells what is left.
  defp evict(bytes) do
    update(&StoreInspection.evict_oldest(&1, {:none, :none}, free(&1) + bytes))
    in_memory()
  end

  defp executes?(%{scope: scope}),
    do: Enum.any?(:sys.get_state(Store).executions, &match?({_, %{opts: %{scope: ^scope}}}, &1))

  defp in_memory, do: sources(:sys.get_state(Store))

  defp sources(state) do
    paths =
      for {_, %{status: :ready, source: %{receipt: _, value: response}}} <-
            state.scheduler.representations,
          do: URI.parse(Req.Response.get_private(response, :crawler_url)).path

    Enum.sort(paths)
  end

  defp staged(crawl) do
    state = :sys.get_state(Store)
    for path <- ["/a"], match?(%{staged: _}, source(state, crawl, path)), do: path
  end

  defp source(state, crawl, path), do: representation(state, crawl, path).source

  defp representation(state, crawl, path),
    do: state.scheduler.representations[representation_id(state, crawl, path)]

  defp representation_id(state, crawl, path) do
    Enum.find_value(state.scheduler.frontier.jobs, fn {_, %{job: job}} ->
      if job.logical_key == url(path) and elem(job.authority, 0) == crawl.scope,
        do: job.representation_id
    end)
  end

  defp page(crawl, path), do: Store.find({url(path), crawl.scope})
  defp run(state, crawl), do: state.resources.runs[{crawl.scope, crawl.generation}]
  defp waits, do: :sys.get_state(Store).credit.waits

  defp free(state \\ :sys.get_state(Store)) do
    ledger = ResourceManager.ledger(state)

    Resources.capacity(ledger, {:none, :none}, %{external_frontier_bytes: ledger.budget.global}).global
  end

  defp in_execution(callback) do
    opts = %{scope: make_ref(), max_analysis_bytes: 67_108_864, attempt_timeout: 60_000}

    Crawler.Execution.run(opts, fn owned ->
      callback.(owned)
      :ok
    end)
  end

  # The caches of sources go first.
  defp drop_caches(crawl) do
    paths = in_memory()
    fill_all()
    run = {crawl.scope, crawl.generation}

    wait(fn ->
      update(&elem(SourceManager.relieve_wait(&1, run), 1))
      assert :sys.get_state(Store).source_caches == %{}
    end)

    assert in_memory() == paths
  end

  # Holds `bytes` and reserves 6 MB, up to what the Store can give.
  defp reserve(bytes) do
    test = self()

    in_execution(fn owned ->
      for _ <- 1..16, do: {:ok, _} = Store.reserve_resource(owned, :scratch, div(bytes, 16))
      send(test, Store.reserve_resource_up_to(owned, :analysis, 6_000_000))
    end)

    assert_receive {:ok, _, 6_000_000} = reply
    reply
  end

  # Leaves less than an execution needs to begin, until the test ends.
  defp fill_all, do: spawn_filler(free() - 100_000, &fill/1)

  defp fill(owned) do
    {:ok, receipt} = Store.reserve_resource(owned, :scratch, 0)
    lease = owned.execution_lease
    extend = &GenServer.call(Store, {:extend_resource, lease, receipt, &1})
    replies = 1_024 |> Stream.iterate(&(&1 + 1_024)) |> Stream.map(extend)
    assert Enum.find(replies, &(&1 != :ok)) == {:error, :credit_busy}
  end

  defp spawn_filler(bytes, then) do
    test = self()

    pid =
      spawn_link(fn ->
        in_execution(fn owned ->
          for _ <- 1..16, do: {:ok, _} = Store.reserve_resource(owned, :scratch, div(bytes, 16))
          then.(owned)
          send(test, :filled)

          receive do
            :done -> :ok
          end
        end)
      end)

    assert_receive :filled
    on_exit(fn -> Process.exit(pid, :kill) end)
  end
end

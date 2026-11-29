defmodule Crawler.Store.CreditWaitTest do
  # Sync because the tests hold almost all of the Store-wide retained budget.
  use ExUnit.Case, async: false

  alias Crawler.Deadline
  alias Crawler.Store
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  # Small enough that an execution which holds it and retains it is not large.
  @copy 262_144

  # The tests fill what is free, so nothing that other tests left may be released
  # later, such as their idle source caches.
  setup do
    for {{scope, _generation}, _run} <- :sys.get_state(Store).resources.runs,
        do: Store.dispose_scope(scope)

    Crawler.TestHelpers.wait(fn -> assert :sys.get_state(Store).resources.runs == %{} end)
    :ok
  end

  test "a retain that other runs' credit blocks waits and succeeds once they release" do
    holder = spawn_holder()
    execution = start_execution(%{max_analysis_bytes: 4 * @copy})

    credit = hold_credit()
    send(execution, {:retain, holder, %{}})

    refute_receive {:retained, _}, 200
    release(credit)
    assert_receive {:retained, :ok}
  end

  test "a cookie write that other runs' credit blocks waits and succeeds once they release" do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    generation = Store.generation(scope)
    test = self()

    credit = hold_credit()

    spawn(fn ->
      send(
        test,
        {:saved, Store.save_cookies(scope, "https://credit.test/", ["id=1"], generation)}
      )
    end)

    refute_receive {:saved, _}, 200
    release(credit)
    assert_receive {:saved, :ok}
    assert Store.cookie_header(scope, "https://credit.test/", generation) == "id=1"
  end

  test "a retain over the execution's own cap fails at once while other runs hold credit" do
    holder = spawn_holder()
    execution = start_execution(%{max_analysis_bytes: div(@copy, 2) * 3})

    hold_credit()
    send(execution, {:retain, holder, %{}})

    assert_receive {:retained, {:error, {:limit, :arena_capacity}}}, 1_000
  end

  test "a retain that waits for credit returns the limit at its deadline" do
    holder = spawn_holder()
    execution = start_execution(%{max_analysis_bytes: 4 * @copy})

    hold_credit()
    send(execution, {:retain, holder, %{crawler_deadline: Deadline.after_ms(300)}})

    refute_receive {:retained, _}, 100
    assert_receive {:retained, {:error, {:limit, :max_retained_bytes}}}, 2_000
  end

  # Each execution holds a small charge and waits for large growth; none releases
  # before it gets that growth, and no other work holds credit.
  test "executions that only wait for each other's small charges all progress" do
    test = self()
    count = 56
    hold = div(free_credit() - 14_000_000, count)

    executions =
      for index <- 1..count do
        spawn(fn ->
          opts = %{scope: make_ref(), attempt_timeout: 10_000}

          Crawler.Execution.run(opts, fn owned ->
            for _ <- 1..4 do
              {:ok, receipt} = Store.reserve_resource(owned, :scratch, div(hold, 4))
              :ok = Store.commit_resource(receipt, div(hold, 4))
            end

            send(test, {:held, self()})

            receive do
              :grow -> :ok
            end

            send(
              test,
              {:grown, index, Store.reserve_resource_up_to(owned, :analysis, 20_000_000)}
            )
          end)
        end)
      end

    executors =
      for _ <- executions do
        assert_receive {:held, executor}
        executor
      end

    Enum.each(executors, &send(&1, :grow))

    for index <- 1..count do
      assert_receive {:grown, ^index, {:ok, _receipt, capacity}}, 8_000
      assert capacity >= 8_000_000
    end
  end

  test "when every execution waits, the last to become large fails at once and the rest go on" do
    share = div(free_credit(), 2) - 4_000_000

    first = start_filler(share)
    second = start_filler(share)
    send(first, {:grow, 12_000_000})
    send(second, {:grow, 12_000_000})

    assert_receive {:grown, ^second, {:error, {:limit, :max_retained_bytes}}}, 3_000
    refute_received {:grown, ^first, _}
    send(second, :done)
    assert_receive {:grown, ^first, {:ok, _receipt}}, 3_000
    send(first, :done)
  end

  test "a lone execution that the budget cannot pay fails before its deadline" do
    filler = start_filler(free_credit() - 4_000_000, Process.whereis(Store))
    send(filler, {:grow, 8_000_000})
    assert_receive {:grown, ^filler, {:error, {:limit, :max_retained_bytes}}}, 200
    send(filler, :done)
  end

  test "a lone execution waits while a dead holder's credit is still being released" do
    filler = start_filler(free_credit() - 4_000_000)
    :sys.replace_state(Store, &%{&1 | draining_holders: MapSet.new([self()])})
    send(filler, {:grow, 8_000_000})
    refute_receive {:grown, ^filler, _}, 100
    :sys.replace_state(Store, &%{&1 | draining_holders: MapSet.new()})
    assert_receive {:grown, ^filler, {:error, {:limit, :max_retained_bytes}}}, 3_000
    send(filler, :done)
  end

  # The first waits for the second's robots file, and the second for credit that
  # only the first could release.
  test "an execution that waits for another's result counts as waiting" do
    test = self()
    scope = make_ref()
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    share = div(free_credit(), 2) - 4_000_000
    opts = %{scope: scope, generation: generation, attempt_timeout: 30_000}
    origin = "https://blocked.test"

    owner =
      start_holder(opts, share, fn owned ->
        :owner = Store.claim_robots(scope, origin, generation, nil, "Crawler", owned)
        send(test, {:owns, self()})

        receive do
          :grow -> send(test, {:grown, Store.reserve_resource(owned, :scratch, 12_000_000)})
        end
      end)

    assert_receive {:owns, ^owner}

    dependent =
      start_holder(opts, share, fn owned ->
        send(test, {:waits, self()})

        send(
          test,
          {:answered, Store.claim_robots(scope, origin, generation, nil, "Crawler", owned)}
        )
      end)

    assert_receive {:waits, ^dependent}
    Crawler.TestHelpers.wait(fn -> assert :sys.get_state(Store).resources.tally.waiting == 1 end)
    send(owner, :grow)
    assert_receive {:grown, {:error, {:limit, :max_retained_bytes}}}, 3_000

    # The owner's end answers the dependent, which no longer waits.
    assert_receive {:answered, _answer}, 3_000
    Crawler.TestHelpers.wait(fn -> assert :sys.get_state(Store).resources.tally.waiting == 0 end)
  end

  defp start_holder(opts, bytes, callback) do
    test = self()

    spawn_link(fn ->
      Crawler.Execution.run(Map.put(opts, :max_analysis_bytes, 67_108_864), fn owned ->
        for _ <- 1..16 do
          {:ok, receipt} = Store.reserve_resource(owned, :scratch, div(bytes, 16))
          :ok = Store.commit_resource(receipt, div(bytes, 16))
        end

        send(test, {:held, self()})
        callback.(owned)
        :ok
      end)
    end)

    assert_receive {:held, executor}
    executor
  end

  test "an execution that still works is waited for", _c do
    share = div(free_credit(), 2) - 4_000_000
    working = start_filler(share)
    waiting = start_filler(share)
    send(waiting, {:grow, 12_000_000})
    refute_receive {:grown, ^waiting, _}, 1_000
    send(working, :done)
    assert_receive {:grown, ^waiting, {:ok, _receipt}}, 3_000
    send(waiting, :done)
  end

  # The run's own cap has room; the Store's reserve for the other run's unfinished
  # body is what refuses the growth, and that body is still arriving.
  test "a run that another run's body blocks waits for it, although its own cap is tighter" do
    test = self()

    body =
      spawn_link(fn ->
        opts = %{scope: make_ref(), max_body: 21_000_000, attempt_timeout: 30_000}

        Crawler.Execution.run(opts, fn owned ->
          {:ok, receipt} = Store.reserve_resource(owned, :response, 65_536)
          :ok = Store.extend_resource(owned, receipt, 30_000_000)
          send(test, {:body, self()})

          receive do
            :done -> :ok
          end
        end)
      end)

    on_exit(fn -> send(body, :done) end)
    assert_receive {:body, executor}

    capped = start_filler(14_000_000, nil, %{max_retained_bytes: 27_000_000})
    send(capped, {:grow, 11_500_000})
    refute_receive {:grown, ^capped, _}, 1_500
    send(executor, :done)
    assert_receive {:grown, ^capped, {:ok, _receipt}}, 3_000
    send(capped, :done)
  end

  # An execution in its own run that holds `bytes` and grows when told to. A
  # `holder` other than itself leaves its grants undelivered.
  defp start_filler(bytes, holder \\ nil, limits \\ %{}) do
    test = self()

    spawn_link(fn ->
      opts = %{scope: make_ref(), max_analysis_bytes: 67_108_864, attempt_timeout: 30_000}

      Crawler.Execution.run(Map.merge(opts, limits), fn owned ->
        for _ <- 1..16 do
          {:ok, receipt} =
            Store.reserve_resource(owned, :scratch, div(bytes, 16), holder || self())

          :ok = Store.commit_resource(receipt, div(bytes, 16))
        end

        send(test, {:filled, self()})

        receive do
          {:grow, more} ->
            send(test, {:grown, self(), Store.reserve_resource(owned, :scratch, more)})

            receive do
              :done -> :ok
            end

          :done ->
            :ok
        end
      end)
    end)

    assert_receive {:filled, filler}
    on_exit(fn -> send(filler, :done) end)
    filler
  end

  # Each run is stalled at its own cap, beside the other's calls and charges.
  test "two runs that each stall at their own cap both report the limit" do
    runs =
      for _ <- 1..2 do
        scope = make_ref()
        generation = Store.generation(scope)
        on_exit(fn -> Store.dispose_scope(scope) end)
        limits = %{scope: scope, generation: generation, max_retained_bytes: 20_000_000}
        for _ <- 1..2, do: start_filler(8_000_000, nil, limits)
      end

    for filler <- List.flatten(runs), do: send(filler, {:grow, 6_000_000})

    for [a, b] <- runs do
      assert_receive {:grown, refused, {:error, {:limit, :max_retained_bytes}}}
                     when refused == a or refused == b,
                     4_000

      other = if refused == a, do: b, else: a
      send(refused, :done)
      assert_receive {:grown, ^other, {:ok, _receipt}}, 4_000
      send(other, :done)
    end
  end

  # The producer has ended; only the process that it gave its grant to can free
  # the credit, and that process is about to.
  test "a grant that another process still has to settle is waited for" do
    test = self()

    holder =
      spawn(fn ->
        receive do
          :settle -> :ok
        end
      end)

    producer =
      spawn(fn ->
        opts = %{scope: make_ref(), max_analysis_bytes: 67_108_864, attempt_timeout: 30_000}

        Crawler.Execution.run(opts, fn owned ->
          for _ <- 1..10 do
            {:ok, receipt} = Store.reserve_resource(owned, :scratch, 4_000_000, holder)
            :ok = Store.commit_resource(receipt, 4_000_000)
            :ok = Store.release_resource(receipt)
          end

          send(test, :produced)
        end)
      end)

    monitor = Process.monitor(producer)
    assert_receive :produced
    assert_receive {:DOWN, ^monitor, :process, ^producer, _}
    Crawler.TestHelpers.wait(fn -> assert :sys.get_state(Store).resources.open_arenas == 0 end)

    waiting = start_filler(4_000_000)
    send(waiting, {:grow, 30_000_000})
    refute_receive {:grown, ^waiting, _}, 1_500
    send(holder, :settle)
    assert_receive {:grown, ^waiting, {:ok, _receipt}}, 3_000
    send(waiting, :done)
  end

  test "a younger body is refused what the older one still needs" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})
    {older, ledger} = open_body(ledger, 21_000_000)
    {younger, ledger} = open_body(ledger, 21_000_000)
    {third, ledger} = open_body(ledger, 21_000_000)

    grow = fn ledger, {_, lease, receipt}, bytes ->
      Resources.extend(with_budget(ledger), receipt, lease, bytes)
    end

    {:ok, ledger, _} = grow.(ledger, older, 10_000_000)
    {:ok, ledger, _} = grow.(ledger, younger, 18_000_000)
    {:ok, ledger, _} = grow.(ledger, third, 18_000_000)

    # 18 MB are free, and the older body can still need 11 MB of them.
    assert {{:error, {:limit, :max_retained_bytes}}, _, _} = grow.(ledger, younger, 26_000_000)
    assert {:ok, ledger, _} = grow.(ledger, older, 16_000_000)
    assert {:ok, _, _} = grow.(ledger, older, 21_000_000)
  end

  # Such as executions that wait for a disk. Only a large one is left the partial
  # credit that it works in after its body.
  test "small arenas that have their bodies block no one" do
    ledger = Resources.new(%{max_retained_bytes: 40_000_000})

    ledger =
      Enum.reduce(1..40, ledger, fn _, ledger ->
        {{_, lease, receipt}, ledger} = open_body(ledger, 21_000_000)
        commit_body(ledger, lease, receipt, 450_000)
      end)

    {{arena, lease, receipt}, ledger} = open_body(ledger, 21_000_000)
    ledger = Resources.press(ledger, arena)
    wanted = 40_000_000 - ledger.used - 4_000_000
    assert {:ok, _, _} = Resources.extend(with_budget(ledger), receipt, lease, wanted)
  end

  test "a younger body leaves an older one its partial credit until it has had it" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})
    {{older, older_lease, older_receipt}, ledger} = open_body(ledger, 21_000_000)
    ledger = commit_body(ledger, older_lease, older_receipt, 20_000_000)

    {{younger, lease, receipt}, ledger} = open_body(ledger, 42_000_000, 50_000_000)
    {:ok, ledger, _} = Resources.extend(with_budget(ledger), receipt, lease, 31_000_000)
    ledger = Resources.press(ledger, younger)

    assert {{:error, {:limit, :max_retained_bytes}}, _, _} =
             Resources.extend(with_budget(ledger), receipt, lease, 38_000_000)

    ledger = Resources.press(ledger, older)

    assert {{:ok, _receipt, capacity}, ledger, _} =
             Resources.reserve_up_to(
               with_budget(ledger),
               older,
               older_lease,
               :analysis,
               20_000_000
             )

    assert capacity >= 8_000_000
    assert ledger.large[older] < ledger.large[younger]
    {:ok, ledger, _} = Resources.close(ledger, older)
    {_, ledger, _} = Resources.release(ledger, older_receipt, self())
    assert {:ok, _, _} = Resources.extend(with_budget(ledger), receipt, lease, 38_000_000)
  end

  test "only one of several small waiters gives way, however their checks interleave" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})
    {{first, _, _}, ledger} = open_body(ledger, 21_000_000)
    {{second, _, _}, ledger} = open_body(ledger, 21_000_000)
    ledger = ledger |> Resources.press(first) |> Resources.press(second) |> with_budget()

    assert Enum.all?([first, second], &Resources.stalled?(ledger, &1))

    for seen_by <- [first, second] do
      ledger = Resources.give_way(ledger, seen_by)
      assert Enum.filter([first, second], &Resources.gives_way?(ledger, &1)) == [second]
    end
  end

  # A process that has ended its work can need a moment to release what it holds.
  test "a stall is only reported once the ledger has stayed the same for a while" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})
    {{arena, lease, receipt}, ledger} = open_body(ledger, 21_000_000)
    ledger = ledger |> Resources.press(arena) |> with_budget()
    external = %{global: 0, run: 0}

    assert {0, ledger} = Resources.mark(ledger, arena, external, 1_000)
    assert {400, ledger} = Resources.mark(ledger, arena, external, 1_400)
    assert {0, _} = Resources.mark(ledger, arena, %{external | global: 1, run: 1}, 1_450)

    {:ok, changed, _} = Resources.narrow(ledger, receipt, lease, 1_000)
    assert {0, changed} = Resources.mark(with_budget(changed), arena, external, 1_500)
    assert {600, changed} = Resources.mark(changed, arena, external, 2_100)
    assert {0, _} = Resources.mark(Resources.unmark(changed, arena), arena, external, 2_200)

    # Another arena that resumes and waits again leaves the totals as they were.
    {{other, _, _}, ledger} = open_body(changed, 21_000_000)
    ledger = ledger |> Resources.press(other) |> with_budget()
    assert {0, ledger} = Resources.mark(ledger, arena, external, 3_000)
    ledger = ledger |> Resources.granted(other) |> Resources.press(other)
    assert {0, _} = Resources.mark(ledger, arena, external, 3_600)
  end

  # Five bodies hold 60 of 64 MB. The oldest can still need 9 MB.
  test "the newest large waits give way until the oldest can get what it needs" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})

    {bodies, ledger} =
      Enum.map_reduce(1..5, ledger, fn _, ledger ->
        {{arena, lease, receipt}, ledger} = open_body(ledger, 21_000_000)

        grown =
          Resources.extend(
            %{with_budget(ledger) | limit: 640_000_000},
            receipt,
            lease,
            12_000_000
          )

        {:ok, ledger, _} = grown
        {arena, Resources.press(%{ledger | limit: 64_000_000}, arena)}
      end)

    ledger = Resources.give_way(with_budget(ledger), hd(bodies))

    assert Enum.map(bodies, &Resources.gives_way?(ledger, &1)) ==
             [false, false, false, false, true]

    # One that was granted credit after all goes on.
    granted = Resources.granted(ledger, List.last(bodies))
    refute Resources.gives_way?(granted, List.last(bodies))
  end

  # Each holds 23 MB. The older one's next step fits once the younger releases.
  test "the oldest of several large waits never gives way" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})

    {[older, younger], ledger} =
      Enum.map_reduce(1..2, ledger, fn _, ledger ->
        {{arena, lease, receipt}, ledger} = open_body(ledger, 64_000_000, 70_000_000)
        wide = %{with_budget(ledger) | limit: 640_000_000}
        {:ok, ledger, _} = Resources.extend(wide, receipt, lease, 23_000_000)
        {{arena, lease, receipt}, Resources.press(%{ledger | limit: 64_000_000}, arena)}
      end)

    ledger = Resources.give_way(with_budget(ledger), elem(younger, 0))
    refute Resources.gives_way?(ledger, elem(older, 0))
    assert Resources.gives_way?(ledger, elem(younger, 0))
  end

  # The oldest has its body, and works in what it can get: 8 of 64 MB, beside the
  # margin of 2 MB. 4 MB are free.
  for {name, held, transferred, given} <- [
        {"the newest one releases enough", [13_000_000, 7_000_000], 0, [false, true]},
        {"credit that moved to another owner stays", [12_000_000, 3_000_000], 5_000_000,
         [true, true]}
      ] do
    test "waits give way until the oldest gets its partial credit: #{name}" do
      limit = 64_000_000
      ledger = Resources.new(%{max_retained_bytes: limit})
      transferred = unquote(transferred)
      wide = &%{&1 | budget: %{global: -limit, run: fn _ -> -limit end}}

      {[{oldest, lease, _} | younger], ledger} =
        Enum.map_reduce([40_000_000 | unquote(held)], ledger, fn bytes, ledger ->
          {{arena, lease, receipt}, ledger} = open_body(ledger, 45_000_000, 70_000_000)
          {:ok, ledger, _} = Resources.extend(wide.(ledger), receipt, lease, bytes)
          {:ok, ledger, _} = Resources.commit(ledger, receipt, lease, bytes)
          {{arena, lease, receipt}, Resources.press(ledger, arena)}
        end)

      {newest, newest_lease, _} = List.last(younger)
      ledger = wide.(ledger)
      {:ok, ledger, _} = Resources.transfer_external(ledger, newest, newest_lease, transferred)
      ledger = Resources.press(ledger, newest)
      budget = fn ledger -> %{ledger | budget: %{free_budget() | global: transferred}} end
      reserve = &Resources.reserve_up_to(budget.(&1), oldest, lease, :scratch, 20_000_000)
      assert {{:error, {:limit, :max_retained_bytes}}, _, _} = reserve.(ledger)

      marked = Resources.give_way(budget.(ledger), oldest)
      refute Resources.gives_way?(marked, oldest)

      assert Enum.map(younger, fn {arena, _, _} -> Resources.gives_way?(marked, arena) end) ==
               unquote(given)

      released =
        for {arena, _, body} <- younger, Resources.gives_way?(marked, arena), reduce: marked do
          ledger ->
            {:ok, ledger, _} = Resources.close(ledger, arena)
            {_, ledger, _} = Resources.release(ledger, body, self())
            ledger
        end

      assert {{:ok, _, _}, _, _} = reserve.(released)
    end
  end

  # The Store has room, but the run has 8 MB. The oldest can still need 26 MB, and
  # each younger one releases 14 MB.
  test "waits that their run limits give way until the run has room for the oldest" do
    run = 64_000_000
    ledger = Resources.new(%{max_retained_bytes: 10 * run})
    key = {make_ref(), make_ref()}

    {[oldest | younger], ledger} =
      Enum.map_reduce(1..4, ledger, fn _, ledger ->
        {{arena, lease, receipt}, ledger} = open_body(ledger, 40_000_000, 70_000_000, key)
        wide = %{with_budget(ledger) | runs: limit_run(ledger, key, 10 * run)}
        {:ok, ledger, _} = Resources.extend(wide, receipt, lease, 14_000_000)
        ledger = %{ledger | runs: limit_run(ledger, key, run)}
        {{arena, lease, receipt}, Resources.press(ledger, arena)}
      end)

    {arena, lease, receipt} = oldest
    marked = Resources.give_way(with_budget(ledger), arena)
    given = for {other, _, _} <- younger, Resources.gives_way?(marked, other), do: other
    refute Resources.gives_way?(marked, arena)
    assert [_, _] = given

    released =
      for {other, _, body} <- younger, other in given, reduce: marked do
        ledger ->
          {:ok, ledger, _} = Resources.close(ledger, other)
          {_, ledger, _} = Resources.release(ledger, body, self())
          ledger
      end

    assert {:ok, _, _} = Resources.extend(with_budget(released), receipt, lease, 40_000_000)
  end

  test "a wait for work does not keep the mark of an earlier wait for credit" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})
    {{arena, _, _}, ledger} = open_body(ledger, 21_000_000)
    ledger = ledger |> Resources.press(arena) |> with_budget() |> Resources.give_way(arena)
    assert Resources.gives_way?(ledger, arena)

    ledger = Resources.block(ledger, arena)
    refute Resources.gives_way?(ledger, arena)
    assert ledger.waiters == %{}
    assert ledger.tally.waiting == 1
    ledger = Resources.unblock(ledger, arena)
    assert ledger.tally.waiting == 0
  end

  # The deadline leaves time to see the wait that it ends.
  test "an execution whose wait ended at its deadline waits no more" do
    test = self()
    holder = start_filler(div(free_credit(), 2))
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    spawn_link(fn ->
      opts = %{scope: scope, max_analysis_bytes: 67_108_864, attempt_timeout: 30_000}

      Crawler.Execution.run(opts, fn owned ->
        limited = %{owned | crawler_deadline: Deadline.after_ms(2_000)}
        result = Store.reserve_resource(limited, :scratch, 50_000_000)
        send(test, {:ended, self(), result})

        receive do
          :done -> :ok
        end
      end)
    end)

    Crawler.TestHelpers.wait(fn ->
      assert :sys.get_state(Store).resources.tally.waiting == 1
    end)

    assert_receive {:ended, waiting, {:error, {:limit, :max_retained_bytes}}}, 4_000
    assert :sys.get_state(Store).resources.tally.waiting == 0
    monitors = for pid <- [holder, waiting], do: {pid, Process.monitor(pid)}
    for {pid, _monitor} <- monitors, do: send(pid, :done)
    for {pid, monitor} <- monitors, do: assert_receive({:DOWN, ^monitor, :process, ^pid, _})
  end

  test "a lone large wait gives way even when its need would fit" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})
    {{arena, lease, receipt}, ledger} = open_body(ledger, 21_000_000)
    {:ok, ledger, _} = Resources.extend(with_budget(ledger), receipt, lease, 12_000_000)
    ledger = ledger |> Resources.press(arena) |> with_budget() |> Resources.give_way(arena)
    assert Resources.gives_way?(ledger, arena)
  end

  # The execution is open and waits, but the process that it gave its grant to
  # does not, and can release it.
  test "a grant of the waiting execution that another process can settle is waited for" do
    test = self()

    holder =
      spawn(fn ->
        receive do
          :settle -> :ok
        end
      end)

    on_exit(fn -> send(holder, :settle) end)

    waiting =
      spawn(fn ->
        opts = %{scope: make_ref(), max_analysis_bytes: 67_108_864, attempt_timeout: 30_000}

        Crawler.Execution.run(opts, fn owned ->
          for _ <- 1..10 do
            {:ok, receipt} = Store.reserve_resource(owned, :scratch, 4_000_000, holder)
            :ok = Store.release_resource(receipt)
          end

          send(test, {:grown, Store.reserve_resource(owned, :scratch, 30_000_000)})
        end)
      end)

    refute_receive {:grown, _}, 1_200
    send(holder, :settle)
    assert_receive {:grown, {:ok, _receipt}}, 3_000
    monitor = Process.monitor(waiting)
    assert_receive {:DOWN, ^monitor, :process, ^waiting, _}
  end

  defp commit_body(ledger, lease, receipt, bytes) do
    {:ok, ledger, _} = Resources.extend(with_budget(ledger), receipt, lease, bytes)
    {:ok, ledger, _} = Resources.commit(ledger, receipt, lease, bytes)
    ledger
  end

  test "an unfinished body leaves bounded room for the small growth of others" do
    ledger = Resources.new(%{max_retained_bytes: 64_000_000})
    {{_, lease, receipt}, ledger} = open_body(ledger, 21_000_000)
    {:ok, ledger, _} = Resources.extend(with_budget(ledger), receipt, lease, 2_000_000)

    # These hold less than a small share, so none of them is large.
    ledger =
      Enum.reduce(1..30, ledger, fn _, ledger ->
        {{_, lease, receipt}, ledger} = open_body(ledger, 21_000_000)
        {:ok, ledger, _} = Resources.extend(with_budget(ledger), receipt, lease, 800_000)
        ledger
      end)

    assert map_size(ledger.large) == 1

    # 38 MB are free. The body can still need 19 MB, and an eighth of the budget
    # is left for small growth, however many arenas there are.
    {{arena, lease, receipt}, ledger} = open_body(ledger, 21_000_000)
    ledger = Resources.press(ledger, arena)
    grow = &Resources.extend(with_budget(ledger), receipt, lease, &1)
    assert {:ok, _, _} = grow.(9_000_000)
    assert {{:error, {:limit, :max_retained_bytes}}, _, _} = grow.(14_000_000)
  end

  test "the tallies match the arenas and grants through any order of calls" do
    :rand.seed(:exsss, {1, 2, 3})

    ledger = %{with_budget(Resources.new()) | owner: Process.whereis(Store)}

    Enum.reduce(1..4_000, {ledger, [], []}, fn _, {ledger, arenas, grants} ->
      {ledger, arenas, grants} = step(:rand.uniform(7), with_budget(ledger), arenas, grants)
      assert tallies(ledger) == expected_tallies(ledger)
      {ledger, arenas, grants}
    end)
  end

  defp step(1, ledger, arenas, grants) do
    run = {:scope, :rand.uniform(3)}
    lease = make_ref()

    case Resources.acquire(ledger, run, lease, self(), 0, %{arena_cap: 30_000_000}) do
      {{:ok, arena}, ledger, _} -> {ledger, [{arena, lease} | arenas], grants}
      {_, ledger, _} -> {ledger, arenas, grants}
    end
  end

  defp step(op, ledger, [], grants) when op in [2, 3, 4, 5], do: {ledger, [], grants}

  defp step(2, ledger, arenas, grants) do
    {arena, lease} = Enum.random(arenas)
    holder = Enum.random([self(), Process.whereis(Store), Process.whereis(Crawler)])

    case Resources.reserve(ledger, arena, lease, :scratch, 10_000, holder) do
      {{:ok, receipt}, ledger, _} ->
        {ledger, arenas, Enum.uniq([{receipt, holder}, {receipt, self()}]) ++ grants}

      {_, ledger, _} ->
        {ledger, arenas, grants}
    end
  end

  defp step(3, ledger, arenas, grants) do
    {arena, _} = Enum.random(arenas)
    {Resources.press(ledger, arena), arenas, grants}
  end

  defp step(4, ledger, arenas, grants) do
    {arena, _} = Enum.random(arenas)
    {Resources.granted(ledger, arena), arenas, grants}
  end

  defp step(5, ledger, arenas, grants) do
    {arena, _} = closed = Enum.random(arenas)
    {:ok, ledger, _} = Resources.close(ledger, arena)
    {ledger, List.delete(arenas, closed), grants}
  end

  defp step(_op, ledger, arenas, []), do: {ledger, arenas, []}

  defp step(6, ledger, arenas, grants) do
    {receipt, holder} = Enum.random(grants)
    {_, ledger, _} = Resources.adopt(ledger, receipt, holder)
    {ledger, arenas, grants}
  end

  defp step(7, ledger, arenas, grants) do
    {receipt, holder} = grant = Enum.random(grants)
    {_, ledger, _} = Resources.release(ledger, receipt, holder)
    {ledger, arenas, List.delete(grants, grant)}
  end

  defp tallies(ledger),
    do:
      {Map.delete(ledger.tally, :resumed),
       Map.new(ledger.runs, fn {run, record} -> {run, Map.delete(record.tally, :resumed)} end)}

  defp expected_tallies(ledger) do
    count = fn arenas ->
      open = Enum.filter(arenas, fn {_, arena} -> arena.open? end)
      ids = MapSet.new(arenas, &elem(&1, 0))

      pending =
        for {_, receipt} <- ledger.receipts,
            {holder, grant} <- receipt.holders,
            grant.status in [:pending, :abandoned],
            grant.arena in ids,
            do: {grant.arena, holder == ledger.owner}

      %{
        open: length(open),
        waiting: Enum.count(open, fn {_, arena} -> arena.waiting? end),
        pending: length(pending),
        open_pending:
          Enum.count(pending, fn {id, owned?} -> owned? and ledger.arenas[id].open? end)
      }
    end

    runs =
      Map.new(ledger.runs, fn {run, _} ->
        {run, count.(Enum.filter(ledger.arenas, fn {_, arena} -> arena.run == run end))}
      end)

    {count.(ledger.arenas), runs}
  end

  defp limit_run(ledger, key, bytes),
    do: Map.update!(ledger.runs, key, &%{&1 | limit: bytes})

  defp open_body(ledger, cap, arena_cap \\ 30_000_000, run \\ {make_ref(), make_ref()}) do
    lease = make_ref()

    {{:ok, arena}, ledger, _} =
      Resources.acquire(ledger, run, lease, self(), 0, %{
        arena_cap: arena_cap,
        body_cap: cap
      })

    {{:ok, receipt}, ledger, _} =
      Resources.reserve(with_budget(ledger), arena, lease, :response, 65_536)

    {{arena, lease, receipt}, ledger}
  end

  test "bodies that grow in steps never hold what the oldest needs to finish" do
    cap = 21_000_000
    ledger = %{Resources.new(%{max_retained_bytes: 64_000_000}) | budget: free_budget()}

    {bodies, ledger} =
      Enum.map_reduce(1..8, ledger, fn _, ledger ->
        {body, ledger} = open_body(ledger, cap)
        {{body, 65_536}, ledger}
      end)

    grow_in_turn(with_budget(ledger), Map.new(bodies), cap)
  end

  # Grows every body by one step per round, and closes one that reaches its cap.
  defp grow_in_turn(_ledger, held, _cap) when held == %{}, do: :ok

  defp grow_in_turn(ledger, held, cap) do
    {next, left} =
      Enum.reduce(held, {ledger, held}, fn {{arena, lease, receipt} = key, bytes},
                                           {ledger, held} ->
        want = min(bytes + 1_000_000, cap)

        case Resources.extend(with_budget(ledger), receipt, lease, want) do
          {:ok, ledger, _} when want == cap ->
            {:ok, ledger, _} = Resources.close(ledger, arena)
            {_, ledger, _} = Resources.release(ledger, receipt, self())
            {ledger, Map.delete(held, key)}

          {:ok, ledger, _} ->
            {ledger, Map.put(held, key, want)}

          {{:error, {:limit, :max_retained_bytes}}, ledger, _} ->
            {ledger, held}
        end
      end)

    if left == held, do: flunk("every body waits for the others: #{inspect(Map.values(held))}")
    grow_in_turn(next, left, cap)
  end

  defp with_budget(ledger), do: %{ledger | budget: free_budget()}
  defp free_budget, do: %{global: 0, run: fn _ -> 0 end}

  # Growth that has not waited still leaves the margin for small reservations.
  test "a pressed arena draws into the margin and keeps a quarter of it" do
    run = {make_ref(), make_ref()}
    lease = make_ref()
    budget = %{global: 0, run: fn _ -> 0 end}
    ledger = %{Resources.new(%{max_retained_bytes: 64_000_000}) | budget: budget}

    {{:ok, arena}, ledger, _} =
      Resources.acquire(ledger, run, lease, self(), 0, %{arena_cap: 100_000_000})

    large = 60_000_000
    assert {:error, {:limit, :max_retained_bytes}} = Resources.grow(ledger, arena, large)

    pressed = Resources.press(ledger, arena)
    assert {:ok, %{used: used}} = Resources.grow(pressed, arena, large)
    assert used >= large

    over = 64_000_000 - 1_999_999
    assert {:error, {:limit, :max_retained_bytes}} = Resources.grow(pressed, arena, over)
  end

  # An execution in its own run that holds a committed copy and retains it for
  # a second holder when told to.
  defp start_execution(limits) do
    test = self()

    spawn_link(fn ->
      opts = Map.merge(%{scope: make_ref(), max_body: 1_024}, limits)

      Crawler.Execution.run(opts, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :source, @copy)
        :ok = Store.commit_resource(receipt, @copy)
        send(test, {:execution, self()})

        receive do
          {:retain, holder, credit} ->
            send(test, {:retained, retain(receipt, holder, credit)})
        end

        receive do
          :done -> :ok
        end
      end)
    end)

    assert_receive {:execution, execution}
    on_exit(fn -> send(execution, :done) end)
    execution
  end

  defp retain(receipt, holder, credit) when map_size(credit) == 0,
    do: Store.retain_resource(receipt, holder)

  defp retain(receipt, holder, credit), do: Store.retain_resource(receipt, holder, credit)

  defp spawn_holder do
    holder =
      spawn(fn ->
        receive do
          :done -> :ok
        end
      end)

    on_exit(fn -> send(holder, :done) end)
    holder
  end

  # Holds, in another run, all but less than 64 KB of the Store-wide credit
  # that is free now, in reservations small enough to need no margin.
  defp hold_credit do
    test = self()

    spawn(fn ->
      opts = %{scope: make_ref(), max_body: 1_024, max_analysis_bytes: 67_108_864}

      Crawler.Execution.run(opts, fn owned ->
        fill(owned)
        send(test, {:held, self()})

        receive do
          :drop -> :ok
        end
      end)
    end)

    assert_receive {:held, credit}
    on_exit(fn -> release(credit) end)
    credit
  end

  defp fill(owned) do
    free = free_credit()

    if free > 65_536 do
      bytes = min(free - 32_768, 4_194_304)
      {:ok, receipt} = Store.reserve_resource(owned, :scratch, bytes)
      :ok = Store.commit_resource(receipt, bytes)
      fill(owned)
    end
  end

  defp free_credit do
    state = :sys.get_state(Store)
    ledger = ResourceManager.ledger(state)
    ledger.limit - ledger.used - ledger.budget.global
  end

  defp release(credit), do: send(credit, :drop)
end

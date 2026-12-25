defmodule Crawler.Store.CreditPatienceTest do
  # In a VM of its own because the tests hold almost all of the Store-wide retained
  # budget, and for as long as it takes to see that a wait does not end.
  use Crawler.OwnVM

  import Crawler.CreditHelpers

  alias Crawler.Deadline
  alias Crawler.Store
  alias Crawler.StoreCookieHelpers

  @copy copy()

  setup do
    # The tests fill what is free.
    Crawler.TestHelpers.empty_store()
    :ok
  end

  test "a retain that other runs' credit blocks waits and succeeds once they release" do
    holder = spawn_holder()
    execution = start_execution(%{max_analysis_bytes: 4 * @copy})

    credit = hold_credit()
    send(execution, {:retain, holder, %{}})

    wait_for_waiters(1)
    refute_receive {:retained, _}, 50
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
        {:saved,
         StoreCookieHelpers.save_cookies(scope, "https://credit.test/", ["id=1"], generation)}
      )
    end)

    wait_for_pre_waiters(1)
    refute_receive {:saved, _}, 50
    release(credit)
    assert_receive {:saved, :ok}
    assert StoreCookieHelpers.cookie_header(scope, "https://credit.test/", generation) == "id=1"
  end

  test "a retain that waits for credit returns the limit at its deadline" do
    holder = spawn_holder()
    execution = start_execution(%{max_analysis_bytes: 4 * @copy})

    hold_credit()
    send(execution, {:retain, holder, %{crawler_deadline: Deadline.after_ms(300)}})

    wait_for_waiters(1)
    refute_receive {:retained, _}, 40
    assert_receive {:retained, {:error, {:limit, :max_retained_bytes}}}, 2_000
  end

  test "a lone execution waits while a dead holder's credit is still being released" do
    filler = start_filler(free_credit() - 4_000_000)
    :sys.replace_state(Store, &%{&1 | draining_holders: MapSet.new([self()])})
    send(filler, {:grow, 8_000_000})
    wait_for_waiters(1)
    refute_receive {:grown, ^filler, _}, 50
    :sys.replace_state(Store, &%{&1 | draining_holders: MapSet.new()})
    _ = Store.ops_count(make_ref())
    assert_receive {:grown, ^filler, {:error, {:limit, :max_retained_bytes}}}, 3_000
    send(filler, :done)
  end

  test "an execution that still works is waited for", _c do
    share = div(free_credit(), 2) - 4_000_000
    working = start_filler(share)
    waiting = start_filler(share)
    send(waiting, {:grow, 12_000_000})
    wait_for_waiters(1)
    refute_receive {:grown, ^waiting, _}, 50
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
    wait_for_waiters(1)
    refute_receive {:grown, ^capped, _}, 50
    send(executor, :done)
    assert_receive {:grown, ^capped, {:ok, _receipt}}, 3_000
    send(capped, :done)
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
    wait_for_waiters(1)
    refute_receive {:grown, ^waiting, _}, 50
    send(holder, :settle)
    assert_receive {:grown, ^waiting, {:ok, _receipt}}, 3_000
    send(waiting, :done)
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
        limited = %{owned | crawler_deadline: Deadline.after_ms(300)}
        result = Store.reserve_resource(limited, :scratch, 50_000_000)
        send(test, {:ended, self(), result})

        receive do
          :done -> :ok
        end
      end)
    end)

    wait_for_waiters(1)

    assert_receive {:ended, waiting, {:error, {:limit, :max_retained_bytes}}}, 4_000
    assert :sys.get_state(Store).resources.tally.waiting == 0
    monitors = for pid <- [holder, waiting], do: {pid, Process.monitor(pid)}
    for {pid, _monitor} <- monitors, do: send(pid, :done)
    for {pid, monitor} <- monitors, do: assert_receive({:DOWN, ^monitor, :process, ^pid, _})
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

          send(test, :granted)
          send(test, {:grown, Store.reserve_resource(owned, :scratch, 30_000_000)})
        end)
      end)

    assert_receive :granted
    wait_for_waiters(1)
    refute_receive {:grown, _}, 50
    send(holder, :settle)
    assert_receive {:grown, {:ok, _receipt}}, 3_000
    monitor = Process.monitor(waiting)
    assert_receive {:DOWN, ^monitor, :process, ^waiting, _}
  end

  defp wait_for_waiters(count) do
    Crawler.TestHelpers.wait(fn ->
      assert :sys.get_state(Store).resources.tally.waiting == count
    end)
  end

  defp wait_for_pre_waiters(count) do
    Crawler.TestHelpers.wait(fn ->
      assert map_size(:sys.get_state(Store).credit.pre_waiters) == count
    end)
  end
end

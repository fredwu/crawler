defmodule Crawler.Store.CreditWaitTest do
  # Sync because the tests hold almost all of the Store-wide retained budget.
  use ExUnit.Case, async: false

  alias Crawler.Deadline
  alias Crawler.Store
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  # Small enough that an execution which holds it and retains it is not large.
  @copy 262_144

  # The tests fill what is free, so the previous one's executions must be gone.
  setup do
    Crawler.TestHelpers.wait(fn -> assert :sys.get_state(Store).resources.open_arenas == 0 end)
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
    assert_receive {:grown, ^filler, {:error, {:limit, :max_retained_bytes}}}, 3_000
    send(filler, :done)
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

    capped = start_filler(20_000_000, nil, %{max_retained_bytes: 30_500_000})
    send(capped, {:grow, 8_500_000})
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

  test "bodies that grow in steps never hold what the oldest needs to finish" do
    cap = 21_000_000
    ledger = %{Resources.new(%{max_retained_bytes: 64_000_000}) | budget: free_budget()}

    {bodies, ledger} =
      Enum.map_reduce(1..8, ledger, fn _, ledger ->
        lease = make_ref()

        {{:ok, arena}, ledger, _} =
          Resources.acquire(ledger, {make_ref(), make_ref()}, lease, self(), 0, %{
            arena_cap: 30_000_000,
            body_cap: cap
          })

        {{:ok, receipt}, ledger, _} =
          Resources.reserve(with_budget(ledger), arena, lease, :response, 65_536)

        {{{arena, lease, receipt}, 65_536}, ledger}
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

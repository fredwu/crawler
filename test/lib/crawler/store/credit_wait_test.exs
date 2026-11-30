defmodule Crawler.Store.CreditWaitTest do
  # Sync because the tests hold almost all of the Store-wide retained budget, and
  # what they see has to happen at once.
  use ExUnit.Case, async: false

  import Crawler.CreditHelpers

  alias Crawler.Store

  @copy copy()

  # The tests fill what is free.
  setup do
    Crawler.TestHelpers.empty_store()
    :ok
  end

  test "a retain over the execution's own cap fails at once while other runs hold credit" do
    holder = spawn_holder()
    execution = start_execution(%{max_analysis_bytes: div(@copy, 2) * 3})

    hold_credit()
    send(execution, {:retain, holder, %{}})

    assert_receive {:retained, {:error, {:limit, :arena_capacity}}}, 1_000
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
end

defmodule Crawler.Store.CreditWaitTest do
  # Sync because the tests hold almost all of the Store-wide retained budget.
  use ExUnit.Case, async: false

  alias Crawler.Deadline
  alias Crawler.Store
  alias Crawler.Store.ResourceManager

  @copy 1_048_576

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

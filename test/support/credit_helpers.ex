defmodule Crawler.CreditHelpers do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Crawler.Store
  alias Crawler.Store.ResourceManager

  # Small enough that an execution which holds it and retains it is not large.
  @copy 262_144

  def copy, do: @copy

  def start_holder(opts, bytes, callback) do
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

  # An execution in its own run that holds `bytes` and grows when told to. A
  # `holder` other than itself leaves its grants undelivered.
  def start_filler(bytes, holder \\ nil, limits \\ %{}) do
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

  # An execution in its own run that holds a committed copy and retains it for
  # a second holder when told to.
  def start_execution(limits) do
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
    do: Store.retain_resource(receipt, holder, %{})

  defp retain(receipt, holder, credit), do: Store.retain_resource(receipt, holder, credit)

  def spawn_holder do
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
  def hold_credit do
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

  def free_credit do
    state = :sys.get_state(Store)
    ledger = ResourceManager.ledger(state)
    ledger.limit - ledger.used - ledger.budget.global
  end

  def release(credit), do: send(credit, :drop)
end

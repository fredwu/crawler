defmodule Crawler.Store.InvalidSizeTest do
  # Sync because a Store that an invalid size ends would fail other tests.
  use ExUnit.Case, async: false

  alias Crawler.Deadline
  alias Crawler.Execution
  alias Crawler.Store

  @invalid [-1, 1.0, nil, :infinity, "1", {:op, 0}]

  setup do
    scope = make_ref()
    generation = Store.generation(scope)
    store = Process.whereis(Store)
    on_exit(fn -> Store.dispose_scope(scope) end)

    on_exit(fn -> assert Process.whereis(Store) == store end)

    opts =
      Crawler.Options.assign_defaults(%{
        url: "https://size.test/",
        scope: scope,
        generation: generation
      })

    %{opts: opts, store: store}
  end

  # Runs `callback` in an execution and proves that it leaves no charge behind.
  defp owned(c, callback) do
    assert :ok =
             Execution.run(c.opts, fn owned ->
               before = charge(owned)
               callback.(owned)
               assert charge(owned) == before
               assert Process.whereis(Store) == c.store
               :ok
             end)
  end

  defp charge(owned) do
    state = :sys.get_state(Store)
    record = state.resources.arenas[state.executions[owned.execution_lease].arena]
    Map.take(record, [:free, :granted, :count])
  end

  for op <- [{:reserve, :scratch, -1}, {:reserve_up_to, :unknown, 8}, {:commit, -1}] do
    test "a batch with #{inspect(op)} commits nothing before it", c do
      owned(c, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :scratch, 4_096)

        bad =
          case unquote(Macro.escape(op)) do
            {name, kind, bytes} -> {name, kind, bytes, self()}
            {:commit, bytes} -> {:commit, receipt, bytes}
          end

        assert {:error, reason} = Store.resources(owned, [{:commit, receipt, 1_024}, bad])
        assert reason in [:invalid_size, :invalid_kind]
        assert %{actual: nil, capacity: 4_096} = :sys.get_state(Store).resources.receipts[receipt]
        assert :ok = Store.commit_resource(receipt, 2_048)
        Store.release_resource(receipt)
      end)
    end
  end

  for {reason, op} <- [
        invalid_response_charge: {:commit_response, 8, 16},
        unfunded: {:funding, %{}},
        unfunded: {:funding, :credit, :holder},
        unfunded: {:funding, :improper},
        unfunded: {:funding, :long},
        unfunded: {:funding, :later},
        unfunded: {:funding, :no_receipt},
        unfunded: {:funding, :no_capacity},
        stale: {:commit, {:op, 0}, 8},
        stale: {:commit, {:op, 1}, 8},
        stale: {:commit, "ref", 8},
        stale: {:commit_response, {:op, :first}, 8, 8},
        stale: {:reserve, :scratch, 8, :holder},
        stale: {:reserve_up_to, :scratch, 8, nil},
        stale: {:unknown, 1}
      ] do
    test "a batch with #{inspect(op)} is refused before any of it is applied", c do
      owned(c, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :response, 4_096)

        bad = malformed(unquote(Macro.escape(op)), receipt)

        assert Store.resources(owned, [{:commit, receipt, 1_024}, bad]) ==
                 {:error, unquote(reason)}

        assert %{actual: nil, capacity: 4_096} = :sys.get_state(Store).resources.receipts[receipt]
        Store.release_resource(receipt)
      end)
    end
  end

  defp malformed({:commit_response, bytes, copy}, receipt),
    do: {:commit_response, receipt, bytes, copy}

  defp malformed({:funding, role}, receipt) when is_atom(role),
    do: {:funding, credit(role, receipt)}

  defp malformed(op, _receipt), do: op

  defp credit(role, receipt) do
    credit = %{retained: [], backing: [], overlap: receipt, unavailable: 0}

    case role do
      :improper -> %{credit | retained: [receipt | receipt]}
      :long -> %{credit | backing: List.duplicate(receipt, 5)}
      :later -> %{credit | retained: [{:op, 2}]}
      :no_receipt -> %{credit | retained: [{:op, 0}]}
      :no_capacity -> %{credit | unavailable: {:shortfall, 0, 1, 0}}
    end
  end

  test "lists that are no lists are rejected", c do
    owned(c, fn owned ->
      {:ok, receipt} = Store.reserve_resource(owned, :scratch, 1_024)
      commit = {:commit, receipt, 512}
      lease = owned.execution_lease
      state = :sys.get_state(Store)
      run = &Crawler.Store.ResourceOps.run(state, lease, self(), &1, &2, true, true)

      assert run.([commit | :tail], []) == {{:error, :stale}, state}
      assert run.([commit], [receipt | :tail]) == {{:error, :stale}, state}
      Store.release_resource(receipt)
    end)
  end

  test "an unknown kind of resource is rejected", c do
    owned(c, fn owned ->
      assert Store.reserve_resource(owned, :unknown, 64) == {:error, :invalid_kind}
      assert Store.reserve_resource_up_to(owned, :unknown, 64) == {:error, :invalid_kind}
      ops = [{:reserve, :scratch, 64, self()}, {:reserve, :unknown, 64, self()}]
      assert Store.resources(owned, ops) == {:error, :invalid_kind}
    end)
  end

  for size <- @invalid do
    test "single resource requests reject #{inspect(size)}", c do
      size = unquote(Macro.escape(size))

      owned(c, fn owned ->
        assert Store.reserve_resource(owned, :scratch, size) == {:error, :invalid_size}
        assert Store.reserve_resource_up_to(owned, :scratch, size) == {:error, :invalid_size}

        {:ok, receipt} = Store.reserve_resource(owned, :response, 1_024)
        assert Store.extend_resource(owned, receipt, size) == {:error, :invalid_size}
        assert Store.narrow_resource(owned, receipt, size) == {:error, :invalid_size}
        assert Store.commit_resource(receipt, size) == {:error, :invalid_size}
        assert Store.commit_response_resource(receipt, size, 0) == {:error, :invalid_size}
        assert Store.commit_response_resource(receipt, 8, size) == {:error, :invalid_size}

        # The receipt is still as it was reserved.
        assert Store.commit_response_resource(receipt, 1_024, 0) == :ok
        assert Store.release_resource(receipt) == :ok
      end)
    end

    test "batches reject #{inspect(size)} and hold no charge of their valid operations", c do
      size = unquote(Macro.escape(size))

      owned(c, fn owned ->
        valid = {:reserve, :response, 1_024, self()}
        commit = {:commit_response, {:op, 0}, 1_024, 0}

        for invalid <- [
              {:reserve, :scratch, size, self()},
              {:reserve_up_to, :scratch, size, self()},
              {:commit, {:op, 0}, size},
              {:commit_response, {:op, 0}, size, 0},
              {:commit_response, {:op, 0}, 8, size}
            ] do
          assert Store.resources(owned, [valid, invalid]) == {:error, :invalid_size}
          assert Store.try_resources(owned, [valid, invalid, commit]) == {:error, :invalid_size}
        end

        for unavailable <- [size, {:shortfall, size, 1, 0}, {:shortfall, 0, size, 0}] do
          credit = %{retained: [], backing: [], overlap: {:op, 0}, unavailable: unavailable}

          assert Store.resources(owned, [valid, {:funding, credit}]) == {:error, :unfunded}
        end
      end)
    end

    test "a rejected batch still applies its release with #{inspect(size)}", c do
      owned(c, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :scratch, 1_024)
        specs = [{:scratch, unquote(Macro.escape(size))}]
        assert Store.reserve_resources(owned, specs, [receipt]) == {:error, :invalid_size}
        refute :sys.get_state(Store).resources.receipts[receipt]
      end)
    end

    test "an execution and a preparation reject #{inspect(size)}", c do
      size = unquote(Macro.escape(size))
      deadline = Deadline.after_ms(5_000)

      for key <- [:max_body, :max_analysis_bytes, :max_retained_bytes] do
        opts = Map.put(c.opts, key, size)
        assert Store.begin_execution(opts, deadline, nil, []) == {:error, :invalid_size}
        assert Store.begin_preparation(opts, deadline, self()) == {:error, :invalid_size}
      end

      assert {:ok, lease, {:error, :invalid_size}} =
               Store.begin_execution(c.opts, deadline, nil, [{:scratch, size}])

      opts = Map.put(c.opts, :execution_lease, lease)
      assert Store.finish_execution(opts, self(), %{}, size, [], []) == {:error, :invalid_size}
      assert Process.whereis(Store) == c.store
    end

    test "control accounting and admission reject #{inspect(size)}", c do
      size = unquote(Macro.escape(size))

      owned(c, fn owned ->
        assert Store.account_control_bytes(owned, size) == {:error, :invalid_control_bytes}

        assert Store.account_control_entity(owned, size, 1) == {:error, :stale_control_entity}

        assert Store.account_control_entity(owned, 1, size) == {:error, :invalid_control_bytes}
      end)

      opts = Map.merge(c.opts, %{max_frontier_bytes: size, queue: nil})
      assert Store.admit_job(opts, nil, :fetch, :reference) == {:error, :invalid_size}

      assert Store.admit_direct(opts, nil, Deadline.after_ms(5_000), :fetch, nil) ==
               {:error, :invalid_size}
    end
  end
end

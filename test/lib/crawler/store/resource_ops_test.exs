defmodule Crawler.Store.ResourceOpsTest do
  use ExUnit.Case, async: true

  alias Crawler.Deadline
  alias Crawler.Store

  setup do
    scope = make_ref()
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    opts = Crawler.Options.assign_defaults(%{scope: scope, generation: generation})
    {:ok, lease, _reserved} = Store.begin_execution(opts, Deadline.after_ms(5_000), nil, [])
    on_exit(fn -> Store.end_execution(lease) end)
    {:ok, opts: Map.put(opts, :execution_lease, lease)}
  end

  test "a batch that fails at a later operation leaves no charge", %{opts: opts} do
    free = free(opts)

    assert {:error, {:limit, :receipt_capacity}} =
             Store.resources(opts, [
               {:reserve, :scratch, 1_024, self()},
               {:reserve, :response, 2_048, Process.whereis(Store)},
               {:commit, {:op, 0}, 4_096}
             ])

    assert free(opts) == free
  end

  test "a batch applies its release list when an operation fails", %{opts: opts} do
    free = free(opts)
    assert {:ok, receipt} = Store.reserve_resource(opts, :scratch, 4_096)
    assert free(opts) < free

    assert {:error, {:limit, :receipt_capacity}} =
             Store.resources(opts, [{:commit, receipt, 8_192}], [receipt])

    assert free(opts) == free
  end

  test "later operations act on the receipts earlier operations reserved", %{opts: opts} do
    free = free(opts)
    assert {:ok, uncommitted} = Store.reserve_resource(opts, :scratch, 4_096)
    reserved = free - free(opts)
    assert :ok = Store.release_resource(uncommitted)

    assert {:ok, [receipt, :ok]} =
             Store.resources(opts, [
               {:reserve, :scratch, 4_096, self()},
               {:commit, {:op, 0}, 1_024}
             ])

    # The batch committed the receipt, so its unused capacity is refunded and
    # it cannot be committed again.
    assert free - free(opts) == reserved - 3_072
    assert {:error, :stale} = Store.resources(opts, [{:commit, receipt, 512}])

    assert :ok = Store.release_resources(opts, [receipt])
  end

  test "a stale execution reserves nothing but still releases", %{opts: opts} do
    assert {:ok, receipt} = Store.reserve_resource(opts, :scratch, 1_024)
    Store.dispose_scope(opts.scope)

    assert {:error, :stale} =
             Store.resources(opts, [{:reserve, :scratch, 1_024, self()}], [receipt])

    assert {:error, :unknown_grant} = Store.release_resource(receipt)
  end

  # What the execution's arena can still reserve: its free credit plus the
  # growth its cap allows. Other modules' usage does not change it.
  defp free(opts) do
    state = :sys.get_state(Store)
    arena = state.resources.arenas[state.executions[opts.execution_lease].arena]
    arena.free + arena.cap - arena.granted
  end
end

defmodule Crawler.StoreInspection do
  @moduledoc """
  Test-only Store requests that have no production caller.

  They set up scope work counters, settlement turns, direct waiters, export
  closure, and page returns that tests drive without a crawl.
  """

  import ExUnit.Assertions, only: [assert: 1]

  alias Crawler.Frontier
  alias Crawler.Frontier.Ring
  alias Crawler.Store.ExportRun
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.SourceManager
  alias Crawler.Store.State

  @store Crawler.Store

  def note_enqueued(scope, generation, queue),
    do: call({:note_enqueued, scope, generation, queue})

  @doc "Whether `queue` still has pending work in the scope's current run."
  def work_pending?(scope, generation, queue) do
    state = state()
    lease = Process.get(:crawler_execution_lease)

    Shared.current_work?(state, lease, scope, generation, queue) and
      (State.work_pending?(state, scope, queue) or
         ExportRun.automatic_pending?(state, scope) or
         Frontier.queue_pending(state.scheduler.frontier, {scope, generation}, queue) > 0)
  end

  def finish_work(scope, generation, queue \\ nil),
    do: call({:finish_work, scope, generation, queue})

  @doc "The scopes that `queue` still works in, including scopes whose run has ended."
  def queue_scopes(queue) when is_pid(queue), do: State.queue_scopes(state(), queue)

  def queue_scopes(_queue), do: []

  @doc """
  Gives up the oldest idle sources until `bytes` are free for `run` without
  evicting source caches first.
  """
  def evict_oldest(state, run, bytes) do
    saved =
      Map.take(state, [
        :source_cache_order,
        :source_cache_looks,
        :source_cache_scheduled?,
        :source_cache_refund_scheduled?
      ])

    hidden = %{
      state
      | source_cache_order: Ring.new(),
        source_cache_looks: %{},
        source_cache_scheduled?: false,
        source_cache_refund_scheduled?: false
    }

    {_more, next} = SourceManager.make_room(hidden, run, bytes)

    %{
      next
      | source_cache_order: saved.source_cache_order,
        source_cache_looks: saved.source_cache_looks,
        source_cache_scheduled?: next.source_cache_scheduled? or saved.source_cache_scheduled?,
        source_cache_refund_scheduled?:
          next.source_cache_refund_scheduled? or saved.source_cache_refund_scheduled?
    }
  end

  @doc "Stored-page holder counts, `receipt => {page, issued}`, from `Crawler.Store.Holds`."
  def persistent_counts(state \\ state()) do
    for {receipt, record} <- state.holds.receipts,
        Map.has_key?(record, :page) or Map.has_key?(record, :issued),
        into: %{},
        do: {receipt, {Map.get(record, :page, 0), Map.get(record, :issued, 0)}}
  end

  @doc "Receipts that a stored page, an issued copy, or a decoded-source witness holds."
  def persistent_resources(state \\ state()) do
    for {receipt, record} <- state.holds.receipts,
        Enum.any?([:page, :issued, :witness], &Map.has_key?(record, &1)),
        into: MapSet.new(),
        do: receipt
  end

  @doc "Per scope, the receipts that the scope's disposal releases."
  def scope_receipts(state \\ state()), do: state.holds.scopes

  @doc "Source-cache publication counts, `receipt => count`."
  def source_cache_holds(state \\ state()), do: holder_counts(state, :source_cache)

  @doc "Export custody counts, `receipt => count`."
  def export_custody(state \\ state()), do: holder_counts(state, :export)

  def robots_receipts(state \\ state()), do: state.robots_receipts

  @doc """
  The entries of a Store-wide map that belong to `scope`: those whose key or
  value names it, as a run key or in options. Other modules' work shares these
  maps while they run.
  """
  def owned_by(map, scope), do: Enum.filter(map, &mentions?(&1, scope))

  defp mentions?(term, term), do: true
  defp mentions?(term, scope) when is_tuple(term), do: mentions?(Tuple.to_list(term), scope)
  defp mentions?([head | tail], scope), do: mentions?(head, scope) or mentions?(tail, scope)
  defp mentions?(%_{} = struct, scope), do: struct |> Map.from_struct() |> mentions?(scope)
  defp mentions?(%{} = map, scope), do: map |> Map.to_list() |> mentions?(scope)
  defp mentions?(_term, _scope), do: false

  @doc """
  All that the Store keeps for `scope`, which can also be a generation: the
  entries of its maps, sets and rings that name it. What other scopes keep, and
  the totals of all scopes, can change between two reads.
  """
  def scope_state(scope, state \\ state()), do: project(state, scope)

  # A record has an atom for each field; a collection has any other keys.
  defp project(%Ring{members: members}, scope), do: project(members, scope) |> Map.keys()
  defp project(%MapSet{} = set, scope), do: Enum.filter(set, &mentions?(&1, scope))
  defp project(%_{} = record, scope), do: record |> Map.from_struct() |> project(scope)

  defp project(%{} = map, scope) do
    if Enum.all?(Map.keys(map), &is_atom/1),
      do: map |> Map.new(fn {field, value} -> {field, project(value, scope)} end) |> compact(),
      else: map |> Enum.flat_map(&entry(&1, scope)) |> Map.new()
  end

  defp project(_value, _scope), do: []

  defp entry({key, value}, scope) do
    cond do
      mentions?(key, scope) -> [{key, value}]
      not mentions?(value, scope) -> []
      is_struct(value, Ring) or is_struct(value, MapSet) -> [{key, project(value, scope)}]
      true -> [{key, value}]
    end
  end

  defp compact(map), do: Map.reject(map, fn {_field, kept} -> kept == [] or kept == %{} end)

  @doc "The charges of one run: its ledger, receipts and their holders, and its export."
  def run_ledger({_scope, _generation} = run, state \\ state()) do
    receipts = Map.filter(state.resources.receipts, fn {_ref, receipt} -> receipt.run == run end)

    %{
      run: state.resources.runs[run],
      receipts: receipts,
      holds: Map.take(state.holds.receipts, Map.keys(receipts)),
      export: state.exports[run] && state.exports[run].reserved_bytes
    }
  end

  @doc "Asserts that the Store's totals are the sums of what its runs are charged."
  def assert_totals(state \\ state()) do
    used = for {_run, run} <- state.resources.runs, do: run.used
    exports = for {_run, record} <- state.exports, do: record.reserved_bytes
    sources = Map.values(state.source_cache_run_bytes)
    unspent = state.source_cache_workspace + state.source_cache_refund
    cookies = for {_scope, jar} <- state.cookies, do: Crawler.Cookies.Jar.retained_cost(jar)
    assert state.resources.used == Enum.sum(used)
    assert state.export_bytes == Enum.sum(exports)
    assert state.source_cache_bytes == Enum.sum(sources) + unspent
    assert state.cookie_bytes == Enum.sum(cookies)
  end

  defp state, do: :sys.get_state(@store)

  defp holder_counts(state, kind) do
    for {receipt, %{^kind => count}} <- state.holds.receipts, into: %{}, do: {receipt, count}
  end

  @doc "Delivers the message of the timer that the Store armed for the run's deadline."
  def expire_run(%{scope: scope, generation: generation}) do
    timer = state().scopes[scope].run_timer
    ExUnit.Assertions.assert(is_integer(Process.read_timer(timer)), "the run timer is not armed")
    send(@store, {:expire_run, scope, generation})
  end

  def start_settlement(ref), do: call({:start_settlement, ref})

  @doc "Asks again while the Store has something left to release, as a direct fetch does."
  def await_direct(target, deadline) do
    @store.with_credit(%{crawler_deadline: deadline}, fn _retry? ->
      GenServer.call(@store, {:await_direct, target, deadline}, :infinity)
    end)
  end

  def close_export(opts),
    do: call({:close_export, Crawler.Export.Client.options(Map.new(opts))})

  def release_page(%Crawler.Store.Page{credit: %{return_token: token}}) do
    {result, refs} = GenServer.call(@store, {:release_execution_return, token})

    Enum.each(refs, fn ref ->
      receive do
        {:crawler_resource_abandon, ^ref, _lease} -> :ok
      after
        0 -> :ok
      end
    end)

    result
  end

  def release_page(%Crawler.Store.Page{}), do: :ok

  defp call(request) do
    case Process.get(:crawler_execution_lease) do
      nil -> GenServer.call(@store, request)
      lease -> GenServer.call(@store, {:execution, lease, request})
    end
  end
end

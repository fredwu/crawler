defmodule Crawler.StoreInspection do
  @moduledoc """
  Test-only Store requests that have no production caller.

  They set up scope work counters, settlement turns, direct waiters, export
  closure, and page returns that tests drive without a crawl.
  """

  @store Crawler.Store

  def note_enqueued(scope, generation, queue),
    do: call({:note_enqueued, scope, generation, queue})

  @doc "Whether `queue` still has pending work in the scope's current run."
  def work_pending?(scope, generation, queue),
    do: call({:work_pending?, scope, generation, queue})

  def finish_work(scope, generation, queue \\ nil),
    do: call({:finish_work, scope, generation, queue})

  @doc "The scopes that `queue` still works in, including scopes whose run has ended."
  def queue_scopes(queue) when is_pid(queue), do: call({:queue_scopes, queue})

  def queue_scopes(_queue), do: []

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

  defp state, do: :sys.get_state(@store)

  defp holder_counts(state, kind) do
    for {receipt, %{^kind => count}} <- state.holds.receipts, into: %{}, do: {receipt, count}
  end

  def start_settlement(ref), do: call({:start_settlement, ref})

  def await_direct(target, deadline),
    do: GenServer.call(@store, {:await_direct, target, deadline}, :infinity)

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

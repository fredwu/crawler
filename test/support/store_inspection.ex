defmodule Crawler.StoreInspection do
  @moduledoc """
  Test-only Store requests that have no production caller.

  They set up or read scope work counters, settlement turns, direct waiters,
  export closure, and page returns that tests drive without a crawl.
  """

  @store Crawler.Store

  def try_claim(scope, max_pages, generation \\ nil, queue \\ nil),
    do: call({:try_claim, scope, max_pages, generation, queue})

  def inflight_dec(scope, generation \\ nil, queue \\ nil),
    do: call({:inflight_dec, scope, generation, queue})

  def work_pending?(scope, generation, queue),
    do: call({:work_pending?, scope, generation, queue})

  def note_enqueued(scope, generation, queue),
    do: call({:note_enqueued, scope, generation, queue})

  def finish_work(scope, generation, claimed?, queue \\ nil),
    do: call({:finish_work, scope, generation, claimed?, queue})

  def queue_scopes(queue) when is_pid(queue), do: call({:queue_scopes, queue})
  def queue_scopes(_queue), do: []

  def start_settlement(ref), do: call({:start_settlement, ref})

  def await_direct(target, deadline),
    do: GenServer.call(@store, {:await_direct, target, deadline}, :infinity)

  def close_export(opts),
    do: call({:close_export, @store.export_options(Map.new(opts))})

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

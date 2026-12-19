defmodule Crawler.Store.CreditLedger do
  @moduledoc false

  # Pure state operations for `state.credit` shared by `ResourceManager` and
  # `CreditWaits`. Lives below `ResourceManager` so `ResourceManager` never
  # depends upward on `CreditWaits`, `SourceManager`, or `Server.Shared`.

  alias Crawler.Frontier.Ring
  alias Crawler.Store.Resources

  def outside?(:store, _run), do: false
  def outside?(domain, run), do: domain !== run

  def waits(state, domain) do
    arenas = for {arena, %{run: run}} <- state.credit.waits, not outside?(domain, run), do: arena
    Enum.sort_by(arenas, &state.resources.arenas[&1].order)
  end

  def drop(state, arena) do
    state = state |> leave(arena) |> untry(arena)
    credit = state.credit
    disturbed = MapSet.delete(credit.disturbed, arena)
    %{state | credit: %{credit | asked: Map.delete(credit.asked, arena), disturbed: disturbed}}
  end

  def block(state, arena, reason \\ nil) do
    credit = state.credit
    blocked = if reason, do: Map.put(credit.blocked, arena, reason), else: credit.blocked
    credit = %{credit | blocked: blocked, version: credit.version + 1}
    %{state | resources: Resources.block(state.resources, arena), credit: credit}
  end

  def unblock(state, arena) do
    credit = state.credit
    credit = %{credit | blocked: Map.delete(credit.blocked, arena), version: credit.version + 1}
    %{state | resources: Resources.unblock(state.resources, arena), credit: credit}
  end

  def leave(state, arena) do
    case Map.pop(state.credit.waits, arena) do
      {nil, _} ->
        state

      {wait, waits} ->
        resources = Resources.granted(state.resources, arena)
        capped = cap(state.credit.capped, resources, wait.run, -1)
        credit = %{state.credit | waits: waits, capped: capped, version: state.credit.version + 1}

        Enum.reduce(
          wait.ancestors,
          %{state | resources: resources, credit: credit},
          &unblock(&2, &1)
        )
    end
  end

  def untry(state, arena),
    do: %{state | credit: %{state.credit | tried: Map.delete(state.credit.tried, arena)}}

  def cap(capped, resources, run, change) do
    count = Map.get(capped, run, 0) + change

    cond do
      change > 0 and resources.runs[run].limit >= resources.limit -> capped
      count > 0 -> Map.put(capped, run, count)
      true -> Map.delete(capped, run)
    end
  end

  def close(%{credit: %{turns: turns, yielded: yielded} = credit} = state, arena, run) do
    cond do
      arena in yielded ->
        %{state | credit: %{credit | yielded: MapSet.delete(yielded, arena)}}

      map_size(turns) == 0 ->
        state

      true ->
        widen_turns(state, run)
    end
  end

  def quiet?(state, domain) do
    not (state.source_cache_scheduled? or state.source_cache_refund_scheduled? or
           state.scheduler_scheduled? or state.export_scheduled? or state.retiring_scheduled? or
           state.disposal_scheduled?) and
      MapSet.size(state.draining_holders) == 0 and Ring.size(state.retiring_runs) == 0 and
      Ring.size(state.retiring_queues) == 0 and settled?(state, domain) and
      Enum.all?(state.exports, fn {run, export} ->
        outside?(domain, run) or map_size(export.custody) == 0
      end) and
      Enum.all?(state.scheduler_workers, &claim_waits?(state, domain, &1))
  end

  defp claim_waits?(state, domain, {claim, %{job: %{authority: {scope, generation, _}}} = record}) do
    outside?(domain, {scope, generation}) or is_map_key(record, :blocked) or
      open?(state, state.executions[state.execution_claims[claim]])
  end

  defp open?(state, %{arena: arena}), do: match?(%{open?: true}, state.resources.arenas[arena])
  defp open?(_state, nil), do: false

  defp settled?(state, :store), do: settled?(state, :store, state.resources.tally)

  defp settled?(state, run) do
    case state.resources.runs[run] do
      nil -> true
      record -> settled?(state, run, record.tally)
    end
  end

  defp settled?(state, domain, tally) do
    case tally.pending - tally.open_pending do
      0 -> true
      pending -> pending == undelivered(state, domain)
    end
  end

  defp undelivered(state, domain) do
    grants =
      for arena <- waits(state, domain),
          %{executor: executor} = state.resources.arenas[arena],
          {receipt, holder} <- Resources.given(state.resources, arena, executor),
          not is_map_key(state.resource_relays, receipt) and idle?(holder),
          do: holder

    length(grants)
  end

  defp idle?(pid) do
    case Process.info(pid, [:status, :message_queue_len, :current_function]) do
      [status: :waiting, message_queue_len: 0, current_function: {module, _, _}] -> module != :gen
      _ -> false
    end
  end

  defp widen_turns(state, run) do
    turns =
      for {domain, turn} <- state.credit.turns,
          turn = if(outside?(domain, run), do: turn, else: widen(turn)),
          turn.window < turn.full,
          into: %{},
          do: {domain, turn}

    %{state | credit: %{state.credit | turns: turns}}
  end

  defp widen(turn),
    do: %{
      turn
      | window: turn.window + 1 / turn.window,
        moved: System.monotonic_time(:millisecond)
    }
end

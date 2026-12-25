defmodule Crawler.Store.CssState do
  @moduledoc false

  # Pure CSS job state helpers shared between `Store.ExportRun` and
  # `Store.Server.Css` so `ExportRun` never depends upward on `Server.Css`.

  alias Crawler.Frontier.Ring
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  def put_record(state, {run, _group} = key, record) do
    count = Map.get(state.css_unsettled, run, 0) + active(record) - active(state.css_jobs[key])

    counts =
      if count == 0,
        do: Map.delete(state.css_unsettled, run),
        else: Map.put(state.css_unsettled, run, count)

    jobs =
      if record, do: Map.put(state.css_jobs, key, record), else: Map.delete(state.css_jobs, key)

    %{state | css_jobs: jobs, css_unsettled: counts}
  end

  @doc "Has a runner refresh what is left of one of `groups`, if the Store knows one."
  def refresh(state, run, groups) do
    case Enum.find(groups, &is_map_key(state.css_jobs, {run, &1})) do
      nil ->
        :unknown

      group ->
        record = %{state.css_jobs[{run, group}] | refresh_pending?: true}
        pending = Ring.put(state.css_pending, {run, group})
        send(self(), :css_pending)
        {:ok, %{put_record(state, {run, group}, record) | css_pending: pending}}
    end
  end

  @doc "Why the last revision of one of `groups` was not settled, if it was not."
  def unsettled(state, run, groups) do
    Enum.find_value(groups, fn group ->
      case state.css_jobs[{run, group}] do
        %{outcome: {:error, reason}} when reason != :stale -> reason
        _ -> nil
      end
    end)
  end

  def spend(state, {receipt, lease}, bytes) do
    case Resources.receipt(state.resources, receipt) do
      %{capacity: capacity, actual: nil, lease: ^lease} ->
        left = max(capacity - bytes, 0)

        {_result, state} =
          ResourceManager.transition(
            state,
            Resources.narrow(state.resources, receipt, lease, left)
          )

        state

      _ ->
        state
    end
  end

  defp active(nil), do: 0

  defp active(row) do
    if row.revision === row.settled and not row.refresh_pending? and not row.active_refresh?,
      do: 0,
      else: 1
  end
end

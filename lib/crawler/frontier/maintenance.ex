defmodule Crawler.Frontier.Maintenance do
  @moduledoc false

  alias Crawler.Frontier.Core
  alias Crawler.Frontier.Index
  alias Crawler.Frontier.Ring
  alias Crawler.Job.Outcome

  def seed(state, key, logical, succeeded?) do
    run = Map.get(state.runs, key, Core.new_run())
    previous = run.groups[logical]
    run = if succeeded?, do: seed_succeeded(run, logical), else: run
    state = %{state | runs: Map.put(state.runs, key, run)}

    if succeeded? and match?(%{succeeded?: false}, previous),
      do: Core.refresh_run(state, key),
      else: state
  end

  def count_once(state, key, claim, logical, landing) do
    with %{retired?: false, count: count, groups: groups} = run <- state.runs[key],
         %{^logical => %{counted: {^count, ^claim}} = group} <- groups do
      count_once_landing(state, key, run, groups, logical, group, landing, count)
    else
      _ -> state
    end
  end

  def reset_completed(state, key) do
    case state.runs[key] do
      %{retired?: false} = run ->
        # What was counted before is counted no more.
        run = %{run | completed: 0, count: run.count + 1}
        Core.refresh_run(%{state | runs: Map.put(state.runs, key, run)}, key)

      _ ->
        state
    end
  end

  def reset_completed(state) do
    Enum.reduce(state.runs, state, fn
      {key, %{retired?: false}}, state -> reset_completed(state, key)
      _, state -> state
    end)
  end

  def completed(state, key) do
    case state.runs[key] do
      %{completed: completed} -> completed
      nil -> 0
    end
  end

  def add_completed(state, key, count) when is_integer(count) and count > 0 do
    case Map.get(state.runs, key, Core.new_run()) do
      %{retired?: false} = run ->
        run = %{run | completed: run.completed + count}
        Core.refresh_run(%{state | runs: Map.put(state.runs, key, run)}, key)

      _ ->
        state
    end
  end

  def carry_completed(state, from, to) do
    case completed(state, from) do
      0 -> state
      count -> add_completed(state, to, count)
    end
  end

  def maintain_batch(state, key, batch \\ 64) when is_integer(batch) and batch > 0,
    do: maintain(state, key, batch, 0)

  def settle_batch(state, key, batch \\ 64) when is_integer(batch) and batch > 0,
    do: settle(state, key, batch, [])

  defp seed_succeeded(run, logical) do
    case run.groups[logical] do
      nil ->
        group = %{Core.new_group() | succeeded?: true, target: :counted}
        %{run | groups: Map.put(run.groups, logical, group)}

      %{succeeded?: true} ->
        run

      group ->
        cursor = if not Index.empty?(group.minima), do: group.minima
        group = %{group | succeeded?: true, cursor: cursor}

        %{
          run
          | groups: Map.put(run.groups, logical, group),
            reserved: run.reserved - Core.bool(MapSet.size(group.active) > 0),
            full_groups: Index.delete(run.full_groups, logical),
            group_tasks:
              if(cursor,
                do: Ring.put(run.group_tasks, logical),
                else: Ring.delete(run.group_tasks, logical)
              )
        }
    end
  end

  defp count_once_landing(state, key, run, groups, logical, group, landing, count) do
    case groups[landing] do
      %{counted: {^count, _claim}} ->
        groups = Map.put(groups, logical, %{group | counted: nil})
        run = %{run | groups: groups, completed: max(run.completed - 1, 0)}
        Core.refresh_run(%{state | runs: Map.put(state.runs, key, run)}, key)

      %{succeeded?: false} ->
        seed(state, key, landing, true)

      _ ->
        state
    end
  end

  defp maintain(state, key, remaining, count) do
    case state.runs[key] do
      nil ->
        {:done, count, state}

      run ->
        maintain_run(state, key, run, remaining, count)
    end
  end

  defp maintain_run(state, key, run, remaining, count) do
    cond do
      Ring.size(run.group_tasks) == 0 and is_nil(run.queue_cursor) ->
        {:done, count, state}

      remaining == 0 ->
        {:more, count, state}

      Ring.size(run.group_tasks) > 0 ->
        {:ok, group_key, _} = Ring.take(run.group_tasks)
        queue = Index.first(run.groups[group_key].cursor)
        run = Core.sync_group(run, group_key, queue)
        tasks = Ring.delete(run.group_tasks, group_key)
        tasks = if run.groups[group_key].cursor, do: Ring.put(tasks, group_key), else: tasks
        run = %{run | group_tasks: tasks}
        state = Core.refresh_queue(%{state | runs: Map.put(state.runs, key, run)}, key, queue)
        maintain(state, key, remaining - 1, count + 1)

      true ->
        maintain_queue_cursor(state, key, run, remaining, count)
    end
  end

  defp maintain_queue_cursor(state, key, run, remaining, count) do
    {:ok, queue, cursor} = Ring.take(run.queue_cursor)

    {cursor, again} =
      cond do
        Ring.size(cursor) > 0 -> {cursor, run.queue_again?}
        run.queue_again? -> {run.queue_order, false}
        true -> {nil, false}
      end

    state =
      Core.refresh_queue(
        %{
          state
          | runs: Map.put(state.runs, key, %{run | queue_cursor: cursor, queue_again?: again})
        },
        key,
        queue
      )

    maintain(state, key, remaining - 1, count + 1)
  end

  defp settle(state, key, remaining, ids) do
    run = state.runs[key]
    next = next_settle_target(run)

    cond do
      next == :none ->
        {:done, Enum.reverse(ids), state}

      remaining == 0 ->
        {:more, Enum.reverse(ids), state}

      true ->
        id = settle_target_id(run, next)

        outcome =
          if run.retired?,
            do: run.retired_outcome,
            else: Outcome.limited(:max_pages)

        state = Core.drop_pending(state, key, id, outcome)
        queue = Core.queue(state.jobs[id].job)
        settle(Core.refresh_run(state, key, queue), key, remaining - 1, [id | ids])
    end
  end

  defp next_settle_target(nil), do: :none

  defp next_settle_target(%{retired?: true, pending_order: pending_order}) do
    case Ring.take(pending_order) do
      :empty -> :none
      {:ok, id, _ring} -> {:pending, id}
    end
  end

  defp next_settle_target(run), do: Index.first_full(run.full_groups, run.completed)

  defp settle_target_id(_run, {:pending, id}), do: id

  defp settle_target_id(run, {:ok, group_key}) do
    {:ok, queue} = Index.first_full(run.groups[group_key].minima, run.completed)
    {:ok, id} = Index.first_full(run.dirs[queue].groups[group_key], run.completed)
    id
  end
end

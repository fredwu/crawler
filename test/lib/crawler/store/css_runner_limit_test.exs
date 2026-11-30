defmodule Crawler.Store.CssRunnerLimitTest do
  use ExUnit.Case, async: true

  alias Crawler.Frontier.Ring
  alias Crawler.Store
  alias Crawler.Store.Server.Css
  alias Crawler.Store.State

  test "a run starts at most its workers in CSS runners and resumes parked groups" do
    scope = "css-runner-limit-#{System.unique_integer([:positive])}"
    on_exit(fn -> Store.drop_scope(scope) end)
    run = {scope, Store.generation(scope)}
    test = self()

    settle = fn _opts, group, revision ->
      send(test, {:runner, self(), group})

      receive do
        :finish -> {:ok, revision}
      end
    end

    state = pending_groups(run, [:a, :b, :c], workers: 2, settle: settle)
    {:noreply, state} = Css.info(:css_pending, state)

    started = runners(2)
    assert map_size(state.css_runners) == 2
    assert state.css_runs == %{run => 2}
    assert Ring.size(state.css_blocked[run]) == 1
    refute_received {:runner, _, _}

    {pid, _group} = hd(started)

    {ref, _key} =
      Enum.find(state.css_runners, fn {_ref, key} -> state.css_jobs[key].runner == pid end)

    send(pid, :finish)
    assert_receive {:css_runner_finished, ^pid, _key, _revision, _result} = finished
    {:noreply, state} = Css.info(finished, state)
    state = Css.runner_down(state, ref, pid)
    assert state.css_runs == %{run => 1}
    refute Map.has_key?(state.css_blocked, run)

    {:noreply, state} = Css.info(:css_pending, state)
    assert [{_pid, :c}] = runners(1)
    assert state.css_runs == %{run => 2}

    for {_ref, key} <- state.css_runners, do: send(state.css_jobs[key].runner, :finish)
  end

  defp pending_groups(run, groups, workers: workers, settle: settle) do
    jobs =
      Map.new(groups, fn group ->
        {{run, group},
         %{
           owner: nil,
           revision: make_ref(),
           active_revision: nil,
           committed: nil,
           settled: nil,
           outcome: nil,
           queued?: false,
           runner: nil,
           refresh_pending?: false,
           active_refresh?: false,
           attempts: 0,
           receipt: nil,
           opts: %{scope: elem(run, 0), generation: elem(run, 1), queue: nil, workers: workers}
         }}
      end)

    pending = Enum.reduce(groups, Ring.new(), &Ring.put(&2, {run, &1}))

    %State{
      incarnation: make_ref(),
      ports: %{css_settlement: settle},
      css_jobs: jobs,
      css_pending: pending
    }
  end

  defp runners(count) do
    for _ <- 1..count do
      assert_receive {:runner, pid, group}
      {pid, group}
    end
  end
end

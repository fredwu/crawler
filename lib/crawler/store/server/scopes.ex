defmodule Crawler.Store.Server.Scopes do
  @moduledoc false

  # Scope generations, run binding, page and work counters (read from the
  # Frontier), queue registration, and scope or queue release requests. Owns
  # `scopes` through `Crawler.Store.State`.

  alias Crawler.Store.Authority
  alias Crawler.Store.Server.Jobs
  alias Crawler.Store.Server.Pages
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.State

  def handle({:drop_scope, scope}, _from, state, _lease) do
    state = Authority.sync(State.ensure_scope(Jobs.retire_scope(state, scope), scope))
    {:reply, State.generation(state, scope), state}
  end

  def handle({:dispose_scope, scope, generation, queue}, _from, state, _lease) do
    if generation == :current or
         (not is_nil(generation) and Map.has_key?(state.scopes, scope) and
            State.generation(state, scope) === generation) do
      state = Jobs.retire_scope(state, scope)
      {:reply, :ok, if(queue, do: Jobs.retire_queue(state, queue), else: state)}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:bind_execution_run, opts}, _from, unbound, lease) do
    scope = opts[:scope]
    state = if is_nil(opts[:generation]), do: State.ensure_scope(unbound, scope), else: unbound
    generation = opts[:generation] || State.generation(state, scope)

    if Shared.current_work?(state, lease, scope, generation, opts[:queue]) do
      record = Map.fetch!(state.scopes, scope)

      deadline =
        record.run_deadline || opts[:run_deadline] ||
          Crawler.Deadline.after_ms(opts.run_timeout, :run)

      record = Shared.arm_run_timer(record, scope, generation, deadline)

      runs =
        Map.update(
          state.scope_runs,
          scope,
          Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), {scope, generation}),
          &Crawler.Frontier.Ring.put(&1, {scope, generation})
        )

      state = Authority.sync(%{State.put_scope(state, scope, record) | scope_runs: runs})
      {:reply, Map.merge(opts, %{generation: generation, run_deadline: deadline}), state}
    else
      # Work without a run has no authority that a later check could refuse.
      reply = if opts[:generation], do: opts, else: {:error, :stale}
      {:reply, reply, unbound}
    end
  end

  def handle({:generation, scope}, _from, state, _lease) do
    state = Authority.sync(State.ensure_scope(state, scope))
    {:reply, State.generation(state, scope), state}
  end

  def handle({:ops_inc, scope, generation, queue}, _from, state, lease) do
    state =
      if Shared.current_work?(state, lease, scope, generation, queue),
        do: Shared.count_page(State.ensure_scope(state, scope), scope),
        else: state

    {:reply, :ok, state}
  end

  def handle({:ops_count, scope}, _from, state, _lease) do
    {:reply, State.ops(state, scope), state}
  end

  def handle(:ops_count, _from, state, _lease) do
    {:reply, State.ops_count(state), state}
  end

  def handle(:ops_reset, _from, state, _lease) do
    state = %{state | scheduler: Crawler.Store.Scheduler.reset_completed(state.scheduler)}
    {:reply, :ok, Shared.schedule_frontier(state)}
  end

  def handle({:finish_claim, token, reason}, {worker, _tag}, state, lease) do
    state = Pages.note_claim_limit(state, lease, token, worker, reason)
    {:reply, :ok, Pages.release_claim(state, token, worker)}
  end

  def handle({:inflight_count, scope}, _from, state, _lease) do
    {:reply, Shared.frontier_count(state, scope, :inflight), state}
  end

  def handle({:pending_count, scope}, _from, state, _lease),
    do: {:reply, pending(state, scope), state}

  def handle({:working?, scope}, _from, state, _lease) do
    working? =
      pending(state, scope) > 0 or Shared.frontier_count(state, scope, :inflight) > 0 or
        unsettled?(state, scope)

    {:reply, working?, state}
  end

  def handle({:note_enqueued, scope, generation, queue}, _from, state, _lease) do
    if not is_nil(generation) and State.current?(state, scope, generation) and
         Shared.queue_available?(state, queue) do
      state =
        state
        |> Shared.monitor_queue(queue)
        |> State.note_enqueued(scope, queue)
        |> Authority.sync()

      {:reply, :ok, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:finish_work, scope, generation, queue}, _from, state, lease) do
    if Shared.current_work?(state, lease, scope, generation, queue) do
      state = state |> State.finish_work(scope, queue) |> Pages.settle_scope_work(scope)

      {:reply, :ok, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:work_pending?, scope, generation, queue}, _from, state, lease) do
    pending? =
      Shared.current_work?(state, lease, scope, generation, queue) and
        (State.work_pending?(state, scope, queue) or
           Crawler.Store.ExportRun.automatic_pending?(state, scope) or
           Crawler.Frontier.queue_pending(state.scheduler.frontier, {scope, generation}, queue) >
             0)

    {:reply, pending?, state}
  end

  def handle({:queue_scopes, queue}, _from, state, _lease) do
    {:reply, State.queue_scopes(state, queue), state}
  end

  def handle({:attach_owner, feeder, owner, scope}, _from, state, _lease) do
    state = state |> Shared.monitor_queue(feeder) |> State.attach_owner(feeder, owner, scope)
    {:reply, :ok, state}
  end

  def handle({:release_queue, queue}, _from, state, _lease) do
    {:reply, :ok, Jobs.retire_queue(state, queue)}
  end

  defp pending(state, scope) do
    pending = State.pending(state, scope) + Shared.frontier_count(state, scope, :pending)

    if pending == 0 and Crawler.Store.ExportRun.automatic_pending?(state, scope),
      do: 1,
      else: pending
  end

  # A run that has ended settles no more.
  defp unsettled?(state, scope) do
    case state.scopes[scope] do
      %{outcome: :open} ->
        Map.get(state.css_unsettled, {scope, State.generation(state, scope)}, 0) > 0

      _ ->
        false
    end
  end
end

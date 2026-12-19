defmodule Crawler.Store.State do
  @moduledoc false

  alias Crawler.Store.CookieProof
  alias Crawler.Store.Scope
  alias Crawler.Store.Work

  @enforce_keys [:incarnation]
  defstruct incarnation: nil,
            ports: %{},
            scopes: %{},
            executions: %{},
            exports: %{},
            export_bytes: 0,
            export_monitors: %{},
            export_actors: %{},
            export_waiters: %{},
            export_waiter_leases: %{},
            export_pending: Crawler.Frontier.Ring.new(),
            export_scheduled?: false,
            export_drivers: %{},
            source_caches: %{},
            source_cache_bytes: 0,
            source_cache_due: %{},
            source_cache_looks: %{},
            source_scan: nil,
            source_cache_run_bytes: %{},
            source_cache_run_refunds: %{},
            source_cache_refund_runs: Crawler.Frontier.Ring.new(),
            source_cache_workspace: 0,
            source_cache_order: Crawler.Frontier.Ring.new(),
            source_cache_pending: Crawler.Frontier.Ring.new(),
            source_cache_scheduled?: false,
            source_cache_refund: 0,
            source_cache_refund_scheduled?: false,
            source_cache_releases: Crawler.Frontier.Ring.new(),
            source_cache_workspaces: %{},
            source_cache_leases: %{},
            scheduler: nil,
            resources: nil,
            resource_monitors: %{},
            resource_refs: %{},
            resource_relays: %{},
            draining_holders: MapSet.new(),
            credit: %Crawler.Store.CreditWaits{},
            execution_returns: %{},
            return_producers: %{},
            return_callers: %{},
            return_uses: %{},
            return_owned: MapSet.new(),
            direct_waiters: %{},
            direct_targets: %{},
            direct_owners: %{},
            direct_runs: %{},
            retired_direct_runs: Crawler.Frontier.Ring.new(),
            direct_workers: %{},
            direct_monitors: %{},
            waiting_bytes: 0,
            scheduler_scheduled?: false,
            retiring_runs: Crawler.Frontier.Ring.new(),
            retiring_queues: Crawler.Frontier.Ring.new(),
            retiring_scheduled?: false,
            scheduler_monitors: %{},
            scheduler_workers: %{},
            scope_runs: %{},
            scope_disposals: %{},
            disposal_order: Crawler.Frontier.Ring.new(),
            disposal_scheduled?: false,
            execution_monitors: %{},
            execution_workers: %{},
            execution_runs: %{},
            execution_claims: %{},
            cookie_outcomes: %{},
            cookie_bytes: 0,
            css_jobs: %{},
            css_options: %{},
            css_unsettled: %{},
            css_runners: %{},
            css_runs: %{},
            css_blocked: %{},
            css_run_jobs: %{},
            css_executions: %{},
            css_pending: Crawler.Frontier.Ring.new(),
            owners: %{},
            closing: MapSet.new(),
            monitors: %{},
            claims: nil,
            settlements: nil,
            cookies: %{},
            holds: nil,
            robots: %{},
            robots_monitors: %{},
            robots_receipts: %{},
            robots_timers: %{},
            authority_dirty: MapSet.new(),
            owner_dirty: MapSet.new(),
            queue_scopes: %{}

  @doc """
  Replaces one scope record and marks the scope for the Authority mirror that
  `Crawler.Store.Authority.sync/1` writes. Every write that can change a
  scope's authority or queues goes through here.
  """
  def put_scope(state, scope, record) do
    state
    |> index_queues(scope, Map.get(state.scopes, scope), record)
    |> Map.put(:scopes, Map.put(state.scopes, scope, record))
    |> mark(scope)
  end

  defp delete_scope(state, scope) do
    state
    |> index_queues(scope, Map.get(state.scopes, scope), nil)
    |> Map.put(:scopes, Map.delete(state.scopes, scope))
    |> mark(scope)
  end

  defp index_queues(state, scope, previous, record) do
    before = queues(previous)
    current = queues(record)

    if before == current do
      state
    else
      index =
        Enum.reduce(before -- current, state.queue_scopes, &unindex_queue(&2, &1, scope))

      index =
        Enum.reduce(current -- before, index, fn queue, index ->
          Map.update(index, queue, MapSet.new([scope]), &MapSet.put(&1, scope))
        end)

      %{state | queue_scopes: index}
    end
  end

  defp queues(nil), do: []
  defp queues(record), do: record |> Map.get(:work, %{}) |> Map.keys()

  defp unindex_queue(index, queue, scope) do
    scopes = index |> Map.get(queue, MapSet.new()) |> MapSet.delete(scope)
    if MapSet.size(scopes) == 0, do: Map.delete(index, queue), else: Map.put(index, queue, scopes)
  end

  defp mark(state, scope),
    do: %{state | authority_dirty: MapSet.put(state.authority_dirty, scope)}

  def register_queue(state, scope, queue), do: update_work(state, scope, queue, & &1)

  def generation(state, scope), do: {state.incarnation, scope, get_scope(state, scope).revision}

  def ensure_scope(state, scope), do: update_scope(state, scope, & &1)

  def current?(_state, _scope, nil), do: true

  def current?(state, scope, generation),
    do: generation(state, scope) === generation and get_scope(state, scope).outcome == :open

  def queue_active?(_state, _scope, nil), do: true
  def queue_active?(state, scope, queue), do: Map.has_key?(get_scope(state, scope).work, queue)

  @doc "The scope's completed-page count, read from its current Frontier run."
  def ops(state, scope) do
    if Map.has_key?(state.scopes, scope),
      do: Crawler.Frontier.completed(state.scheduler.frontier, {scope, generation(state, scope)}),
      else: 0
  end

  def ops_count(state),
    do: Enum.reduce(Map.keys(state.scopes), 0, &(&2 + ops(state, &1)))

  def pending(state, scope) do
    state
    |> get_scope(scope)
    |> Map.fetch!(:work)
    |> Map.values()
    |> Enum.reduce(0, &(&2 + &1.pending))
  end

  defp increment_pending(state, scope, queue),
    do: update_work(state, scope, queue, &%{&1 | pending: &1.pending + 1})

  defp decrement_pending(state, scope, queue),
    do: update_work(state, scope, queue, &%{&1 | pending: max(&1.pending - 1, 0)})

  def work_pending?(state, scope, queue),
    do: Map.get(get_scope(state, scope).work, queue, %Work{}).pending > 0

  def note_enqueued(state, scope, queue), do: increment_pending(state, scope, queue)

  def finish_work(state, scope, queue), do: decrement_pending(state, scope, queue)

  def track_page(state, {_, scope} = key, queue) do
    update_work(state, scope, queue, &%{&1 | pages: MapSet.put(&1.pages, key)})
  end

  def owns_page?(state, {_, scope} = key, queue) do
    work = Map.get(get_scope(state, scope).work, queue, %Work{})
    MapSet.member?(work.pages, key)
  end

  def page_owner(state, {_, scope} = key) do
    Enum.find_value(get_scope(state, scope).work, fn {queue, work} ->
      if MapSet.member?(work.pages, key), do: {:owned, queue}
    end)
  end

  def forget_page(state, {_, scope} = key) do
    update_scope(state, scope, fn scope ->
      work =
        Map.new(scope.work, fn {queue, work} ->
          {queue, %{work | pages: MapSet.delete(work.pages, key)}}
        end)

      %{scope | work: work}
    end)
  end

  def take_idle_pages(state, name) do
    scope = get_scope(state, name)
    run = {name, generation(state, name)}

    {work, pages} =
      Enum.reduce(scope.work, {%{}, MapSet.new()}, &take_idle_queue(state, run, &1, &2))

    {pages, put_scope(state, name, %{scope | work: work})}
  end

  defp take_idle_queue(
         state,
         run,
         {queue, %Work{pending: 0} = work},
         {queues, pages}
       )
       when is_pid(queue) or is_nil(queue) do
    if Crawler.Frontier.queue_pending(state.scheduler.frontier, run, queue) == 0 do
      {Map.put(queues, queue, %{work | pages: MapSet.new()}), MapSet.union(pages, work.pages)}
    else
      {Map.put(queues, queue, work), pages}
    end
  end

  defp take_idle_queue(_state, _run, {queue, work}, {queues, pages}),
    do: {Map.put(queues, queue, work), pages}

  def drop_scope(state, scope) do
    {waiters, state} = clear_scope_caches(state, scope)
    {waiters, delete_scope(state, scope)}
  end

  def clear_scope_caches(state, scope) do
    entries = state.robots |> Map.get(scope, %{}) |> Map.values()
    waiters = Enum.flat_map(entries, &loading_waiters/1)

    {waiters,
     %{
       state
       | robots_monitors: Map.drop(state.robots_monitors, Enum.flat_map(entries, &monitor/1)),
         cookies: Map.delete(state.cookies, scope),
         robots: Map.delete(state.robots, scope),
         cookie_outcomes: Map.delete(state.cookie_outcomes, scope),
         cookie_bytes:
           state.cookie_bytes - Crawler.Cookies.Jar.retained_cost(state.cookies[scope])
     }}
  end

  def cookie_header(state, scope, url, generation, context) do
    case CookieProof.snapshot(state, scope, url, generation, context, :unbound) do
      {{:ok, header, _}, state} -> {header, state}
      _ -> {nil, state}
    end
  end

  def claim_robots(state, scope, origin, from, pid, queue, user_agent) do
    case robot(state, scope, origin) do
      {:ready, rules} ->
        {{:reply, {:ready, rules}}, state}

      {:ready, rules, expires_at} ->
        if Crawler.Deadline.now() < expires_at,
          do: {{:reply, {:ready, rules}}, state},
          else: own_robots(state, scope, origin, pid, queue)

      {:loading, ref, owner, owner_queue, waiters} ->
        entry = {:loading, ref, owner, owner_queue, [{from, queue, user_agent} | waiters]}
        {{:noreply, :wait}, put_robot(state, scope, origin, entry)}

      nil ->
        own_robots(state, scope, origin, pid, queue)
    end
  end

  defp own_robots(state, scope, origin, pid, queue) do
    ref = Process.monitor(pid)
    {{:reply, :owner}, put_robot(state, scope, origin, {:loading, ref, pid, queue, []})}
  end

  def finish_robots(state, scope, origin, rules, pid, queue) do
    case robot(state, scope, origin) do
      {:loading, ref, ^pid, ^queue, waiters} ->
        Process.demonitor(ref, [:flush])
        {waiters, put_robot(state, scope, origin, {:ready, rules})}

      _ ->
        {[], state}
    end
  end

  def cache_robots_failure(state, scope, origin, rules, pid, queue, ttl) do
    case robot(state, scope, origin) do
      {:loading, ref, ^pid, ^queue, waiters} ->
        Process.demonitor(ref, [:flush])
        entry = {:ready, rules, Crawler.Deadline.now() + ttl}
        {waiters, put_robot(state, scope, origin, entry)}

      _ ->
        {[], state}
    end
  end

  def forget_robots(state, scope, origin, pid, queue) do
    case robot(state, scope, origin) do
      {:loading, ref, ^pid, ^queue, waiters} ->
        Process.demonitor(ref, [:flush])
        {waiters, delete_robot(state, scope, origin)}

      _ ->
        {[], state}
    end
  end

  def forget_robots_owner(state, scope, pid, queue) do
    Enum.reduce(Map.get(state.robots, scope, %{}), {[], state}, fn
      {origin, {:loading, _ref, ^pid, ^queue, _waiters}}, {replies, state} ->
        {waiters, state} = forget_robots(state, scope, origin, pid, queue)
        {waiters ++ replies, state}

      _, result ->
        result
    end)
  end

  @doc "Retires `queue` from the robots entries of `scopes`, the scopes it worked in."
  def retire_robots_queue(state, queue, scopes) do
    Enum.reduce(scopes, {[], state}, fn scope, acc ->
      state.robots
      |> Map.get(scope, %{})
      |> Enum.reduce(acc, &retire_robot_queue(&1, &2, scope, queue))
    end)
  end

  def robots_down(state, ref) do
    with {scope, origin} <- state.robots_monitors[ref],
         {:loading, ^ref, _pid, _queue, waiters} <- robot(state, scope, origin) do
      {waiters, delete_robot(state, scope, origin)}
    else
      _ -> {[], state}
    end
  end

  @doc "Removes one cached origin, and the scope's map when it becomes empty."
  def forget_robot(state, scope, origin), do: delete_robot(state, scope, origin)

  defp monitor({:loading, ref, _pid, _queue, _waiters}), do: [ref]
  defp monitor(_entry), do: []

  defp retire_robot_queue(
         {origin, {:loading, ref, _pid, queue, waiters}},
         {replies, state},
         scope,
         queue
       ) do
    Process.demonitor(ref, [:flush])
    {waiters ++ replies, delete_robot(state, scope, origin)}
  end

  defp retire_robot_queue(
         {origin, {:loading, ref, pid, owner_queue, waiters}},
         {replies, state},
         scope,
         queue
       ) do
    {retired, kept} =
      Enum.split_with(waiters, fn {_from, waiting_queue, _agent} -> waiting_queue == queue end)

    {retired ++ replies, put_robot(state, scope, origin, {:loading, ref, pid, owner_queue, kept})}
  end

  defp retire_robot_queue(_entry, acc, _scope, _queue), do: acc

  defp loading_waiters({:loading, ref, _pid, _queue, waiters}) do
    Process.demonitor(ref, [:flush])
    waiters
  end

  defp loading_waiters(_entry), do: []

  defp robot(state, scope, origin), do: get_in(state.robots, [scope, origin])

  defp put_robot(state, scope, origin, entry) do
    origins = Map.get(state.robots, scope, %{})
    monitors = Map.drop(state.robots_monitors, monitor(origins[origin]))
    monitors = Enum.reduce(monitor(entry), monitors, &Map.put(&2, &1, {scope, origin}))

    %{
      state
      | robots: Map.put(state.robots, scope, Map.put(origins, origin, entry)),
        robots_monitors: monitors
    }
  end

  defp delete_robot(state, scope, origin) do
    origins = Map.get(state.robots, scope, %{})
    remaining = Map.delete(origins, origin)

    robots =
      if map_size(remaining) == 0,
        do: Map.delete(state.robots, scope),
        else: Map.put(state.robots, scope, remaining)

    %{
      state
      | robots: robots,
        robots_monitors: Map.drop(state.robots_monitors, monitor(origins[origin]))
    }
  end

  def attach_owner(state, feeder, owner, scope) do
    %{
      state
      | owners: Map.put(state.owners, feeder, %{owner: owner, scope: scope}),
        owner_dirty: MapSet.put(state.owner_dirty, feeder)
    }
  end

  def queue_scopes(state, queue),
    do: state.queue_scopes |> Map.get(queue, MapSet.new()) |> MapSet.to_list()

  def release_queue(state, queue) do
    {pages, state} =
      state
      |> queue_scopes(queue)
      |> Enum.reduce({MapSet.new(), state}, fn name, {pages, state} ->
        previous = generation(state, name)
        {scope, removed} = release_scope_queue(state.scopes[name], queue)

        state =
          if scope.work == %{} and ops(state, name) == 0,
            do: delete_scope(state, name),
            else: state |> put_scope(name, scope) |> carry_ops(name, previous)

        {MapSet.union(pages, removed), state}
      end)

    state = %{
      state
      | owners: Map.delete(state.owners, queue),
        owner_dirty: MapSet.put(state.owner_dirty, queue),
        closing: MapSet.put(state.closing, queue)
    }

    {pages, state}
  end

  # A rotated generation keeps the scope's completed-page count.
  defp carry_ops(state, name, previous) do
    case generation(state, name) do
      ^previous ->
        state

      current ->
        frontier =
          Crawler.Frontier.carry_completed(
            state.scheduler.frontier,
            {name, previous},
            {name, current}
          )

        %{state | scheduler: %{state.scheduler | frontier: frontier}}
    end
  end

  defp release_scope_queue(scope, queue) do
    case Map.pop(scope.work, queue) do
      {nil, _work} ->
        {scope, MapSet.new()}

      {removed, work} ->
        revision = if map_size(work) == 0, do: make_ref(), else: scope.revision
        timer = if map_size(work) == 0, do: nil, else: scope.run_timer
        {%{scope | work: work, revision: revision, run_timer: timer}, removed.pages}
    end
  end

  defp get_scope(state, scope), do: Map.get(state.scopes, scope, %Scope{})

  defp update_scope(state, scope, fun),
    do: put_scope(state, scope, fun.(Map.get_lazy(state.scopes, scope, &Scope.new/0)))

  defp update_work(state, scope, queue, fun) do
    update_scope(state, scope, fn scope ->
      work = fun.(Map.get(scope.work, queue, %Work{}))
      %{scope | work: Map.put(scope.work, queue, work)}
    end)
  end
end

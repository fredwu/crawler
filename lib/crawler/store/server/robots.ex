defmodule Crawler.Store.Server.Robots do
  @moduledoc false

  # Cached robots rules per scope and origin: one loading owner, its waiters,
  # funded readers, and retirement. Owns `robots`, `robots_monitors`, and
  # `robots_receipts`.

  alias Crawler.Robots.Rules
  alias Crawler.Store.Authority
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.State

  # The longest time that a BEAM timer accepts.
  @max_timer 4_294_967_295

  def handle({:claim_robots, scope, origin, generation, queue, user_agent}, from, state, lease) do
    {pid, _tag} = from

    if Shared.current_work?(state, lease, scope, generation, queue) and not is_nil(generation) do
      case State.claim_robots(state, scope, origin, from, pid, queue, user_agent) do
        {{:reply, {:ready, rules}}, state} ->
          reply_robots_reader(state, scope, origin, pid, Rules.agent_rules(rules, user_agent))

        # The owner replaces whatever was kept for the origin, such as an
        # expired failure.
        {{:reply, :owner}, state} ->
          {:reply, :owner, drop_receipt(state, {scope, generation}, origin)}

        {{:noreply, :wait}, state} ->
          {:noreply, wait_for_owner(state, pid, get_in(state.robots, [scope, origin]))}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:finish_robots, scope, origin, rules, generation, queue, context},
        {pid, _tag},
        state,
        lease
      ) do
    receipt = context[:robots_receipt]

    funded? =
      if lease,
        do: is_reference(receipt) and Authority.resource_current?(receipt, lease, self()),
        else: true

    if Shared.current_work?(state, lease, scope, generation, queue) and not is_nil(generation) and
         funded? do
      owner? = match?({:loading, _, ^pid, ^queue, _}, get_in(state.robots, [scope, origin]))

      if owner? do
        finish_owned_robots(state, scope, origin, rules, pid, queue, receipt)
      else
        {:reply, {:error, :stale}, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:cache_robots_failure, scope, origin, rules, generation, queue,
         %{ttl: ttl, receipt: receipt}},
        {pid, _tag},
        state,
        lease
      ) do
    if Shared.current_work?(state, lease, scope, generation, queue) and not is_nil(generation) and
         Authority.resource_current?(receipt, lease, self()) and
         match?({:loading, _, ^pid, ^queue, _}, get_in(state.robots, [scope, origin])) do
      {waiters, state} =
        State.cache_robots_failure(state, scope, origin, rules, pid, queue, ttl)

      state = keep_receipt(state, scope, origin, receipt)
      state = await_expiry(state, {scope, generation}, origin, receipt, ttl)
      reply_robots(waiters, {:ready, rules})
      {:reply, :ok, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:forget_robots, scope, origin, rules, generation, queue},
        {pid, _tag},
        state,
        lease
      ) do
    if Shared.current_work?(state, lease, scope, generation, queue) and not is_nil(generation) do
      {waiters, state} = State.forget_robots(state, scope, origin, pid, queue)

      reply_robots(waiters, robots_reply(rules))
      {:reply, :ok, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  # A kept failure ends with its time, not with the next request for its origin.
  # A receipt that is no longer the origin's was replaced or retired.
  def info({:expire_robots, {scope, _generation} = run, origin, receipt}, state) do
    case state.robots_receipts do
      %{^run => %{^origin => ^receipt}} ->
        {:noreply, expire(state, run, origin, receipt, get_in(state.robots, [scope, origin]))}

      _ ->
        {:noreply, state}
    end
  end

  # An owner without an execution does not wait for credit that others hold.
  defp wait_for_owner(state, pid, {:loading, _ref, owner, _queue, _waiters}) do
    if Map.has_key?(state.execution_workers, owner),
      do: ResourceManager.blocked(state, pid, true),
      else: state
  end

  defp expire(state, {scope, generation} = run, origin, receipt, entry) do
    current? = State.generation(state, scope) === generation
    now = Crawler.Deadline.now()

    case entry do
      {:ready, _rules, expires_at} when current? and expires_at > now ->
        await_expiry(state, run, origin, receipt, expires_at - now)

      {:ready, _rules, _expires_at} when current? ->
        state |> drop_receipt(run, origin) |> State.forget_robot(scope, origin)

      _ ->
        drop_receipt(state, run, origin)
    end
  end

  # A timer cannot wait for every time that an option can name, so a long one
  # waits again when it fires.
  defp await_expiry(state, run, origin, receipt, time) do
    message = {:expire_robots, run, origin, receipt}
    timer = Process.send_after(self(), message, min(time, @max_timer))
    %{state | robots_timers: Map.put(state.robots_timers, receipt, timer)}
  end

  defp cancel_expiry(state, receipt) do
    {timer, timers} = Map.pop(state.robots_timers, receipt)
    if timer, do: Process.cancel_timer(timer)
    %{state | robots_timers: timers}
  end

  def retire_robots_receipt(state, {scope, generation} = run) do
    if Map.has_key?(state.scopes, scope) and State.current?(state, scope, generation) do
      {false, state}
    else
      take_retired_robots_receipt(state, run)
    end
  end

  defp take_retired_robots_receipt(state, run) do
    origins = Map.get(state.robots_receipts, run, %{})

    case :maps.next(:maps.iterator(origins)) do
      :none ->
        {false, state}

      {origin, receipt, _iterator} ->
        origins = Map.delete(origins, origin)

        index =
          if map_size(origins) == 0,
            do: Map.delete(state.robots_receipts, run),
            else: Map.put(state.robots_receipts, run, origins)

        state = retire_robots_cache(%{state | robots_receipts: index}, run, origin)
        state = cancel_expiry(state, receipt)
        {map_size(origins) > 0, ResourceManager.unhold(state, receipt, :robots)}
    end
  end

  defp retire_robots_cache(state, {scope, generation}, origin) do
    if Map.has_key?(state.scopes, scope) and State.generation(state, scope) === generation and
         state.scopes[scope].outcome != :open do
      State.forget_robot(state, scope, origin)
    else
      state
    end
  end

  defp fund_robots_reader(state, scope, origin, worker) do
    lease = state.execution_workers[worker]
    receipt = get_in(state.robots_receipts, [{scope, State.generation(state, scope)}, origin])

    case {state.executions[lease], Resources.receipt(state.resources, receipt)} do
      {%{arena: arena}, %{holders: holders}} ->
        if Map.has_key?(holders, worker) do
          {:ok, state}
        else
          retain_robots_reader(state, receipt, arena, lease, worker)
        end

      _ ->
        {:ok, state}
    end
  end

  # The attempt of the owner ended, not the attempts of those that wait for it.
  defp robots_reply({:error, {:deadline, :attempt}}), do: :retry

  defp robots_reply({:error, reason} = error) do
    if Crawler.Store.RunStatus.limit_reason(reason),
      do: error,
      else: {:ready, Rules.disallow_all()}
  end

  defp robots_reply(rules), do: {:ready, rules}

  def fail_owned_robots(state, lease, {:error, reason} = result) do
    with reason when not is_nil(reason) <- Crawler.Store.RunStatus.limit_reason(reason),
         %{worker: worker, opts: opts} <- state.executions[lease],
         %{revision: _} <- state.scopes[opts.scope],
         true <- State.generation(state, opts.scope) === opts.generation,
         true <- Map.has_key?(state.scopes[opts.scope].work, opts.queue) do
      {waiters, state} = State.forget_robots_owner(state, opts.scope, worker, opts.queue)
      reply_robots(waiters, robots_reply(result))
      state
    else
      _ -> state
    end
  end

  def reply_robots(waiters, reply) do
    Enum.each(waiters, fn {from, _queue, user_agent} ->
      unblock(from)
      GenServer.reply(from, agent_reply(reply, user_agent))
    end)
  end

  defp unblock({worker, _tag}), do: send(self(), {:credit_unblocked, worker})

  defp agent_reply({:ready, rules}, user_agent),
    do: {:ready, Rules.agent_rules(rules, user_agent)}

  defp agent_reply(reply, _user_agent), do: reply

  defp reply_robots_reader(state, scope, origin, pid, rules) do
    {reply, state} = fund_robots_reader(state, scope, origin, pid)
    {:reply, if(reply == :ok, do: {:ready, rules}, else: reply), state}
  end

  defp finish_owned_robots(state, scope, origin, rules, pid, queue, receipt) do
    {waiters, state} = State.finish_robots(state, scope, origin, rules, pid, queue)
    state = if receipt, do: keep_receipt(state, scope, origin, receipt), else: state

    state =
      Enum.reduce(waiters, state, fn {from, _queue, user_agent}, state ->
        {worker, _} = from
        {reply, state} = fund_robots_reader(state, scope, origin, worker)
        ready = {:ready, Rules.agent_rules(rules, user_agent)}
        unblock(from)
        GenServer.reply(from, if(reply == :ok, do: ready, else: reply))
        state
      end)

    {:reply, :ok, state}
  end

  defp keep_receipt(state, scope, origin, receipt) do
    run = {scope, State.generation(state, scope)}

    {_, state} =
      ResourceManager.transition(state, Resources.adopt(state.resources, receipt, self()))

    robots =
      Map.update(state.robots_receipts, run, %{origin => receipt}, &Map.put(&1, origin, receipt))

    ResourceManager.hold(%{state | robots_receipts: robots}, receipt, :robots, scope)
  end

  defp drop_receipt(state, run, origin) do
    case state.robots_receipts do
      %{^run => %{^origin => receipt} = origins} ->
        index =
          if map_size(origins) == 1,
            do: Map.delete(state.robots_receipts, run),
            else: Map.put(state.robots_receipts, run, Map.delete(origins, origin))

        state = cancel_expiry(%{state | robots_receipts: index}, receipt)
        ResourceManager.unhold(state, receipt, :robots)

      _ ->
        state
    end
  end

  defp retain_robots_reader(state, receipt, arena, lease, worker) do
    {reply, state} =
      ResourceManager.transition(
        state,
        Resources.retain_from(
          ResourceManager.ledger(state),
          receipt,
          arena,
          lease,
          self(),
          worker
        )
      )

    if reply == :ok do
      ResourceManager.transition(state, Resources.adopt(state.resources, receipt, worker))
    else
      {ResourceManager.credit_reply(state, reply, lease), state}
    end
  end
end

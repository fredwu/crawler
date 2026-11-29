defmodule Crawler.Store.Server.Grants do
  @moduledoc false

  # Single resource requests outside batches: reserve, commit, retain,
  # release, and deliver, with their relay and settlement messages. Owns
  # `resource_relays`.

  alias Crawler.Store.Authority
  alias Crawler.Store.Funding
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Server.Shared

  import Crawler.Store.ResourceOps, only: [is_size: 1]

  def handle({:reserve_resource, _lease, _kind, bytes, _holder}, _from, state, _execution)
      when not is_size(bytes),
      do: {:reply, {:error, :invalid_size}, state}

  def handle(
        {:reserve_resource_up_to, _opts, _kind, maximum, _holder},
        _from,
        state,
        _execution
      )
      when not is_size(maximum),
      do: {:reply, {:error, :invalid_size}, state}

  def handle({command, _lease, _receipt, bytes}, _from, state, _execution)
      when command in [:extend_resource, :narrow_resource, :commit_resource] and
             not is_size(bytes),
      do: {:reply, {:error, :invalid_size}, state}

  def handle({:commit_response_resource, _lease, _receipt, bytes, copy}, _from, state, _execution)
      when not is_size(bytes) or not is_size(copy),
      do: {:reply, {:error, :invalid_size}, state}

  def handle({:resource_funding, opts, credit, holder}, {worker, _}, state, execution) do
    lease = opts[:execution_lease]

    if Authority.execution_current?(lease, worker) and
         Shared.current_work?(state, execution, opts[:scope], opts[:generation], opts[:queue]) do
      {:reply, Funding.validate(state.resources, credit, lease, holder), state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:reserve_resource, lease, kind, bytes, holder}, {worker, _}, state, _execution) do
    with true <- Shared.resource_execution_current?(state, lease, worker),
         %{arena: arena} <- state.executions[lease],
         true <- is_pid(holder) and Process.alive?(holder) do
      {reply, state} =
        ResourceManager.transition(
          state,
          Resources.reserve(ResourceManager.ledger(state), arena, lease, kind, bytes, holder)
        )

      {:reply, ResourceManager.credit_reply(state, reply, lease), state}
    else
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:reserve_resource_up_to, opts, kind, maximum, holder},
        {worker, _},
        state,
        execution
      ) do
    lease = opts[:execution_lease]

    with true <- Shared.resource_execution_current?(state, lease, worker),
         %{arena: arena} <- state.executions[lease],
         true <-
           Shared.current_work?(state, execution, opts[:scope], opts[:generation], opts[:queue]) do
      {reply, state} =
        ResourceManager.transition(
          state,
          Resources.reserve_up_to(
            ResourceManager.ledger(state),
            arena,
            lease,
            kind,
            maximum,
            holder
          )
        )

      {:reply, ResourceManager.credit_reply(state, reply, lease), state}
    else
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:press_credit, lease}, {worker, _}, state, _execution) do
    with true <- Shared.resource_execution_current?(state, lease, worker),
         %{arena: arena} <- state.executions[lease] do
      state = %{state | resources: Resources.press(state.resources, arena)}
      {reply, state} = ResourceManager.credit_stall(state, lease)
      {:reply, reply, state}
    else
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:credit_blocked, blocked?}, {worker, _}, state, _execution),
    do: {:reply, :ok, ResourceManager.blocked(state, worker, blocked?)}

  def handle({:credit_granted, lease}, {worker, _}, state, _execution) do
    case state.executions[lease] do
      %{worker: ^worker, arena: arena} ->
        {:reply, :ok, %{state | resources: Resources.granted(state.resources, arena)}}

      _ ->
        {:reply, {:error, :stale}, state}
    end
  end

  def handle({:extend_resource, lease, receipt, capacity}, {worker, _}, state, _execution) do
    if Shared.resource_execution_current?(state, lease, worker) do
      {reply, state} =
        ResourceManager.transition(
          state,
          Resources.extend(ResourceManager.ledger(state), receipt, lease, capacity)
        )

      {:reply, ResourceManager.credit_reply(state, reply, lease), state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:narrow_resource, lease, receipt, capacity}, {worker, _}, state, _execution) do
    if Shared.resource_execution_current?(state, lease, worker) do
      {reply, state} =
        ResourceManager.transition(
          state,
          Resources.narrow(state.resources, receipt, lease, capacity)
        )

      {:reply, reply, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:commit_resource, lease, receipt, bytes}, {worker, _}, state, _execution) do
    if Shared.resource_execution_current?(state, lease, worker) do
      {reply, state} =
        ResourceManager.transition(
          state,
          Resources.commit(state.resources, receipt, lease, bytes)
        )

      {:reply, reply, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:commit_response_resource, lease, receipt, bytes, copy_bytes},
        {worker, _},
        state,
        _execution
      ) do
    if Shared.resource_execution_current?(state, lease, worker) do
      {reply, state} =
        ResourceManager.transition(
          state,
          Resources.commit_response(state.resources, receipt, lease, bytes, copy_bytes)
        )

      {:reply, reply, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:retain_resource, lease, receipt, holder}, {worker, _}, state, _execution) do
    with true <- Shared.resource_execution_current?(state, lease, worker),
         %{arena: arena} <- state.executions[lease],
         %{run: run} <- Resources.receipt(state.resources, receipt),
         %{opts: %{scope: scope, generation: generation}} <- state.executions[lease],
         true <- run === {scope, generation} do
      {reply, state} =
        ResourceManager.transition(
          state,
          Resources.retain_from(
            ResourceManager.ledger(state),
            receipt,
            arena,
            lease,
            worker,
            holder
          )
        )

      {:reply, ResourceManager.credit_reply(state, reply, lease), state}
    else
      _ -> {:reply, {:error, :stale}, state}
    end
  end

  def handle({:release_resource, receipt, lease, holder}, {worker, _}, state, _execution) do
    if worker == holder or Authority.resource_current?(receipt, lease, worker) do
      {reply, state} =
        ResourceManager.transition(state, Resources.release(state.resources, receipt, holder))

      {:reply, reply, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:deliver_resource, receipt, lease, holder, payload},
        {worker, _},
        state,
        _execution
      ) do
    ref = make_ref()
    reply = Shared.relay_resource(receipt, lease, worker, holder, payload, worker, ref)

    state =
      if reply == :ok,
        do: %{state | resource_relays: Map.put(state.resource_relays, receipt, holder)},
        else: state

    {:reply, if(reply == :ok, do: {:ok, ref}, else: reply), state}
  end

  def info({:credit_unblocked, worker}, state),
    do: {:noreply, ResourceManager.blocked(state, worker, false)}

  def info({:crawler_resource_abandon, receipt, _lease}, state) do
    if Map.has_key?(state.resource_relays, receipt) do
      {:noreply, state}
    else
      {_, state} =
        ResourceManager.transition(
          state,
          Resources.settle(state.resources, receipt, self(), :released)
        )

      {:noreply, state}
    end
  end

  def info({:resource_delivery_consumed, receipt, holder}, state) do
    if state.resource_relays[receipt] == holder do
      state = %{state | resource_relays: Map.delete(state.resource_relays, receipt)}

      Shared.reply_consumed_resource(state, receipt)
    else
      {:noreply, state}
    end
  end

  def info({:crawler_resource_adopted, receipt, holder}, state) do
    {_, state} =
      ResourceManager.transition(state, Resources.adopt(state.resources, receipt, holder))

    {:noreply, state}
  end

  def info({:crawler_resource_settled, receipt, holder, result}, state)
      when result in [:retained, :released] do
    {_, state} =
      ResourceManager.transition(
        state,
        Resources.settle(state.resources, receipt, holder, result)
      )

    {:noreply, state}
  end

  def info({:release_resource_holder, pid}, state),
    do: {:noreply, ResourceManager.holder_down(state, pid)}
end

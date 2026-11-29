defmodule Crawler.Store.ResourceManager do
  @moduledoc false

  alias Crawler.Frontier
  alias Crawler.Store.Authority
  alias Crawler.Store.DB
  alias Crawler.Store.Holds
  alias Crawler.Store.Page
  alias Crawler.Store.Resources
  alias Crawler.Store.State

  # How long a stalled ledger must stay the same, in milliseconds, and how long
  # when an earlier stall has just ended and left this one.
  @stall 250
  @next_stall 100
  @stall_memory 1_000

  @doc """
  The most one execution may hold: its arena's cap. An execution starts with no
  credit and draws it as its reservations need it.
  """
  def envelope(opts), do: max(2 * opts.max_body, opts.max_body + opts.max_analysis_bytes) + 65_536

  @doc "The most that funding one body, with the copy that flattens it, may take."
  def body_envelope(opts), do: 2 * opts.max_body + 65_536

  @doc """
  Turns a reservation that current credit cannot pay into `{:error, :credit_busy}`
  while other work holds credit that it will release, so the caller can wait.
  """
  def credit_reply(state, reply, lease \\ nil)

  def credit_reply(state, {:error, {:limit, :max_retained_bytes}} = reply, lease),
    do: if(credit_waits?(state, lease), do: {:error, :credit_busy}, else: reply)

  def credit_reply(_state, reply, _lease), do: reply

  @doc """
  Like `credit_reply/3`, for a requester that holds no arena: every open arena
  holds credit that it will release.
  """
  def unheld_credit_reply(state, {:error, {:limit, :max_retained_bytes}} = reply),
    do: if(releasable?(state), do: {:error, :credit_busy}, else: reply)

  def unheld_credit_reply(_state, reply), do: reply

  @doc """
  Answers a growth that the ledger refused, as a request that reports every
  shortfall as the retained limit: `{:error, :credit_busy}` while other work
  holds the credit that it needs, and `{:error, {:limit, :max_retained_bytes}}`
  when the budget or the requester's own cap cannot pay it.
  """
  def shortfall_reply(state, error, lease \\ nil)

  def shortfall_reply(state, {:error, {:limit, :max_retained_bytes}} = error, lease),
    do: credit_reply(state, error, lease)

  def shortfall_reply(_state, {:error, {:limit, key}}, _lease)
      when key in [:arena_capacity, :receipt_capacity],
      do: {:error, {:limit, :max_retained_bytes}}

  def shortfall_reply(_state, error, _lease), do: error

  @doc """
  Whether other work holds credit that it will release. When the execution
  holding `lease` is limited by its own run's cap and is that run's only open
  arena, nothing it can wait for frees that cap.
  """
  def credit_waits?(state, lease \\ nil) do
    (state.resources.open_arenas > 1 or settling?(state.resources.tally) or
       MapSet.size(state.draining_holders) > 0 or
       Crawler.Frontier.Ring.size(state.retiring_runs) > 0) and
      not alone_at_run_cap?(state, lease)
  end

  # Grants that a process other than the Store can settle.
  defp settling?(tally), do: tally.pending > tally.open_pending

  @doc """
  Marks the execution of `worker` while it waits for the result of other work, so
  that a stall which holds both is noticed, or ends the mark.
  """
  def blocked(state, worker, blocked?) do
    with lease when not is_nil(lease) <- state.execution_workers[worker],
         %{arena: arena} <- state.executions[lease] do
      change = if blocked?, do: &Resources.block/2, else: &Resources.unblock/2
      %{state | resources: change.(state.resources, arena)}
    else
      _ -> state
    end
  end

  @doc """
  Answers an execution that keeps waiting for credit. When nothing that it waits
  for can progress, it fails with the limit, and its release lets the others go
  on. It must see the same ledger for a while: a wait can have ended without its
  arena having grown, and a process that has ended its work can still be about to
  release what it holds.
  """
  def credit_stall(state, lease) do
    %{arena: arena} = state.executions[lease]
    ledger = ledger(state)

    cond do
      Resources.gives_way?(ledger, arena) ->
        {{:error, {:limit, :max_retained_bytes}}, state}

      Crawler.Frontier.Ring.size(state.retiring_runs) == 0 and Resources.stalled?(ledger, arena) ->
        mark_stall(state, ledger, arena)

      true ->
        {:ok, %{state | resources: Resources.unmark(state.resources, arena)}}
    end
  end

  defp mark_stall(state, ledger, arena) do
    external = %{
      global: ledger.budget.global,
      run: ledger.budget.run.(ledger.arenas[arena].run)
    }

    now = System.monotonic_time(:millisecond)
    {time, ledger} = Resources.mark(ledger, arena, external, now)

    if time >= patience(state, now) do
      ledger = Resources.give_way(ledger, arena)

      reply =
        if Resources.gives_way?(ledger, arena),
          do: {:error, {:limit, :max_retained_bytes}},
          else: :ok

      {reply, %{state | resources: %{ledger | budget: nil}, stalled_at: now}}
    else
      {:ok, %{state | resources: %{ledger | budget: nil}}}
    end
  end

  defp patience(%{stalled_at: at}, now) when is_integer(at) and now - at < @stall_memory,
    do: @next_stall

  defp patience(_state, _now), do: @stall

  defp alone_at_run_cap?(state, lease) do
    with %{arena: arena} <- state.executions[lease],
         %{run: run} <- state.resources.arenas[arena],
         %{arenas: 1} <- state.resources.runs[run] do
      Resources.run_bound?(ledger(state), arena)
    else
      _ -> false
    end
  end

  def releasable?(state),
    do:
      state.resources.open_arenas > 0 or state.resources.pending_grants > 0 or
        Crawler.Frontier.Ring.size(state.retiring_runs) > 0

  def options(state, opts) do
    Map.merge(opts, %{
      external_frontier_bytes: external_bytes(state),
      external_run_bytes: external_run_bytes(state, {opts[:scope], opts[:generation]})
    })
  end

  @doc """
  The ledger with the budget that arena growth checks: the bytes charged
  outside it, read from `state` now. Pass it to every Resources transition that
  can grow an arena, so growth and bytes charged earlier in the same turn never
  exceed the global or per-run limit together.
  """
  def ledger(state) do
    budget = %{global: external_bytes(state), run: &external_run_bytes(state, &1)}
    %{state.resources | budget: budget}
  end

  @doc "Drops a budget the ledger still carries, so it keeps no earlier Store state."
  def close_budget(state), do: %{state | resources: %{state.resources | budget: nil}}

  # Bytes charged against the retained budget outside the Resources ledger.
  defp external_bytes(state) do
    bytes = Frontier.bytes(state.scheduler.frontier)

    bytes.metadata + bytes.payload + state.waiting_bytes + state.cookie_bytes +
      state.export_bytes + state.source_cache_bytes
  end

  defp external_run_bytes(state, {scope, _generation} = key) do
    run = Frontier.bytes(state.scheduler.frontier, key)

    run.metadata_bytes + run.payload_bytes +
      Crawler.Cookies.Jar.retained_cost(state.cookies[scope]) +
      Map.get(state.source_cache_run_bytes, key, 0) +
      case state.exports[key] do
        nil -> 0
        export -> export.reserved_bytes
      end
  end

  @doc """
  Releases the Store's hold on `receipt` once no typed holder in
  `Crawler.Store.Holds` keeps it. While export custody remains, the release is
  deferred until custody ends.
  """
  def release_owner(state, receipt) do
    cond do
      Holds.held?(state.holds, receipt) ->
        state

      Holds.custody?(state.holds, receipt) ->
        %{state | holds: Holds.defer(state.holds, receipt)}

      true ->
        elem(transition(state, Resources.release(state.resources, receipt, self())), 1)
    end
  end

  @doc "Adds a typed holder to the Store's hold on `receipt`."
  def hold(state, receipt, kind, scope \\ nil),
    do: %{state | holds: Holds.put(state.holds, receipt, kind, scope)}

  @doc "Removes one typed holder, then releases the Store's hold if none remains."
  def unhold(state, receipt, kind) do
    state = %{state | holds: Holds.drop(state.holds, receipt, kind)}
    release_owner(state, receipt)
  end

  def page_receipts(opts) when is_map(opts),
    do:
      [opts[:page_resource], opts[:body_resource]] |> Enum.filter(&is_reference/1) |> MapSet.new()

  def page_receipts(_opts), do: MapSet.new()

  def remove_page(state, {_, scope} = key) do
    refs =
      case DB.lookup(key) do
        [{_, %Page{opts: opts}}] -> page_receipts(opts)
        _ -> MapSet.new()
      end

    DB.delete(key)
    state = if Map.has_key?(state.scopes, scope), do: State.forget_page(state, key), else: state
    Enum.reduce(refs, state, &release_persistent(&2, &1))
  end

  def retain_persistent(state, receipt, scope, role \\ :ordinary)
      when role in [:ordinary, :issued] do
    {:ok, state} = transition(state, Resources.adopt(state.resources, receipt, self()))
    hold(state, receipt, persistent_kind(role), scope)
  end

  def release_persistent(state, receipt, role \\ :ordinary)
      when role in [:ordinary, :issued] do
    kind = persistent_kind(role)

    if Holds.count(state.holds, receipt, kind) > 0,
      do: unhold(state, receipt, kind),
      else: state
  end

  @doc "Drops the holders that a scope's disposal ends: its pages and robots rules."
  def dispose_scope_receipt(state, receipt) do
    holds = state.holds |> Holds.clear(receipt, :page) |> Holds.clear(receipt, :robots)
    release_owner(%{state | holds: holds}, receipt)
  end

  defp persistent_kind(:ordinary), do: :page
  defp persistent_kind(:issued), do: :issued

  def transition(state, {reply, resources, effects}) do
    state = %{state | resources: %{resources | budget: nil}}
    state = Enum.reduce(effects, state, &effect/2)
    {reply, state}
  end

  def holder_down(state, pid) do
    {result, state} = transition(state, Resources.holder_down(state.resources, pid, 32))

    if match?({:more, _}, result) do
      send(self(), {:release_resource_holder, pid})
      %{state | draining_holders: MapSet.put(state.draining_holders, pid)}
    else
      %{state | draining_holders: MapSet.delete(state.draining_holders, pid)}
    end
  end

  defp effect({:monitor, pid}, state) do
    if Map.has_key?(state.resource_monitors, pid) do
      state
    else
      ref = Process.monitor(pid)

      %{
        state
        | resource_monitors: Map.put(state.resource_monitors, pid, ref),
          resource_refs: Map.put(state.resource_refs, ref, pid)
      }
    end
  end

  defp effect({:demonitor, pid}, state) do
    case Map.pop(state.resource_monitors, pid) do
      {nil, _} ->
        state

      {ref, monitors} ->
        Process.demonitor(ref, [:flush])

        %{
          state
          | resource_monitors: monitors,
            resource_refs: Map.delete(state.resource_refs, ref)
        }
    end
  end

  defp effect({:put_arena, arena, lease, executor, run}, state) do
    Authority.put_arena(arena, lease, executor, run)
    state
  end

  defp effect({:put_grant, ref, lease, pid, run, arena}, state) do
    Authority.put_resource(ref, lease, pid, run, arena)
    state
  end

  defp effect({:delete_grant, ref, pid}, state) do
    Authority.delete_resource(ref, pid)
    send(self(), {:resource_delivery_consumed, ref, pid})
    state
  end

  defp effect({:revoke_arena, arena}, state) do
    Authority.revoke_arena(arena)
    state
  end

  defp effect({:drop_arena, arena}, state) do
    Authority.delete_arena(arena)
    state
  end

  defp effect({:revoke_run, run}, state) do
    if state.resources.runs[run],
      do: Authority.revoke_resource_run(run),
      else: Authority.delete_resource_run(run)

    state
  end

  defp effect({:drop_run, run}, state) do
    Authority.delete_resource_run(run)
    state
  end

  defp effect({:abandon, pid, ref, lease}, state) do
    send(pid, {:crawler_resource_abandon, ref, lease})
    state
  end

  # Executions that wait for credit ask again; freed credit wakes no one.
  defp effect(:credit, state), do: state
end

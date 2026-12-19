defmodule Crawler.Store.ResourceManager do
  @moduledoc false

  alias Crawler.Frontier
  alias Crawler.Store.Authority
  alias Crawler.Store.CreditLedger
  alias Crawler.Store.DB
  alias Crawler.Store.Holds
  alias Crawler.Store.Page
  alias Crawler.Store.Resources
  alias Crawler.Store.State

  @doc """
  The most one execution may hold: its arena's cap. An execution starts with no
  credit and draws it as its reservations need it.
  """
  def envelope(opts), do: max(2 * opts.max_body, opts.max_body + opts.max_analysis_bytes) + 65_536

  @doc "The most that funding one body, with the copy that flattens it, may take."
  def body_envelope(opts), do: 2 * opts.max_body + 65_536

  @doc """
  Turns a reservation that current credit cannot pay into `{:error, :credit_busy}`,
  so the caller can wait. An execution always waits: the Store ends its wait, with
  the limit, when nothing can help it (`Crawler.Store.CreditWaits`). Another caller
  waits while other work can release credit.
  """
  def credit_reply(state, reply, lease \\ nil)

  def credit_reply(state, {:error, {:limit, :max_retained_bytes}} = reply, lease) do
    if is_map_key(state.executions, lease) or credit_waits?(state, nil),
      do: {:error, :credit_busy},
      else: reply
  end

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
    (state.resources.open_arenas > 1 or not CreditLedger.quiet?(state, :store)) and
      not alone_at_run_cap?(state, lease)
  end

  @doc """
  Marks the execution of `worker` while it waits for the result of other work, so
  that a stall which holds both is noticed, or ends the mark.
  """
  def blocked(state, worker, blocked?) do
    with lease when not is_nil(lease) <- state.execution_workers[worker],
         %{arena: arena} <- state.executions[lease] do
      if blocked?, do: CreditLedger.block(state, arena), else: CreditLedger.unblock(state, arena)
    else
      _ -> state
    end
  end

  defp alone_at_run_cap?(state, lease) do
    with %{arena: arena} <- state.executions[lease],
         %{run: run} <- state.resources.arenas[arena],
         %{arenas: 1} <- state.resources.runs[run] do
      Resources.run_bound?(ledger(state), arena)
    else
      _ -> false
    end
  end

  @doc """
  Whether an open arena, or anything else that the Store knows of, can release
  credit in `domain`, the Store or a run. The arenas `held` wait for the caller.
  """
  def releasable?(state, domain \\ :store, held \\ []) do
    held = Enum.count(held, &(domain == :store or state.resources.arenas[&1].run === domain))
    open_arenas(state.resources, domain) > held or not CreditLedger.quiet?(state, domain)
  end

  defp open_arenas(resources, :store), do: resources.open_arenas

  defp open_arenas(%{runs: runs}, run) do
    case runs[run] do
      nil -> 0
      record -> record.tally.open
    end
  end

  @doc """
  Reserves up to `maximum`. An analysis takes less than it asks for only when what no
  job needs has given way, or when it has waited long. Another kind asks for all that
  it could ever take, and is content with what keeps it from waiting.
  """
  def reserve_up_to(state, arena, lease, kind, maximum, holder, make_room_fun) do
    {room, wanted, state} = make_room(state, arena, kind, maximum, make_room_fun)
    reserved = Resources.reserve_up_to(ledger(state), arena, lease, kind, maximum, holder)

    case reserved do
      {{:ok, _receipt, capacity}, _ledger, _effects} when room == :more and capacity < wanted ->
        {{:error, {:limit, :max_retained_bytes}}, state}

      _ ->
        transition(state, reserved)
    end
  end

  defp make_room(state, arena, kind, bytes, make_room_fun) do
    case state.resources.arenas[arena] do
      %{open?: true, run: run, pressed?: pressed?} = record ->
        share = div(state.resources.limit, 8)
        wanted = min(bytes, record.cap - record.granted + record.free) - record.free
        wanted = if kind == :analysis, do: wanted, else: min(wanted, share)
        room = if wanted > share, do: wanted + share, else: wanted
        {found, state} = make_room_fun.(state, run, room)
        {if(pressed?, do: :done, else: found), wanted, state}

      _ ->
        {:done, 0, state}
    end
  end

  @doc "What a small reservation for the run that `opts` names may still take."
  def free(state, opts) do
    run = {opts[:scope], opts[:generation]}
    capacity = Resources.capacity(state.resources, run, options(state, opts))
    min(capacity.global, capacity.run)
  end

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
  def external_bytes(state) do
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

    if Map.get(state.resource_relays, ref) == pid do
      send(self(), {:resource_delivery_consumed, ref, pid})
    end

    state
  end

  defp effect({:revoke_arena, arena, run}, state) do
    Authority.revoke_arena(arena)

    state
    |> CreditLedger.drop(arena)
    |> CreditLedger.unblock(arena)
    |> CreditLedger.close(arena, run)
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

  # `Crawler.Store.CreditWaits.settle/2` sees what a turn freed at its end.
  defp effect(:credit, state), do: state
end

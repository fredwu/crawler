defmodule Crawler.Store.Resources do
  @moduledoc false
  # Pure retained-resource accounting. Store must fence run/lease admission,
  # validate live PIDs, and apply the returned effects before it replies or
  # dispatches another job.
  #
  # An arena starts with the credit it is acquired with and may grow, before each
  # reservation that needs more, up to its `:arena_cap` (the execution's
  # worst-case envelope, including all pipeline backing bytes and receipt/holder
  # metadata). Growth draws global and run credit at that moment against
  # `budget`: the external bytes that Store charges outside this ledger, which
  # Store reads live for each transition that can grow an arena. Without a budget
  # an arena does not grow. Growth that exceeds the cap fails with
  # `{:limit, :arena_capacity}`; growth that the budget cannot pay fails with
  # `{:limit, :max_retained_bytes}`. Close refunds unused credit, but does not
  # assert that an executor dropped its references. Release is an explicit
  # assertion that a holder dropped all references for that receipt. Callers must
  # budget complete binary backing (including sub-binary parents), copied
  # analysis structures, and concurrent scratch/snapshots before materializing
  # them.
  #
  # External grants are issued before sending backing references. The target
  # checks the protected grant view and execution lease at its mutation boundary,
  # then reports `adopt/3` asynchronously. On abandonment Store revokes the grant
  # before sending the probe. A target must reject a late registration and answer
  # `settle/4` after checking both its retained state and queued registration
  # protocol. No synchronous cache to Store call is needed. Holder DOWN is
  # authoritative even if run authority is gone.
  #
  # Effects are `{:monitor, pid}`, `{:demonitor, pid}`,
  # `{:put_arena, arena, lease, executor, run}`,
  # `{:put_grant, ref, lease, pid, run, arena}`, `{:delete_grant, ref, pid}`,
  # `{:revoke_run, run}`, `{:revoke_arena, arena, run}`,
  # `{:abandon, pid, ref, lease}`, and `:credit`. Store coalesces credit wakes
  # and maintains its fitting pending-handle index outside the executor pool.
  # `admission/5` must also guard frontier metadata admission with the
  # bookkeeping of the empty arena an execution starts with (`initial_arena/1`);
  # arenas then grow on demand, so admission does not hold a worst-case envelope.
  # `arena_cost/4` supplies a conservative complete cost (including a new run
  # root). Unknown external bytes are not assumed reclaimable. Admission options
  # must contain normalized numeric limits and non-negative external byte counts.
  # Absent run records are not a stale capability check: Store must reject
  # retired leases before acquiring an arena.
  #
  # Every successful transition returns `{result, ledger, effects}`. Errors use
  # `{{:error, reason}, ledger, []}`. Batches return `{{:done | :more, visited},
  # ...}`. Byte estimates deliberately overcharge map/index/monitor/grant
  # bookkeeping.

  @kinds [
    :response,
    :decoded,
    :analysis,
    :css_facts,
    :css_snapshot,
    :snapshot,
    :source,
    :scratch,
    :return_copy,
    :control
  ]
  # What the ledger, the Store's indexes, and the grant table keep for a record,
  # beside eight bytes for each byte of the terms that name it. A grant and an arena
  # pay the monitor of their process and its entries. A grant also pays for the
  # Store's hold, and for the messages that deliver and end it.
  @receipt_unit 128
  @grant_unit 512
  @arena_unit 384
  @run_unit 512
  # Open arenas, those that wait, undelivered grants, and those of them that open
  # arenas made to the ledger's owner; kept for the Store and for each run. The
  # owner settles a grant only when its maker asks. Any other process can settle
  # one while its maker waits.
  @tally %{open: 0, waiting: 0, pending: 0, open_pending: 0}
  defstruct limit: 67_108_864,
            used: 0,
            open_arenas: 0,
            pending_grants: 0,
            tally: @tally,
            owner: nil,
            waiters: %{},
            runs: %{},
            arenas: %{},
            receipts: %{},
            holders: %{},
            budget: nil,
            large: %{},
            large_next: 0,
            arena_next: 0,
            stats: %{visited: 0, released: 0}

  def new(opts \\ %{}) do
    limit = Map.get(Map.new(opts), :max_retained_bytes, 67_108_864)
    if not is_integer(limit) or limit < 1, do: raise(ArgumentError, "invalid retained cap")
    %__MODULE__{limit: limit, owner: self()}
  end

  def bytes(state), do: state.used
  def kind?(kind), do: kind in @kinds
  def stats(state), do: state.stats
  def holder_size(state, holder), do: set_size(get_in(state.holders, [holder, :entries]))

  def receipt(state, ref), do: state.receipts[ref]

  def capacity(state, run, opts \\ %{}) do
    opts = Map.new(opts)
    record = state.runs[run]
    limit = min(state.limit, Map.get(opts, :max_retained_bytes, state.limit))
    limit = if record, do: min(limit, record.limit), else: limit

    %{
      global: state.limit - state.used - Map.get(opts, :external_frontier_bytes, 0),
      run: limit - if(record, do: record.used, else: 0) - Map.get(opts, :external_run_bytes, 0)
    }
  end

  def arena_cost(run, lease, executor, envelope) do
    envelope + arena_charge(run, lease, executor) + run_charge(run)
  end

  @doc "The bookkeeping charge of an empty arena for `run`, before it grows."
  def initial_arena(run), do: arena_charge(run, make_ref(), self())

  @doc "Check metadata admission while preserving room for one starting arena."
  def admission(state, run, metadata, envelope, opts \\ %{})
      when is_integer(metadata) and metadata >= 0 and is_integer(envelope) and envelope >= 0 do
    opts = Map.new(opts)
    limit = min(state.limit, Map.get(opts, :max_retained_bytes, state.limit))
    external = Map.get(opts, :external_frontier_bytes, 0)
    run_external = Map.get(opts, :external_run_bytes, 0)
    record = state.runs[run]
    limit = if record, do: min(limit, record.limit), else: limit
    root = if record, do: 0, else: run_charge(run)
    cost = metadata + envelope + root
    run_used = if record, do: record.used, else: 0

    cond do
      record && record.retired? ->
        {:error, :stale}

      cost > state.limit or cost > limit ->
        {:limited, :pipeline_envelope}

      external + state.used + cost <= state.limit and run_external + run_used + cost <= limit ->
        :ok

      external + cost > state.limit or run_external + cost > limit ->
        {:limited, :production_headroom}

      true ->
        {:blocked, :resource_credit}
    end
  end

  def acquire(state, run, lease, executor, envelope, opts \\ %{})
      when is_reference(lease) and is_pid(executor) and is_integer(envelope) and envelope >= 0 do
    metadata = arena_charge(run, lease, executor)

    case admission(state, run, metadata, envelope, opts) do
      :ok ->
        if holder_down?(state, executor) do
          error(state, :holder_down)
        else
          acquire_arena(state, run, lease, executor, envelope, opts, metadata)
        end

      reason ->
        {reason, state, []}
    end
  end

  defp acquire_arena(state, run, lease, executor, envelope, opts, metadata) do
    arena = make_ref()
    root = if state.runs[run], do: 0, else: run_charge(run)

    record = %{
      run: run,
      lease: lease,
      executor: executor,
      free: envelope,
      granted: envelope,
      cap: max(Map.get(Map.new(opts), :arena_cap, envelope), envelope),
      elastic?: Map.get(Map.new(opts), :arena_cap, envelope) > envelope,
      metadata: metadata,
      count: 0,
      open?: true,
      pressed?: false,
      last?: false,
      waiting?: false,
      pending: 0,
      order: Map.get(Map.new(opts), :arena_order, state.arena_next),
      body: nil,
      partial?: false,
      body_cap: Map.get(Map.new(opts), :body_cap, 0)
    }

    run_record =
      state.runs[run] ||
        %{
          retired?: false,
          used: 0,
          arenas: 0,
          tally: @tally,
          root: root,
          limit: min(state.limit, Map.get(Map.new(opts), :max_retained_bytes, state.limit))
        }

    run_record = %{run_record | arenas: run_record.arenas + 1}

    state = %{
      state
      | open_arenas: state.open_arenas + 1,
        arena_next: state.arena_next + 1,
        runs: Map.put(state.runs, run, run_record),
        arenas: Map.put(state.arenas, arena, record)
    }

    state = state |> account(run, envelope + metadata + root) |> tally(run, %{open: 1})
    {state, effects} = index_put(state, executor, {:arena, arena}, [])
    {{:ok, arena}, state, effects([{:put_arena, arena, lease, executor, run} | effects])}
  end

  @doc "Transfer funded arena bytes to a separately counted persistent owner."
  def transfer_external(state, arena, lease, bytes) when is_integer(bytes) and bytes >= 0 do
    case live_arena(state, arena, lease) do
      nil ->
        error(state, :stale)

      _record ->
        case grow(state, arena, bytes) do
          {:ok, state} ->
            record = state.arenas[arena]

            state = %{
              state
              | arenas: Map.put(state.arenas, arena, %{record | free: record.free - bytes})
            }

            {:ok, account(state, record.run, -bytes), []}

          {:error, reason} ->
            error(state, reason)
        end
    end
  end

  @doc """
  Ensures that `arena` has `bytes` free, growing it within its cap and the
  current budget. Returns `{:ok, ledger}` or `{:error, {:limit, key}}`.
  """
  def grow(state, arena, bytes) do
    record = state.arenas[arena]
    needed = bytes - record.free

    cond do
      needed <= 0 -> {:ok, state}
      record.granted + needed > record.cap -> {:error, {:limit, :arena_capacity}}
      needed > headroom(state, arena, needed) -> {:error, {:limit, :max_retained_bytes}}
      true -> {:ok, draw(state, arena, needed)}
    end
  end

  # Grows `arena` toward `bytes` free, as far as its cap and the budget allow.
  # When the budget cannot pay the whole growth but has at least an eighth of
  # it free for large growth, the arena takes that room and the caller funds
  # the rest as unavailable. Executions then progress on partial credit instead
  # of all waiting for worst-case credit that only other waiters hold.
  defp grow_up_to(state, arena, bytes) do
    record = state.arenas[arena]
    target = min(bytes, record.free + record.cap - record.granted)

    case grow(state, arena, target) do
      {:error, {:limit, :max_retained_bytes}} = error ->
        room = headroom(state, arena, target - record.free)

        if room >= least(state, record),
          do: grow(state, arena, record.free + room),
          else: error

      result ->
        result
    end
  end

  # The last of the budget goes to work that could not even begin without it.
  defp least(state, %{last?: true}), do: small(state)
  defp least(state, record), do: partial_floor(state, record.run)

  defp partial_floor(state, run), do: div(min(state.limit, state.runs[run].limit), 8)

  @doc "Marks an arena that waits for credit."
  def await(state, arena), do: waiting(state, arena, true)

  @doc "Ends any wait of `arena`."
  def granted(state, arena), do: waiting(state, arena, false)

  @doc """
  Marks an arena that waits for the result of other work, or ends that. It cannot
  release credit before that work does, but it is not the one to give way.
  """
  def block(state, arena), do: waiting(state, arena, true, :work)

  def unblock(state, arena),
    do: if(is_map_key(state.waiters, arena), do: state, else: waiting(state, arena, false))

  defp waiting(state, arena, waiting?, reason \\ :credit) do
    case state.arenas[arena] do
      # A wait of one kind that follows one of the other is not that one.
      %{open?: true, waiting?: true} when waiting? ->
        if is_map_key(state.waiters, arena) == (reason == :credit),
          do: state,
          else: state |> wait(arena, false, reason) |> wait(arena, true, reason)

      %{open?: true, waiting?: before} when before != waiting? ->
        wait(state, arena, waiting?, reason)

      _ ->
        state
    end
  end

  defp wait(state, arena, waiting?, reason) do
    record = %{state.arenas[arena] | waiting?: waiting?}

    waiters =
      if waiting? and reason == :credit,
        do: Map.put(state.waiters, arena, record.order),
        else: Map.delete(state.waiters, arena)

    tally(
      %{state | arenas: Map.put(state.arenas, arena, record), waiters: waiters},
      record.run,
      %{waiting: if(waiting?, do: 1, else: -1)}
    )
  end

  @doc """
  Everything in the ledger and its budget that a reservation of `domain`, the
  Store or a run, can be refused for. At the same level, a request that was
  refused is refused again.
  """
  def level(%{budget: budget} = state, :store),
    do: {state.used, budget.global, needs(state, :store)}

  def level(%{budget: budget} = state, run) do
    record = state.runs[run]
    {record.used, budget.run.(run), needs(state, run)}
  end

  defp needs(state, domain) do
    large = large_in(state, domain)
    large_count = length(large)

    needs =
      for arena <- large, do: {state.large[arena], need(state, arena, domain, large_count)}

    Enum.sort(needs)
  end

  @doc """
  The waits that have to give way for a stall that holds `arena` to end. Large
  ones keep their turn in the order in which they became large: the newest give
  way until the oldest can get what it may still need. Where they release too
  little for that, such as a body that the Store holds too, the youngest of the
  arenas that hold little gives way, if all waits together release enough, and
  otherwise the newest large one. Without a large wait it is always the youngest.
  """
  def yields(state, arena) do
    small = waits(state, arena, Map.drop(state.waiters, Map.keys(state.large)))

    case waits(state, arena, state.large) do
      [] -> Enum.take(small, -1)
      large -> excess(large, small, state)
    end
  end

  @doc """
  The wait whose turn it is in a stall that holds `arena`, and the younger ones that
  give way to it: the newest of those that `yields?` allows, the small ones first,
  until it can go on. What a small one needs is not known, so as much as a small
  share is freed for it. A job that gave way keeps its order, so it does not give way
  to what began after it again and again.
  """
  def turn(state, arena, yields?) do
    small = waits(state, arena, Map.drop(state.waiters, Map.keys(state.large)))
    large = waits(state, arena, state.large)
    first = hd(large ++ small)

    younger =
      for other <- newest(small, state) ++ newest(large, state),
          other != first and yields?.(other),
          do: other

    {first, give_way(younger, first, state, state.used - small(state))}
  end

  defp newest(arenas, state), do: Enum.sort_by(arenas, &state.arenas[&1].order, :desc)

  defp give_way([], _first, _state, _used), do: []

  defp give_way([arena | younger], first, state, used) do
    rest = without(state, arena)

    if rest.used <= used and fits?(rest, first),
      do: [arena],
      else: [arena | give_way(younger, first, rest, used)]
  end

  # The credit waits among `orders` that the same cap limits, the oldest first.
  defp waits(state, arena, orders) do
    run = state.arenas[arena].run
    run_bound? = run_bound?(state, arena)

    for {other, _order} <- Enum.sort_by(orders, &elem(&1, 1)),
        is_map_key(state.waiters, other),
        not run_bound? or state.arenas[other].run == run,
        do: other
  end

  # What the waits other than the oldest want is not known, so they keep their turn
  # when their release is not needed.
  defp excess([lone], [], _state), do: [lone]

  defp excess([oldest | younger], small, state) do
    {given, rest} =
      younger
      |> Enum.reverse()
      |> Enum.reduce_while({[], state}, fn arena, {given, state} ->
        if given == [] or not fits?(state, oldest),
          do: {:cont, {[arena | given], without(state, arena)}},
          else: {:halt, {given, state}}
      end)

    cond do
      given != [] and fits?(rest, oldest) ->
        given

      small != [] and fits?(Enum.reduce(small, rest, &without(&2, &1)), oldest) ->
        Enum.take(small, -1)

      given != [] ->
        Enum.take(given, -1)

      true ->
        [oldest]
    end
  end

  # Whether the Store and the run would grow `arena` by what it can still need: the
  # rest of its body, or its first partial credit after that.
  defp fits?(state, arena) do
    record = state.arenas[arena]

    case state.receipts[record.body] do
      %{actual: nil, capacity: capacity} ->
        needed = record.body_cap - capacity - record.free
        needed <= 0 or headroom(state, arena, needed) >= needed

      %{actual: _} when not record.partial? ->
        needed = record.cap - record.granted

        needed <= 0 or
          headroom(state, arena, needed) >= min(needed, partial_floor(state, record.run))

      _ ->
        true
    end
  end

  @doc "Whether `holder` holds a receipt whose size is known."
  def holds?(state, ref, holder),
    do:
      match?(
        %{actual: actual, holders: %{^holder => _}} when is_integer(actual),
        state.receipts[ref]
      )

  @doc "The receipts of `arena` that its executor holds."
  def held(state, arena) do
    for {:grant, ref} <- entries(state, state.arenas[arena].executor),
        match?(%{arena: ^arena}, state.receipts[ref]),
        do: ref
  end

  # What the ledger would be after `arena` ended. Credit that it transferred, or
  # that another process holds, stays.
  defp without(state, arena) do
    state = account(state, state.arenas[arena].run, -released(state, arena))
    state = tally(state, state.arenas[arena].run, %{open: -1})
    %{state | large: Map.delete(state.large, arena), open_arenas: state.open_arenas - 1}
  end

  defp released(state, arena) do
    %{executor: executor, free: free} = state.arenas[arena]

    for ref <- held(state, arena), receipt = state.receipts[ref], reduce: free do
      bytes -> bytes + receipt.holders[executor].metadata + sole_bytes(receipt)
    end
  end

  defp sole_bytes(%{holders: holders} = receipt) when map_size(holders) == 1,
    do: receipt.metadata + (receipt.actual || receipt.capacity)

  defp sole_bytes(_receipt), do: 0

  defp tally(state, run, changes) do
    state = %{state | tally: Map.merge(state.tally, changes, fn _key, a, b -> a + b end)}
    record = state.runs[run]
    record = %{record | tally: Map.merge(record.tally, changes, fn _key, a, b -> a + b end)}
    %{state | runs: Map.put(state.runs, run, record)}
  end

  defp pending(state, _arena, _holder, 0), do: state

  defp pending(state, arena, holder, change) do
    record = state.arenas[arena]
    owned = if holder == state.owner, do: change, else: 0
    record = %{record | pending: record.pending + owned}

    state = %{
      state
      | pending_grants: state.pending_grants + change,
        arenas: Map.put(state.arenas, arena, record)
    }

    changes = %{pending: change, open_pending: if(record.open?, do: owned, else: 0)}
    tally(state, record.run, changes)
  end

  defp draw(state, arena, bytes) do
    state = waiting(state, arena, false)
    record = state.arenas[arena]
    record = %{record | free: record.free + bytes, granted: record.granted + bytes}
    state = track_large(%{state | arenas: Map.put(state.arenas, arena, record)}, arena, record)
    account(state, record.run, bytes)
  end

  # Open arenas that hold more than a small share, in the order in which they
  # became large.
  defp track_large(state, arena, record) do
    large? = record.open? and record.elastic? and record.granted > small(state)

    case {large?, state.large} do
      {true, %{^arena => _}} ->
        state

      {true, large} ->
        %{
          state
          | large: Map.put(large, arena, state.large_next),
            large_next: state.large_next + 1
        }

      {false, %{^arena => _} = large} ->
        %{state | large: Map.delete(large, arena)}

      {false, _large} ->
        state
    end
  end

  @doc "The share of the Store's credit that an arena may hold without being large."
  def small(state), do: div(state.limit, 64)

  @doc """
  Lets an arena that has waited for credit draw into the margin that large
  growth leaves, down to a quarter of it, until the arena closes. Small charges
  that waiting arenas hold otherwise keep every large growth refused.
  """
  def press(state, arena) do
    case state.arenas[arena] do
      %{open?: true} = record ->
        state = %{state | arenas: Map.put(state.arenas, arena, %{record | pressed?: true})}
        waiting(state, arena, true)

      _ ->
        state
    end
  end

  @doc "Lets an arena, for which nothing more can give way, draw all that is left."
  def give_last(state, arena) do
    record = %{state.arenas[arena] | last?: true}
    %{state | arenas: Map.put(state.arenas, arena, record)}
  end

  @doc """
  Whether the run's cap, rather than the Store's budget, is what limits large
  growth of `arena`, counting what each must leave for older large arenas. Only
  a release in the same run then helps.
  """
  def run_bound?(%{budget: budget} = state, arena) do
    run = state.arenas[arena].run
    record = state.runs[run]

    record.limit - record.used - budget.run.(run) - owed(state, arena, run) <
      state.limit - state.used - budget.global - owed(state, arena, :store)
  end

  defp headroom(%{budget: nil}, _arena, _needed), do: 0

  # A large growth leaves an eighth of each budget for small reservations, so
  # a few large transient reservations cannot starve the small steps that
  # other executions need to finish and release credit.
  #
  # Large arenas could each hold part of what they need and wait for the others.
  # Growth beyond a small share therefore leaves, in the Store and in the run,
  # what the oldest large arena can still need for its body, or for the partial
  # credit that it works in after its body. Arenas that became large before it
  # are exempt: they need no more, and they release what they take. Small growth
  # is not refused for it, so a body is left room for that too.
  defp headroom(%{budget: budget} = state, arena, needed) do
    %{run: run, pressed?: pressed?, last?: last?, granted: granted} = state.arenas[arena]
    record = state.runs[run]
    global = state.limit - state.used - budget.global
    run_room = record.limit - record.used - budget.run.(run)
    margin = div(min(state.limit, record.limit), 8)

    reserve =
      cond do
        needed <= margin or last? -> 0
        pressed? -> div(margin, 4)
        true -> margin
      end

    if granted + needed <= small(state) do
      min(global, run_room) - reserve
    else
      min(
        global - max(reserve, owed(state, arena, :store)),
        run_room - max(reserve, owed(state, arena, run))
      )
    end
  end

  defp large_in(state, :store), do: Map.keys(state.large)

  defp large_in(state, run),
    do: for({arena, _order} <- state.large, state.arenas[arena].run == run, do: arena)

  # What `arena` leaves for the oldest large arena of `domain`, the Store or a run,
  # that can still need credit.
  defp owed(state, arena, domain) do
    large = large_in(state, domain)
    large_count = length(large)

    needs =
      for other <- large,
          need = need(state, other, domain, large_count),
          do: {state.large[other], need}

    case needs do
      [] ->
        0

      needs ->
        {order, need} = Enum.min(needs)
        # An arena that is not large yet comes after every large one.
        if Map.get(state.large, arena, state.large_next) <= order,
          do: 0,
          else: need
    end
  end

  # What arenas that are not large may still take without leaving `need`.
  defp small_room(state, domain, large_count) do
    open = if domain == :store, do: state.open_arenas, else: state.runs[domain].tally.open
    others = open - large_count
    min(small(state) * others, div(state.limit, 8))
  end

  # An arena with its body needs the partial credit that it works in, until it
  # has had it; after that it needs no more, unless it waits again.
  defp need(state, arena, domain, large_count) do
    %{body: body, body_cap: cap, partial?: partial?, run: run} = state.arenas[arena]
    margin = partial_floor(state, run)
    waits? = is_map_key(state.waiters, arena)

    case state.receipts[body] do
      %{actual: nil, capacity: capacity} ->
        max(cap - capacity, 0) + small_room(state, domain, large_count)

      %{actual: _} when not partial? or waits? ->
        margin + div(margin, 4)

      _ ->
        nil
    end
  end

  def reserve(state, arena, lease, kind, capacity, holder \\ nil)

  def reserve(state, _arena, _lease, kind, _capacity, _holder) when kind not in @kinds,
    do: error(state, :invalid_kind)

  def reserve(state, arena, lease, kind, capacity, holder)
      when kind in @kinds and is_integer(capacity) and capacity >= 0 do
    case live_arena(state, arena, lease) do
      nil -> error(state, :stale)
      record -> reserve_in(state, arena, record, kind, capacity, holder || record.executor)
    end
  end

  def reserve_up_to(state, arena, lease, kind, maximum, holder \\ nil)

  def reserve_up_to(state, _arena, _lease, kind, _maximum, _holder) when kind not in @kinds,
    do: error(state, :invalid_kind)

  def reserve_up_to(state, arena, lease, kind, maximum, holder)
      when kind in @kinds and is_integer(maximum) and maximum >= 0 do
    case live_arena(state, arena, lease) do
      nil ->
        error(state, :stale)

      record ->
        holder = holder || record.executor

        overhead =
          receipt_charge(kind, make_ref()) + grant_cost(record.executor, nil) +
            if(holder == record.executor, do: 0, else: grant_cost(holder, record.executor))

        with {:ok, grown} <- grow_up_to(state, arena, maximum + overhead),
             record = grown.arenas[arena],
             true <- record.free >= overhead or {:error, {:limit, :arena_capacity}} do
          capacity = min(maximum, record.free - overhead)
          grown = %{grown | arenas: Map.put(grown.arenas, arena, %{record | partial?: true})}

          case reserve_in(grown, arena, record, kind, capacity, holder) do
            {{:ok, receipt}, state, effects} -> {{:ok, receipt, capacity}, state, effects}
            error -> error
          end
        else
          {:error, reason} -> error(state, reason)
        end
    end
  end

  @doc """
  Raises an uncommitted receipt's capacity to `capacity`, funding the increase
  from its arena before the caller allocates into it.
  """
  def extend(state, ref, lease, capacity) when is_integer(capacity) and capacity >= 0 do
    with %{lease: ^lease, actual: nil, arena: arena} = record <- state.receipts[ref],
         %{} <- live_arena(state, arena, lease) do
      extra = capacity - record.capacity

      cond do
        extra <= 0 ->
          {:ok, state, []}

        true ->
          case grow(state, arena, extra) do
            {:ok, state} ->
              state = spend(state, arena, extra)
              record = %{record | capacity: capacity}
              {:ok, %{state | receipts: Map.put(state.receipts, ref, record)}, []}

            {:error, reason} ->
              error(state, reason)
          end
      end
    else
      _ -> error(state, :stale)
    end
  end

  @doc """
  Lowers an uncommitted receipt's capacity to `capacity`, after the caller
  dropped what the rest paid for. A receipt at or below it is left unchanged.
  """
  def narrow(state, ref, lease, capacity) when is_integer(capacity) and capacity >= 0 do
    with %{lease: ^lease, actual: nil, arena: arena} = record <- state.receipts[ref],
         %{} <- live_arena(state, arena, lease) do
      if capacity < record.capacity do
        state = refund(state, arena, record.capacity - capacity)
        record = %{record | capacity: capacity}
        {:ok, %{state | receipts: Map.put(state.receipts, ref, record)}, []}
      else
        {:ok, state, []}
      end
    else
      _ -> error(state, :stale)
    end
  end

  def commit(state, ref, lease, actual) when is_integer(actual) and actual >= 0 do
    case state.receipts[ref] do
      %{lease: ^lease, actual: nil} = record ->
        cond do
          is_nil(live_arena(state, record.arena, lease)) ->
            error(state, :stale)

          actual > record.capacity ->
            error(state, {:limit, :receipt_capacity})

          true ->
            state = refund(state, record.arena, record.capacity - actual)
            record = %{record | actual: actual}
            {:ok, %{state | receipts: Map.put(state.receipts, ref, record)}, []}
        end

      # A batch that waited for credit sends its commits again.
      %{lease: ^lease, actual: ^actual} ->
        {:ok, state, []}

      _ ->
        error(state, :stale)
    end
  end

  def commit_response(state, ref, lease, actual, copy_bytes)
      when is_integer(actual) and actual >= 0 and is_integer(copy_bytes) and copy_bytes >= 0 and
             copy_bytes <= actual do
    case state.receipts[ref] do
      %{kind: :response} ->
        case commit(state, ref, lease, actual) do
          {:ok, state, effects} ->
            record = Map.put(state.receipts[ref], :copy_bytes, copy_bytes)
            {:ok, %{state | receipts: Map.put(state.receipts, ref, record)}, effects}

          error ->
            error
        end

      _ ->
        error(state, :invalid_backing_receipt)
    end
  end

  def commit_response(state, _ref, _lease, _actual, _copy_bytes),
    do: error(state, :invalid_response_charge)

  def retain(state, ref, lease, executor, holder) when is_pid(holder) do
    case state.receipts[ref] do
      %{lease: ^lease, executor: ^executor} = record ->
        retain_from(state, ref, record.arena, lease, executor, holder)

      _ ->
        error(state, :stale)
    end
  end

  @doc """
  Retain a value using a live arena. Each new holder reserves its structural copy.
  Explicit same-run response backing transfers share the original body binary,
  while reserving the measured response structure separately.
  """
  def retain_from(state, ref, arena, lease, origin, holder, role \\ :copy) when is_pid(holder) do
    record = state.receipts[ref]
    target = live_arena(state, arena, lease)

    cond do
      is_nil(record) or is_nil(target) ->
        error(state, :stale)

      role not in [:copy, :backing] or
          (role == :backing and (record.kind != :response or not is_integer(record[:copy_bytes]))) ->
        error(state, :invalid_backing_receipt)

      not match?(
        %{status: status} when status in [:owned, :adopted, :retained],
        record.holders[origin]
      ) ->
        error(state, :not_owner)

      Map.has_key?(record.holders, holder) ->
        error(state, :already_retained)

      holder_down?(state, holder) or holder_down?(state, origin) ->
        error(state, :holder_down)

      true ->
        cost =
          grant_cost(holder, origin) +
            if(role == :backing and target.run === record.run,
              do: record.copy_bytes,
              else: record.actual || record.capacity
            )

        with {:ok, state} <- grow(state, arena, cost) do
          state = spend(state, arena, cost)
          state = if arena == record.arena, do: state, else: dependency(state, arena, 1)
          grant = %{status: :pending, origin: origin, metadata: cost, arena: arena, lease: lease}
          record = %{record | holders: Map.put(record.holders, holder, grant)}

          state = %{state | receipts: Map.put(state.receipts, ref, record)}
          state = pending(state, arena, holder, 1)
          {state, effects} = index_put(state, holder, {:grant, ref}, [])
          {state, effects} = index_put(state, origin, {:probe, ref, holder}, effects)
          {:ok, state, effects(publish(state, record, ref, holder, effects))}
        else
          {:error, reason} -> error(state, reason)
        end
    end
  end

  @doc """
  The grants of `arena` to processes other than the ledger's owner that have not been
  taken, and whose receipt `executor` still holds. One that it gave up has been sent.
  """
  def given(state, arena, executor) do
    for {:probe, ref, holder} <- entries(state, executor),
        holder != state.owner,
        %{holders: %{^executor => _, ^holder => %{status: :pending, arena: ^arena}}} <-
          [state.receipts[ref]],
        do: {ref, holder}
  end

  defp entries(state, holder) do
    case state.holders[holder] do
      %{entries: entries} -> :gb_sets.to_list(entries)
      nil -> []
    end
  end

  @doc "Report adoption already linearized by the holder's nonblocking grant check."
  def adopt(state, ref, holder), do: settle(state, ref, holder, :retained)

  def settle(state, ref, holder, :released), do: release(state, ref, holder)

  def settle(state, ref, holder, :retained) do
    case state.receipts[ref] do
      %{holders: holders} = record ->
        case holders[holder] do
          %{status: status} = grant when status in [:pending, :abandoned, :adopted, :retained] ->
            retain_grant(state, ref, holder, record, grant, status)

          _ ->
            error(state, :unknown_grant)
        end

      nil ->
        error(state, :unknown_grant)
    end
  end

  defp retain_grant(state, ref, holder, record, grant, status) do
    status = if status in [:abandoned, :retained], do: :retained, else: :adopted
    decrement = if grant.status in [:pending, :abandoned], do: 1, else: 0
    grant = %{grant | status: status}
    record = %{record | holders: Map.put(record.holders, holder, grant)}

    state = %{state | receipts: Map.put(state.receipts, ref, record)}
    {:ok, pending(state, grant.arena, holder, -decrement), []}
  end

  def release(state, ref, holder) do
    case state.receipts[ref] do
      %{holders: holders} = record ->
        case holders[holder] do
          nil ->
            error(state, :unknown_grant)

          grant ->
            {state, effects} = remove_grant(state, ref, record, holder, grant, [])
            {:ok, state, effects(effects)}
        end

      nil ->
        error(state, :unknown_grant)
    end
  end

  def current?(state, ref, lease, holder) do
    case state.receipts[ref] do
      %{holders: holders} ->
        case holders[holder] do
          %{lease: ^lease, arena: arena, status: status}
          when status in [:owned, :pending, :adopted] ->
            not is_nil(live_arena(state, arena, lease)) and not holder_down?(state, holder)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  @doc """
  Closes an arena whose executor has dropped all that it held in it, and goes on.
  What it gave to others and they have not taken is abandoned.
  """
  def drop(state, arena) do
    %{executor: executor} = state.arenas[arena]

    {state, effects} =
      for entry <- entries(state, executor),
          of?(state, entry, executor, arena),
          reduce: {state, []} do
        {state, effects} ->
          {state, effects} = index_delete(state, executor, entry, effects)
          release_entry(state, executor, entry, effects)
      end

    {:ok, state, closed} = close(state, arena)
    {:ok, state, effects(closed ++ effects)}
  end

  defp of?(state, {:grant, ref}, executor, arena), do: granted_in?(state, ref, executor, arena)
  defp of?(state, {:probe, ref, to}, _executor, arena), do: granted_in?(state, ref, to, arena)
  defp of?(_state, _entry, _executor, _arena), do: false

  defp granted_in?(state, ref, holder, arena),
    do: match?(%{holders: %{^holder => %{arena: ^arena}}}, state.receipts[ref])

  @doc "Refund unused arena credit. Live holder references remain charged."
  def close(state, arena) do
    case state.arenas[arena] do
      %{open?: true} = record ->
        state = state |> waiting(arena, false) |> account(record.run, -record.free)
        state = tally(state, record.run, %{open: -1, open_pending: -record.pending})
        record = %{state.arenas[arena] | open?: false, free: 0}

        state = %{
          state
          | arenas: Map.put(state.arenas, arena, record),
            large: Map.delete(state.large, arena),
            open_arenas: state.open_arenas - 1
        }

        {state, effects} =
          maybe_drop_arena(state, arena, [{:revoke_arena, arena, record.run}, :credit])

        {:ok, state, effects(effects)}

      _ ->
        {:ok, state, []}
    end
  end

  def retire_run(state, run) do
    case state.runs[run] do
      nil ->
        {:ok, state, [{:revoke_run, run}]}

      record ->
        record = %{record | retired?: true}
        {:ok, %{state | runs: Map.put(state.runs, run, record)}, [{:revoke_run, run}]}
    end
  end

  @doc "Process only this holder's indexed entries; call again while result is :more."
  def holder_down(state, holder, batch \\ 64), do: release_holder(state, holder, batch)

  def release_holder(state, holder, batch \\ 64) when is_integer(batch) and batch > 0 do
    case state.holders[holder] do
      nil ->
        {{:done, 0}, state, []}

      record ->
        state = %{state | holders: Map.put(state.holders, holder, %{record | down?: true})}
        release_batch(state, holder, batch, 0, [])
    end
  end

  defp reserve_in(state, arena, record, kind, capacity, holder) when is_pid(holder) do
    ref = make_ref()
    metadata = receipt_charge(kind, ref)

    cost =
      metadata + capacity + grant_cost(record.executor, nil) +
        if(holder == record.executor, do: 0, else: grant_cost(holder, record.executor))

    grown = if holder_down?(state, holder), do: {:ok, state}, else: grow(state, arena, cost)

    cond do
      holder_down?(state, holder) or holder_down?(state, record.executor) ->
        error(state, :holder_down)

      match?({:error, _}, grown) ->
        error(state, elem(grown, 1))

      true ->
        {:ok, state} = grown
        record = state.arenas[arena]

        grant = %{
          status: :owned,
          origin: nil,
          metadata: grant_cost(record.executor, nil),
          arena: arena,
          lease: record.lease
        }

        receipt = %{
          arena: arena,
          run: record.run,
          lease: record.lease,
          executor: record.executor,
          kind: kind,
          capacity: capacity,
          actual: nil,
          metadata: metadata,
          holders: %{record.executor => grant}
        }

        receipt =
          if holder == record.executor,
            do: receipt,
            else: %{
              receipt
              | holders:
                  Map.put(receipt.holders, holder, %{
                    status: :pending,
                    origin: record.executor,
                    metadata: grant_cost(holder, record.executor),
                    arena: arena,
                    lease: record.lease
                  })
            }

        state = spend(state, arena, cost)
        record = state.arenas[arena]

        # The first response is the body. Later ones are copies of messages.
        record =
          if kind == :response and not is_map_key(state.receipts, record.body),
            do: %{record | body: ref},
            else: record

        state = %{
          state
          | arenas: Map.put(state.arenas, arena, %{record | count: record.count + 1}),
            receipts: Map.put(state.receipts, ref, receipt)
        }

        state = pending(state, arena, holder, if(holder == record.executor, do: 0, else: 1))
        {state, effects} = index_put(state, record.executor, {:grant, ref}, [])
        effects = publish(state, receipt, ref, record.executor, effects)

        {state, effects} =
          if holder == record.executor,
            do: {state, effects},
            else: index_put(state, holder, {:grant, ref}, effects)

        {state, effects} =
          if holder == record.executor,
            do: {state, effects},
            else: index_put(state, record.executor, {:probe, ref, holder}, effects)

        effects =
          if holder == record.executor,
            do: effects,
            else: publish(state, receipt, ref, holder, effects)

        {{:ok, ref}, state, effects(effects)}
    end
  end

  defp release_batch(state, holder, remaining, count, effects) do
    entries = get_in(state.holders, [holder, :entries])

    cond do
      set_size(entries) == 0 ->
        {{:done, count}, state, effects(effects)}

      remaining == 0 ->
        {{:more, count}, state, effects(effects)}

      true ->
        entry = :gb_sets.smallest(entries)
        {state, effects} = index_delete(state, holder, entry, effects)
        {state, effects} = release_entry(state, holder, entry, effects)
        state = %{state | stats: Map.update!(state.stats, :visited, &(&1 + 1))}
        release_batch(state, holder, remaining - 1, count + 1, effects)
    end
  end

  defp release_entry(state, _holder, {:arena, arena}, effects) do
    {:ok, state, more} = close(state, arena)
    {state, more ++ effects}
  end

  defp release_entry(state, holder, {:grant, ref}, effects) do
    case state.receipts[ref] do
      %{holders: holders} = record ->
        remove_grant(state, ref, record, holder, holders[holder], effects)

      nil ->
        {state, effects}
    end
  end

  defp release_entry(state, _holder, {:probe, ref, target}, effects) do
    case state.receipts[ref] do
      %{holders: holders} = record ->
        case holders[target] do
          %{status: :pending} = grant ->
            record = %{record | holders: Map.put(holders, target, %{grant | status: :abandoned})}
            state = %{state | receipts: Map.put(state.receipts, ref, record)}

            {state,
             [{:delete_grant, ref, target}, {:abandon, target, ref, grant.lease} | effects]}

          _ ->
            {state, effects}
        end

      nil ->
        {state, effects}
    end
  end

  defp remove_grant(state, _ref, _record, _holder, nil, effects), do: {state, effects}

  defp remove_grant(state, ref, record, holder, grant, effects) do
    {state, effects} = index_delete(state, holder, {:grant, ref}, effects)

    {state, effects} =
      if grant.origin,
        do: index_delete(state, grant.origin, {:probe, ref, holder}, effects),
        else: {state, effects}

    record = %{record | holders: Map.delete(record.holders, holder)}

    state =
      if grant.status in [:pending, :abandoned],
        do: pending(state, grant.arena, holder, -1),
        else: state

    state = refund(state, grant.arena, grant.metadata)

    {state, effects} =
      if grant.arena == record.arena,
        do: {state, effects},
        else: maybe_drop_arena(dependency(state, grant.arena, -1), grant.arena, effects)

    effects = [{:delete_grant, ref, holder}, :credit | effects]

    if map_size(record.holders) == 0 do
      state = refund(state, record.arena, record.metadata + (record.actual || record.capacity))
      arena = state.arenas[record.arena]

      state = %{
        state
        | receipts: Map.delete(state.receipts, ref),
          arenas: Map.put(state.arenas, record.arena, %{arena | count: arena.count - 1}),
          stats: Map.update!(state.stats, :released, &(&1 + 1))
      }

      maybe_drop_arena(state, record.arena, effects)
    else
      {%{state | receipts: Map.put(state.receipts, ref, record)}, effects}
    end
  end

  defp maybe_drop_arena(state, arena, effects) do
    case state.arenas[arena] do
      %{open?: false, count: 0} = record ->
        state = account(state, record.run, -record.metadata)
        run = state.runs[record.run]

        state = %{
          state
          | arenas: Map.delete(state.arenas, arena),
            runs: Map.put(state.runs, record.run, %{run | arenas: run.arenas - 1})
        }

        {state, effects} =
          index_delete(state, record.executor, {:arena, arena}, [{:drop_arena, arena} | effects])

        if run.arenas == 1 do
          state = account(state, record.run, -run.root)

          {%{state | runs: Map.delete(state.runs, record.run)},
           [{:drop_run, record.run} | effects]}
        else
          {state, effects}
        end

      _ ->
        {state, effects}
    end
  end

  defp live_arena(state, arena, lease) do
    case state.arenas[arena] do
      %{lease: ^lease, open?: true} = record ->
        if state.runs[record.run].retired?, do: nil, else: record

      _ ->
        nil
    end
  end

  defp spend(state, arena, bytes) do
    record = state.arenas[arena]
    %{state | arenas: Map.put(state.arenas, arena, %{record | free: record.free - bytes})}
  end

  # An arena that grows on demand returns refunded credit to the run at once,
  # so unused credit never waits in an open arena.
  defp refund(state, arena, bytes) do
    case state.arenas[arena] do
      %{open?: true, elastic?: true} = record ->
        record = %{record | granted: record.granted - bytes}

        state =
          track_large(%{state | arenas: Map.put(state.arenas, arena, record)}, arena, record)

        account(state, record.run, -bytes)

      %{open?: true} ->
        spend(state, arena, -bytes)

      record ->
        account(state, record.run, -bytes)
    end
  end

  defp account(state, run, delta) do
    record = state.runs[run]

    %{
      state
      | used: state.used + delta,
        runs: Map.put(state.runs, run, %{record | used: record.used + delta})
    }
  end

  defp index_put(state, holder, entry, effects) do
    record = state.holders[holder]
    effects = if record, do: effects, else: [{:monitor, holder} | effects]
    record = record || %{entries: :gb_sets.empty(), down?: false}
    record = %{record | entries: :gb_sets.add(entry, record.entries)}
    {%{state | holders: Map.put(state.holders, holder, record)}, effects}
  end

  defp index_delete(state, holder, entry, effects) do
    case state.holders[holder] do
      nil ->
        {state, effects}

      record ->
        entries = :gb_sets.delete_any(entry, record.entries)

        if :gb_sets.is_empty(entries) do
          {%{state | holders: Map.delete(state.holders, holder)},
           [{:demonitor, holder} | effects]}
        else
          {%{state | holders: Map.put(state.holders, holder, %{record | entries: entries})},
           effects}
        end
    end
  end

  defp publish(state, record, ref, holder, effects) do
    grant = record.holders[holder]
    arena = state.arenas[grant.arena]
    [{:put_grant, ref, grant.lease, holder, arena.run, grant.arena} | effects]
  end

  defp dependency(state, arena, delta) do
    record = state.arenas[arena]
    %{state | arenas: Map.put(state.arenas, arena, %{record | count: record.count + delta})}
  end

  defp effects(effects) do
    effects
    |> Enum.uniq()
    |> Enum.sort_by(fn
      {:monitor, _} -> 0
      {:put_arena, _, _, _, _} -> 1
      {:put_grant, _, _, _, _, _} -> 1
      {:revoke_run, _} -> 2
      {:revoke_arena, _, _} -> 2
      {:drop_arena, _} -> 3
      {:drop_run, _} -> 3
      {:delete_grant, _, _} -> 3
      {:demonitor, _} -> 4
      {:abandon, _, _, _} -> 5
      :credit -> 6
    end)
  end

  defp holder_down?(state, holder), do: match?(%{down?: true}, state.holders[holder])
  defp set_size(nil), do: 0
  defp set_size(set), do: :gb_sets.size(set)
  defp receipt_charge(kind, ref), do: charge({kind, ref}, @receipt_unit)
  defp grant_cost(holder, origin), do: charge({holder, origin}, @grant_unit)
  defp arena_charge(run, lease, executor), do: charge({run, lease, executor}, @arena_unit)
  defp run_charge(run), do: charge(run, @run_unit)
  defp charge(term, unit), do: unit + 8 * :erlang.external_size(term)
  defp error(state, reason), do: {{:error, reason}, state, []}
end

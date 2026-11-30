defmodule Crawler.Store.CreditWaits do
  @moduledoc """
  The executions that wait for credit, and the decision that a wait cannot end.

  An execution whose request the ledger refused registers its wait, and asks
  again from time to time while other work goes on. The Store decides from its
  state alone when nothing else can help: every open arena of a domain waits, for
  credit or for the result of another one, and nothing that the Store knows of
  can still release credit (`quiet?/2`). A domain is the whole Store, or one run
  that waits for room under its own cap.

  A domain that stalls goes through these steps. Each follows a pass through the
  Store's mailbox that changed nothing, so what was sent before it has arrived:

    1. The waits may draw into the margin that large growth otherwise leaves.
    2. Every wait asks again, until all have been refused at this level. A refusal
       does not count when another execution changed the level meanwhile; the wait
       then asks alone.
    3. The caches that no execution uses are given up, and the sources that no job
       needs. Each turn looks at some of them.
    4. The oldest wait has its turn: the jobs of younger ones that can run again give
       way to it. For a time, fewer executions begin (`begins/2`).
    5. When no job can give way, the oldest wait may draw all that is left.
    6. Its own job gives way, if it can run again and it does not wait alone.
    7. The waits that `Crawler.Store.Resources.yields/2` names get the limit.

  Whatever changes the level starts the steps again, so a wait only gets the limit
  when its request was refused with all that can be released already released.
  """

  alias Crawler.Frontier.Ring
  alias Crawler.Store.Authority
  alias Crawler.Store.ExportSource
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Scheduler
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.SourceManager

  # `asked` are the arenas that ask again, with their domain, and `tried` the level
  # at which an arena did. `disturbed` are those whose refusal did not count.
  # `blocked` is what an arena that waits for other work waits for, unless that is
  # work of its own run whose end the Store sees. `turns` is the arena of each domain
  # that others gave way to, with how many executions may be at work, and `yielded` are
  # those others, until they close. `version` counts the waits that begin or end, and
  # `check` is what the pass through the mailbox must leave as it was.
  defstruct waits: %{},
            capped: %{},
            asked: %{},
            tried: %{},
            disturbed: MapSet.new(),
            blocked: %{},
            turns: %{},
            yielded: MapSet.new(),
            check: nil,
            version: 0

  @doc """
  Registers that the execution of `lease` waits. With `press?`, it has waited long,
  and `restart` is the point from which its job can run again. It does not wait, but
  asks again, when sources that no job needs gave way.
  """
  def register(state, lease, worker, ref, flags) do
    with true <- Shared.resource_execution_current?(state, lease, worker),
         %{arena: arena} <- state.executions[lease],
         %{open?: true, run: run} <- state.resources.arenas[arena] do
      case SourceManager.relieve_wait(state, run) do
        {true, state} ->
          {:retry, state}

        {false, state} ->
          wait(state, lease, arena, run, Map.merge(flags, %{worker: worker, ref: ref}))
      end
    else
      _ -> {{:error, :stale}, state}
    end
  end

  defp wait(state, lease, arena, run, %{press?: press?} = flags) do
    state = leave(state, arena)
    ancestors = ancestors(state, state.executions[lease].observer)
    state = Enum.reduce(ancestors, state, &block(&2, &1, {:child, run}))
    resources = Resources.await(state.resources, arena)
    resources = if press?, do: Resources.press(resources, arena), else: resources
    wait = Map.take(flags, [:worker, :ref, :restart])
    wait = Map.merge(wait, %{run: run, ancestors: ancestors, woken?: false})
    credit = state.credit

    credit = %{
      credit
      | waits: Map.put(credit.waits, arena, wait),
        capped: cap(credit.capped, state.resources, run, 1),
        asked: Map.delete(credit.asked, arena),
        version: credit.version + 1
    }

    {:ok, %{state | resources: resources, credit: credit}}
  end

  @doc "Ends the wait of `lease`, whose request was answered or given up."
  def finish(state, lease, worker) do
    case state.executions[lease] do
      %{worker: ^worker, arena: arena} -> drop(state, arena)
      _ -> state
    end
  end

  @doc "Forgets the wait of an arena that closes."
  def drop(state, arena) do
    state = state |> leave(arena) |> untry(arena)
    credit = state.credit
    disturbed = MapSet.delete(credit.disturbed, arena)
    %{state | credit: %{credit | asked: Map.delete(credit.asked, arena), disturbed: disturbed}}
  end

  @doc """
  Marks `arena`, which waits for other work. `reason` names what it waits for, when
  that can go on while the arena's own run waits:

    * `{:child, run}` - an execution of `run` that its callback runs, and that waits
      for credit;
    * `{:begin, pid, deadline, run, free}` - a process that was refused to begin an
      execution of `run` when `free` bytes were free;
    * `{:target, id}` - the outcome of a job;
    * `{:source, run, representation, lease}` - an export source whose owner has no
      room for another waiter.
  """
  def block(state, arena, reason \\ nil) do
    credit = state.credit
    blocked = if reason, do: Map.put(credit.blocked, arena, reason), else: credit.blocked
    credit = %{credit | blocked: blocked, version: credit.version + 1}
    %{state | resources: Resources.block(state.resources, arena), credit: credit}
  end

  @doc "Ends the mark that `block/3` made."
  def unblock(state, arena) do
    credit = state.credit
    credit = %{credit | blocked: Map.delete(credit.blocked, arena), version: credit.version + 1}
    %{state | resources: Resources.unblock(state.resources, arena), credit: credit}
  end

  @doc """
  Notes that `pid` makes `request`, so its execution does not wait now. One that
  drops what a refused request held still waits for other work.
  """
  def active(%{resources: %{tally: %{waiting: 0}}} = state, _pid, _request), do: state

  def active(state, pid, request) do
    with lease when not is_nil(lease) <- state.execution_workers[pid],
         %{arena: arena} <- state.executions[lease] do
      cond do
        is_map_key(state.credit.waits, arena) -> state |> leave(arena) |> untry(arena)
        releases?(request) -> state
        true -> unblock(state, arena)
      end
    else
      _ -> state
    end
  end

  defp releases?({:release_resource, _receipt, _lease, _holder}), do: true
  defp releases?({:resources, _authority, [], _release}), do: true
  defp releases?({:end_credit_wait, _lease}), do: true
  defp releases?(_request), do: false

  @doc "What `settle/2` compares a turn's end with."
  def observe(state, pid \\ nil)

  def observe(%{credit: %{asked: asked}} = state, _pid) when map_size(asked) == 0,
    do: {state.resources.used, nil}

  def observe(%{credit: %{asked: asked}} = state, pid) do
    domains = asked |> Map.values() |> Enum.uniq()
    {state.resources.used, {pid, Map.new(domains, &{&1, level(state, &1)})}}
  end

  @doc "Wakes the waits that this turn can have helped, and looks for a stall."
  def settle(%{credit: %{waits: waits, asked: asked}} = state, _before)
      when map_size(waits) == 0 and map_size(asked) == 0,
      do: state

  def settle(state, {used, turn}) do
    state = state |> disturb(turn) |> wake(used)

    with domain when not is_nil(domain) <- Enum.find(stalled(state), &decides?(state, &1)),
         check = {domain, level(state, domain), state.credit.version},
         false <- match?({_ref, ^check}, state.credit.check) do
      ref = make_ref()
      send(self(), {:credit_stalled, ref})
      %{state | credit: %{state.credit | check: {ref, check}}}
    else
      _ -> state
    end
  end

  @doc "Takes the next step of a stall, unless something changed since `ref` was sent."
  def confirm(%{credit: %{check: {ref, {domain, level, version}}} = credit} = state, ref) do
    state = %{state | credit: %{credit | check: nil}}

    if credit.version == version and domain in stalled(state) and level(state, domain) == level and
         decides?(state, domain),
       do: step(state, domain, level),
       else: state
  end

  def confirm(state, _ref), do: state

  @doc """
  Whether nothing but open arenas can release credit in `domain`: the Store has
  no release left to make, no write holds its payload, and no worker is before or
  after the execution of its claim.
  """
  def quiet?(state, domain) do
    not (state.source_cache_scheduled? or state.source_cache_refund_scheduled? or
           state.scheduler_scheduled? or state.export_scheduled? or state.retiring_scheduled? or
           state.disposal_scheduled?) and
      MapSet.size(state.draining_holders) == 0 and Ring.size(state.retiring_runs) == 0 and
      Ring.size(state.retiring_queues) == 0 and settled?(state, domain) and
      Enum.all?(state.exports, fn {run, export} ->
        outside?(domain, run) or map_size(export.custody) == 0
      end) and
      Enum.all?(state.scheduler_workers, &claim_waits?(state, domain, &1))
  end

  # A worker that waits to begin holds nothing that it could release.
  defp claim_waits?(state, domain, {claim, %{job: %{authority: {scope, generation, _}}} = record}) do
    outside?(domain, {scope, generation}) or is_map_key(record, :blocked) or
      open?(state, state.executions[state.execution_claims[claim]])
  end

  defp open?(state, %{arena: arena}), do: match?(%{open?: true}, state.resources.arenas[arena])
  defp open?(_state, nil), do: false

  # Grants that a process other than the Store can settle.
  defp settled?(state, :store), do: settled?(state, :store, state.resources.tally)

  defp settled?(state, run) do
    case state.resources.runs[run] do
      nil -> true
      record -> settled?(state, run, record.tally)
    end
  end

  defp settled?(state, domain, tally) do
    case tally.pending - tally.open_pending do
      0 -> true
      pending -> pending == undelivered(state, domain)
    end
  end

  # The grants that only an execution which waits could still deliver.
  defp undelivered(state, domain) do
    grants =
      for arena <- waits(state, domain),
          %{executor: executor} = state.resources.arenas[arena],
          {receipt, holder} <- Resources.given(state.resources, arena, executor),
          not is_map_key(state.resource_relays, receipt) and idle?(holder),
          do: holder

    length(grants)
  end

  # What has been sent to a process is in its mailbox until the process looks at it,
  # and one that waits for an answer is still at what it looked at.
  defp idle?(pid) do
    case Process.info(pid, [:status, :message_queue_len, :current_function]) do
      [status: :waiting, message_queue_len: 0, current_function: {module, _, _}] -> module != :gen
      _ -> false
    end
  end

  # An execution that has died or lost its authority releases what it holds.
  defp held_by_waits?(state, domain) do
    Enum.all?(state.executions, fn {lease, %{arena: arena, worker: worker}} ->
      case state.resources.arenas[arena] do
        %{open?: true, run: run} ->
          outside?(domain, run) or
            (Shared.resource_execution_current?(state, lease, worker) and
               stuck?(state, domain, state.credit.blocked[arena]))

        _ ->
          true
      end
    end)
  end

  @doc "Whether what an arena waits for, as `block/3` names it, waits as well."
  def stuck?(_state, _domain, nil), do: true

  # What another run's wait needs can come from any run.
  def stuck?(_state, domain, {:child, run}), do: not outside?(domain, run)

  def stuck?(state, domain, {:begin, pid, deadline, run, free}) do
    not outside?(domain, {run[:scope], run[:generation]}) and Process.alive?(pid) and
      Crawler.Deadline.check(deadline) == :ok and not could_begin?(state, {run, free})
  end

  def stuck?(state, _domain, {:source, run, representation, lease}),
    do: ExportSource.full?(state, run, representation, lease)

  # A job of another run goes on whatever this run waits for.
  def stuck?(state, domain, {:target, id}) do
    case state.scheduler.frontier.jobs[id] do
      %{outcome: nil, job: job} = record ->
        not outside?(domain, Crawler.Frontier.run_key(job)) and
          job_stuck?(state, domain, record)

      _ ->
        false
    end
  end

  defp job_stuck?(state, _domain, %{status: {:running, claim}}),
    do: worker_stuck?(state, state.scheduler_workers[claim])

  defp job_stuck?(state, domain, %{status: {:waiting, {:representation, id}}, job: job}) do
    case state.scheduler.representations[id] do
      %{status: :pending, owner: owner} when owner != job.id ->
        stuck?(state, domain, {:target, owner})

      _ ->
        false
    end
  end

  # The crawl's own queue runs nothing more than its workers.
  defp job_stuck?(state, domain, %{status: :pending, job: %{authority: {_, _, queue}} = job})
       when is_pid(queue) do
    is_pid(Crawler.Job.option(job, :queue_owner)) and
      Enum.count(state.scheduler_workers, &works_for?(state, &1, queue, domain)) >=
        Crawler.Job.option(job, :workers)
  end

  defp job_stuck?(_state, _domain, _record), do: false

  defp works_for?(state, {_claim, %{job: job} = worker}, queue, domain) do
    elem(job.authority, 2) == queue and
      not outside?(domain, Crawler.Frontier.run_key(job)) and worker_stuck?(state, worker)
  end

  # The execution of a worker that has begun is asked about itself.
  defp worker_stuck?(_state, nil), do: false
  defp worker_stuck?(state, %{blocked: refused}), do: not could_begin?(state, refused)
  defp worker_stuck?(_state, _worker), do: true

  # It was refused when `free` bytes were free.
  defp could_begin?(state, {run, free}), do: ResourceManager.free(state, run) > free

  defp outside?(:store, _run), do: false
  defp outside?(domain, run), do: domain !== run

  defp decides?(state, domain), do: quiet?(state, domain) and held_by_waits?(state, domain)

  # The domains in which everything waits, the runs that their own cap limits first.
  defp stalled(%{credit: %{waits: waits}}) when map_size(waits) == 0, do: []

  defp stalled(state) do
    capped = for {run, _count} <- state.credit.capped, capped?(state, run), do: run
    if waiting?(state.resources.tally), do: capped ++ [:store], else: capped
  end

  # Only room under its own cap helps any wait of `run`.
  defp capped?(state, run) do
    waiting?(state.resources.runs[run].tally) and
      (
        ledger = ResourceManager.ledger(state)
        Enum.all?(waits(state, run), &Resources.run_bound?(ledger, &1))
      )
  end

  defp waiting?(tally), do: tally.waiting == tally.open

  # The waits for credit in `domain`, the oldest arena first.
  defp waits(state, domain) do
    arenas = for {arena, %{run: run}} <- state.credit.waits, not outside?(domain, run), do: arena
    Enum.sort_by(arenas, &state.resources.arenas[&1].order)
  end

  defp level(state, domain), do: Resources.level(ResourceManager.ledger(state), domain)

  defp step(state, domain, level) do
    waits = waits(state, domain)
    untried = Enum.filter(waits, &(state.credit.tried[&1] != level))

    case Enum.reject(waits, &state.resources.arenas[&1].pressed?) do
      [] when untried != [] -> ask(state, domain, level, untried)
      [] -> end_stall(state, domain, waits)
      unpressed -> press(state, unpressed)
    end
  end

  defp press(state, arenas) do
    resources = Enum.reduce(arenas, state.resources, &Resources.press(&2, &1))
    tried = Map.drop(state.credit.tried, arenas)
    credit = %{state.credit | tried: tried, version: state.credit.version + 1}
    %{state | resources: resources, credit: credit}
  end

  defp ask(state, domain, level, arenas) do
    case Enum.filter(arenas, &MapSet.member?(state.credit.disturbed, &1)) do
      [] -> Enum.reduce(arenas, state, &ask_one(&2, domain, level, &1))
      [arena | _] -> ask_one(state, domain, level, arena)
    end
  end

  defp ask_one(state, domain, level, arena) do
    notify(state.credit.waits[arena], :retry)
    state = leave(state, arena)
    credit = state.credit

    credit = %{
      credit
      | asked: Map.put(credit.asked, arena, domain),
        tried: Map.put(credit.tried, arena, level),
        disturbed: MapSet.delete(credit.disturbed, arena)
    }

    %{state | credit: credit}
  end

  defp end_stall(state, domain, waits) do
    key = {domain, level(state, domain), state.credit.version}

    case SourceManager.give_up(state, domain, key) do
      {:none, state} -> yield(state, domain, waits)
      {_found, state} -> state
    end
  end

  defp yield(state, domain, waits) do
    ledger = ResourceManager.ledger(state)
    bound? = &(domain == :store and Resources.run_bound?(ledger, &1))
    arena = Enum.find(waits, hd(waits), &(not bound?.(&1)))

    restarts? = &restartable?(state, state.credit.waits[&1])
    {first, younger} = Resources.turn(ledger, arena, restarts?)

    cond do
      younger != [] -> give_way(state, domain, first, younger)
      not state.resources.arenas[first].last? -> give_last(state, domain, first)
      match?([_, _ | _], waits) and restarts?.(first) -> give_way(state, domain, first, [first])
      true -> limit(state, Resources.yields(ledger, arena))
    end
  end

  defp give_last(state, domain, arena) do
    state = %{state | resources: Resources.give_last(state.resources, arena)}
    ask_one(state, domain, level(state, domain), arena)
  end

  defp limit(state, arenas) do
    Enum.reduce(arenas, state, fn arena, state ->
      notify(state.credit.waits[arena], :limit)
      drop(state, arena)
    end)
  end

  defp give_way(state, domain, first, arenas) do
    state = take_turn(state, domain, first, length(arenas))

    Enum.reduce(arenas, state, fn arena, state ->
      wait = state.credit.waits[arena]
      notify(wait, :restart)
      yielded = MapSet.put(state.credit.yielded, arena)
      state = drop(%{state | credit: %{state.credit | yielded: yielded}}, arena)
      restart(state, state.execution_workers[wait.worker], wait.restart)
    end)
  end

  @doc """
  Takes the authority of an execution, which then ends with
  `{:error, :representation_deferred}`, and lets its job run again. A direct fetch gives
  its claim up itself, and waits for its job.
  """
  def restart(state, lease, point) do
    %{opts: %{scheduler_claim: claim} = opts} = execution = state.executions[lease]
    own = own_response(state, execution)
    source = restart_source(state, execution, point)
    resumed = resumed(state, execution, point)
    {own, state} = hold_response(state, source, claim, own)
    Authority.revoke_execution(lease)
    scheduler = Scheduler.gave_way(state.scheduler, claim, source, own, resumed)
    state = %{state | scheduler: scheduler}

    case opts do
      %{queue: nil} ->
        execution = Map.put(execution, :direct_retry?, :credit)
        %{state | executions: Map.put(state.executions, lease, execution)}

      _ ->
        {:ok, scheduler} = Scheduler.restart(state.scheduler, claim)
        Shared.schedule_frontier(%{state | scheduler: scheduler})
    end
  end

  defp restart_source(state, %{opts: %{scheduler_claim: claim}} = execution, point) do
    cookies? = Map.get(execution, :saved_cookies?, false)
    own = own_response(state, execution)
    Scheduler.restart_source(state.scheduler, claim, point, cookies?, own)
  end

  defp own_response(state, execution) do
    with %{receipt: receipt} = response <- execution[:private_response],
         true <- Resources.holds?(state.resources, receipt, self()),
         do: response,
         else: (_ -> nil)
  end

  # The Store holds it for the job, as it holds a response that others can use.
  defp hold_response(state, source, claim, %{receipt: receipt} = own)
       when source in [:yield, :keep] do
    if Scheduler.holds_source?(state.scheduler, claim) do
      {nil, state}
    else
      adopted = Resources.adopt(state.resources, receipt, self())
      {:ok, state} = ResourceManager.transition(state, adopted)
      {own, ResourceManager.hold(state, receipt, :source)}
    end
  end

  defp hold_response(state, _source, _claim, _own), do: {nil, state}

  # A job whose request was under way has the rest of its attempt, and of its retries.
  defp resumed(state, execution, point) do
    %{job: job} = state.scheduler.claims[execution.opts.scheduler_claim]
    before = Map.get(state.scheduler.resumed, job, %{deadline: nil, retries: 0})
    retries = before.retries + max(Map.get(execution, :attempts, 0) - 1, 0)
    begun? = point != :start or retries > 0
    deadline = if begun?, do: execution.deadline, else: before.deadline
    %{deadline: deadline, retries: retries, order: state.resources.arenas[execution.arena].order}
  end

  # One that a callback waits for would begin again at once.
  defp restartable?(_state, %{restart: point, ancestors: ancestors})
       when point == nil or ancestors != [],
       do: false

  defp restartable?(state, %{restart: point, worker: worker}) do
    with lease when not is_nil(lease) <- state.execution_workers[worker],
         %{opts: %{scheduler_claim: _}} = execution <- state.executions[lease],
         do: restart_source(state, execution, point) != nil,
         else: (_ -> false)
  end

  # As many executions as gave way were too many, so half of them may be at work.
  defp take_turn(state, domain, arena, count) do
    working = working(state, domain)
    window = max(min(working - count, div(working, 2)), 1)
    full = with %{full: full} <- state.credit.turns[domain], do: full
    turn = %{arena: arena, window: window, full: max(full || 0, working), moved: now()}
    put_turns(state, %{domain => turn})
  end

  # The open arenas of `domain` that do not wait for other work.
  defp working(state, domain) do
    tally = tally(state, domain)
    tally.open - tally.waiting + length(waits(state, domain))
  end

  defp tally(state, :store), do: state.resources.tally

  defp tally(state, run) do
    case state.resources.runs[run] do
      %{tally: tally} -> tally
      nil -> %{open: 0, waiting: 0}
    end
  end

  @doc """
  Whether an execution of `run` may begin. Those that gave way do not take the place
  of the one that they gave way to while that one waits. After that, fewer executions
  than there were begin, and one more each time that as many have ended, until no
  work is left. One begins nevertheless when none has ended for a while, because one
  that is open can wait for it in a way that the Store does not see.
  """
  def begins(%{credit: %{turns: turns}} = state, _run) when map_size(turns) == 0,
    do: {true, state}

  def begins(state, run) do
    state = drop_ended_turns(state)
    turns = Enum.reject(state.credit.turns, fn {domain, _turn} -> outside?(domain, run) end)

    cond do
      Enum.all?(turns, &begins_beside?(state, &1)) -> {true, state}
      Enum.any?(turns, &moving?/1) -> {false, state}
      true -> {true, put_turns(state, Map.new(turns, &moved/1))}
    end
  end

  defp drop_ended_turns(%{credit: credit} = state) do
    turns = Map.reject(credit.turns, fn {domain, _turn} -> at_rest?(state, domain) end)
    %{state | credit: %{credit | turns: turns}}
  end

  # The one that asks may have asked before.
  defp at_rest?(state, domain) do
    tally(state, domain).open == 0 and
      Enum.count(state.scheduler_workers, fn {_claim, record} ->
        is_map_key(record, :blocked) and
          not outside?(domain, Crawler.Frontier.run_key(record.job))
      end) <= 1
  end

  defp begins_beside?(state, {domain, turn}),
    do: working(state, domain) < turn.window and not waits?(state.credit, turn.arena)

  @still 1_000

  defp moving?({_domain, turn}), do: now() - turn.moved < @still
  defp moved({domain, turn}), do: {domain, %{turn | moved: now()}}
  defp now, do: System.monotonic_time(:millisecond)

  defp put_turns(state, turns),
    do: %{state | credit: %{state.credit | turns: Map.merge(state.credit.turns, turns)}}

  defp waits?(credit, arena),
    do: is_map_key(credit.waits, arena) or is_map_key(credit.asked, arena)

  @doc "Notes that an arena of `run` closes."
  def close(%{credit: %{turns: turns, yielded: yielded} = credit} = state, arena, run) do
    cond do
      arena in yielded ->
        %{state | credit: %{credit | yielded: MapSet.delete(yielded, arena)}}

      map_size(turns) == 0 ->
        state

      true ->
        widen_turns(state, run)
    end
  end

  defp widen_turns(state, run) do
    turns =
      for {domain, turn} <- state.credit.turns,
          turn = if(outside?(domain, run), do: turn, else: widen(turn)),
          turn.window < turn.full,
          into: %{},
          do: {domain, turn}

    %{state | credit: %{state.credit | turns: turns}}
  end

  defp widen(turn), do: %{turn | window: turn.window + 1 / turn.window, moved: now()}

  defp disturb(state, nil), do: state

  defp disturb(state, {pid, before}) do
    Enum.reduce(state.credit.asked, state, fn {arena, domain}, state ->
      if undisturbed?(state, arena, domain, pid, before),
        do: state,
        else: disturb_one(state, arena)
    end)
  end

  defp disturb_one(state, arena) do
    disturbed = MapSet.put(state.credit.disturbed, arena)
    untry(%{state | credit: %{state.credit | disturbed: disturbed}}, arena)
  end

  defp undisturbed?(_state, _arena, _domain, nil, _before), do: true

  # What another execution holds for a moment can be what refuses an arena that
  # asks. So can, for one that its run's cap limits, the Store's budget.
  defp undisturbed?(state, arena, domain, pid, before) do
    if state.resources.arenas[arena].lease == state.execution_workers[pid],
      do: domain == :store or Resources.run_bound?(ResourceManager.ledger(state), arena),
      else: level(state, domain) == before[domain]
  end

  defp untry(state, arena),
    do: %{state | credit: %{state.credit | tried: Map.delete(state.credit.tried, arena)}}

  # A large release can pay for any wait; small ones are found by asking again.
  defp wake(state, used) do
    if used - state.resources.used >= Resources.small(state.resources),
      do: %{state | credit: %{state.credit | waits: wake_all(state.credit.waits)}},
      else: state
  end

  defp wake_all(waits) do
    Map.new(waits, fn {arena, wait} ->
      if not wait.woken?, do: notify(wait, :retry)
      {arena, %{wait | woken?: true}}
    end)
  end

  defp notify(%{worker: worker, ref: ref}, reply), do: send(worker, {:crawler_credit, ref, reply})

  defp leave(state, arena) do
    case Map.pop(state.credit.waits, arena) do
      {nil, _} ->
        state

      {wait, waits} ->
        resources = Resources.granted(state.resources, arena)
        capped = cap(state.credit.capped, resources, wait.run, -1)
        credit = %{state.credit | waits: waits, capped: capped}
        credit = %{credit | version: credit.version + 1}

        Enum.reduce(
          wait.ancestors,
          %{state | resources: resources, credit: credit},
          &unblock(&2, &1)
        )
    end
  end

  # How many waits each run has whose cap is below the Store's.
  defp cap(capped, resources, run, change) do
    count = Map.get(capped, run, 0) + change

    cond do
      change > 0 and resources.runs[run].limit >= resources.limit -> capped
      count > 0 -> Map.put(capped, run, count)
      true -> Map.delete(capped, run)
    end
  end

  @doc """
  The arenas of the executions whose callbacks run the one that `observer` started.
  They hold what they have until it ends.
  """
  def ancestors(state, observer) do
    with lease when not is_nil(lease) <- state.execution_workers[observer],
         %{arena: arena, observer: observer} <- state.executions[lease],
         do: [arena | ancestors(state, observer)],
         else: (_ -> [])
  end
end

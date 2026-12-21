defmodule Crawler.Store.CreditWaits do
  @moduledoc false
  # The executions that wait for credit, and the decision that a wait cannot end.
  #
  # An execution whose request the ledger refused registers its wait, and asks
  # again from time to time while other work goes on. The Store decides from its
  # state alone when nothing else can help: every open arena of a domain waits,
  # for credit or for the result of another one, and nothing that the Store knows
  # of can still release credit (`quiet?/2`). A domain is the whole Store, or one
  # run that waits for room under its own cap.
  #
  # A domain that stalls goes through these steps. Each follows a pass through
  # the Store's mailbox that changed nothing, so what was sent before it has
  # arrived:
  #
  #   1. The waits may draw into the margin that large growth otherwise leaves.
  #   2. Every wait asks again, until all have been refused at this level. A
  #      refusal does not count when another execution changed the level
  #      meanwhile; the wait then asks alone.
  #   3. The caches that no execution uses are given up, and the sources that no
  #      job needs. Each turn looks at some of them.
  #   4. The oldest wait has its turn: the jobs of younger ones that can run
  #      again give way to it. For a time, fewer executions begin (`begins/2`).
  #   5. When no job can give way, the oldest wait may draw all that is left.
  #   6. Its own job gives way, if it can run again and it does not wait alone.
  #   7. The waits that `Crawler.Store.Resources.yields/2` names get the limit.
  #
  # Whatever changes the level starts the steps again, so a wait only gets the
  # limit when its request was refused with all that can be released already
  # released.

  alias Crawler.Store.Authority
  alias Crawler.Store.CreditLedger
  alias Crawler.Store.ExportSource
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Scheduler
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.SourceManager

  @still 1_000

  # `asked` are the arenas that ask again, with their domain, and `tried` the level
  # at which an arena did. `disturbed` are those whose refusal did not count.
  # `blocked` is what an arena that waits for other work waits for, unless that is
  # work of its own run whose end the Store sees. `turns` is the arena of each domain
  # that others gave way to, with how many executions may be at work, and `yielded` are
  # those others, until they close. `version` counts the waits that begin or end, and
  # `check` is what the pass through the mailbox must leave as it was.
  defstruct waits: %{},
            pre_waiters: %{},
            pre_monitors: %{},
            refusals: %{},
            release_epoch: 0,
            released_since_wake: 0,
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
  Records whether `pid` received `:credit_busy` at the current release epoch.
  """
  def note_reply(%{credit: %{refusals: refusals} = credit} = state, pid, {:error, :credit_busy})
      when is_pid(pid) do
    if Map.get(refusals, pid) == :pending_retry do
      %{state | credit: %{credit | refusals: Map.put(refusals, pid, :retry)}}
    else
      refusals = if map_size(refusals) >= 1_024, do: %{}, else: refusals
      %{state | credit: %{credit | refusals: Map.put(refusals, pid, credit.release_epoch)}}
    end
  end

  def note_reply(%{credit: %{refusals: refusals}} = state, pid, _reply)
      when is_pid(pid) and is_map_key(refusals, pid) do
    %{state | credit: %{state.credit | refusals: Map.delete(refusals, pid)}}
  end

  def note_reply(state, _pid, _reply), do: state

  @doc """
  Marks `pid` to retry immediately on its next wait registration, because this
  turn freed or scanned for credit on its behalf.
  """
  def note_retry(state, pid) when is_pid(pid) do
    credit = state.credit
    refusals = if map_size(credit.refusals) >= 1_024, do: %{}, else: credit.refusals
    %{state | credit: %{credit | refusals: Map.put(refusals, pid, :pending_retry)}}
  end

  @doc """
  Registers that the execution of `lease` waits (or a pre-lease caller when
  `lease` is `nil`). Replies `:retry` immediately if credit was released between
  the caller's `:credit_busy` refusal and this registration.
  """
  def register(state, lease, worker, ref, flags) do
    {stale_refusal?, state} = consume_refusal(state, worker)

    if stale_refusal? do
      {:retry, state}
    else
      do_register(state, lease, worker, ref, flags)
    end
  end

  defp do_register(state, nil, worker, ref, _flags) do
    state = state |> drop_ended_turns() |> drop_pre_waiter_for_worker(worker)
    monitor = Process.monitor(worker)
    credit = state.credit
    waiter = %{worker: worker, ref: ref, monitor: monitor}

    credit = %{
      credit
      | pre_waiters: Map.put(credit.pre_waiters, ref, waiter),
        pre_monitors: Map.put(credit.pre_monitors, monitor, ref)
    }

    {{:ok, pre_wait_timeout(state)}, %{state | credit: credit}}
  end

  defp do_register(state, lease, worker, ref, flags) do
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

  defp consume_refusal(%{credit: credit} = state, worker) do
    case Map.pop(credit.refusals, worker) do
      {nil, _refusals} ->
        {false, state}

      {flag, refusals} when flag in [:retry, :pending_retry] ->
        {true, %{state | credit: %{credit | refusals: refusals}}}

      {epoch, refusals} ->
        {epoch != credit.release_epoch, %{state | credit: %{credit | refusals: refusals}}}
    end
  end

  defp pre_wait_timeout(%{credit: %{turns: turns}, scheduler: %{pinned: pinned}})
       when map_size(turns) == 0 and map_size(pinned) == 0,
       do: :infinity

  defp pre_wait_timeout(%{credit: %{turns: turns}, scheduler: %{pinned: pinned}}) do
    turn_wait =
      if map_size(turns) == 0 do
        :infinity
      else
        current = now()

        turns
        |> Map.values()
        |> Enum.map(fn %{moved: moved} -> max(@still - (current - moved), 1) end)
        |> Enum.min()
      end

    cond do
      map_size(pinned) > 0 -> min(turn_wait, 250)
      is_integer(turn_wait) -> min(turn_wait, 250)
      true -> :infinity
    end
  end

  defp drop_pre_waiter_for_worker(%{credit: %{pre_waiters: waiters}} = state, _worker)
       when map_size(waiters) == 0,
       do: state

  defp drop_pre_waiter_for_worker(state, worker) do
    case Enum.find(state.credit.pre_waiters, fn {_ref, waiter} -> waiter.worker == worker end) do
      {ref, _waiter} -> finish_pre_waiter(state, ref)
      nil -> state
    end
  end

  def finish_pre_waiter(%{credit: credit} = state, ref) do
    case Map.pop(credit.pre_waiters, ref) do
      {nil, _waiters} ->
        state

      {%{monitor: monitor}, waiters} ->
        Process.demonitor(monitor, [:flush])

        credit = %{
          credit
          | pre_waiters: waiters,
            pre_monitors: Map.delete(credit.pre_monitors, monitor)
        }

        %{state | credit: credit}
    end
  end

  def pre_waiter_down(%{credit: credit} = state, monitor, pid) do
    state =
      if is_map_key(credit.refusals, pid),
        do: %{state | credit: %{state.credit | refusals: Map.delete(state.credit.refusals, pid)}},
        else: state

    case Map.pop(state.credit.pre_monitors, monitor) do
      {nil, _monitors} ->
        state

      {ref, monitors} ->
        credit = %{
          state.credit
          | pre_monitors: monitors,
            pre_waiters: Map.delete(state.credit.pre_waiters, ref)
        }

        %{state | credit: credit}
    end
  end

  defp wait(state, lease, arena, run, %{press?: press?} = flags) do
    newly_pressed? = press? and not state.resources.arenas[arena].pressed?
    state = leave(state, arena)

    if newly_pressed? do
      resources = state.resources |> Resources.press(arena) |> Resources.granted(arena)

      credit = %{
        state.credit
        | asked: Map.delete(state.credit.asked, arena),
          tried: Map.delete(state.credit.tried, arena),
          version: state.credit.version + 1
      }

      {:retry, %{state | resources: resources, credit: credit}}
    else
      register_arena_wait(state, lease, arena, run, flags)
    end
  end

  defp register_arena_wait(state, lease, arena, run, %{press?: press?} = flags) do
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
  defdelegate drop(state, arena), to: CreditLedger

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
  defdelegate block(state, arena, reason \\ nil), to: CreditLedger

  @doc "Ends the mark that `block/3` made."
  defdelegate unblock(state, arena), to: CreditLedger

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
  defp releases?({:end_credit_wait, _lease, _ref}), do: true
  defp releases?(_request), do: false

  @doc "What `settle/2` compares a turn's end with."
  def observe(state, pid \\ nil)

  def observe(
        %{credit: %{asked: asked, waits: waits, pre_waiters: pre, refusals: refusals}},
        _pid
      )
      when map_size(asked) == 0 and map_size(waits) == 0 and map_size(pre) == 0 and
             map_size(refusals) == 0,
      do: :idle

  def observe(%{credit: %{asked: asked}} = state, _pid) when map_size(asked) == 0,
    do: {total_used(state), state.resources.open_arenas, nil}

  def observe(%{credit: %{asked: asked}} = state, pid) do
    domains = asked |> Map.values() |> Enum.uniq()

    {total_used(state), state.resources.open_arenas,
     {pid, Map.new(domains, &{&1, level(state, &1)})}}
  end

  @doc "Wakes the waits that this turn can have helped, and looks for a stall."
  def settle(state, :idle), do: state

  def settle(
        %{credit: %{waits: waits, asked: asked, pre_waiters: pre, refusals: refusals}} = state,
        _before
      )
      when map_size(waits) == 0 and map_size(asked) == 0 and map_size(pre) == 0 and
             map_size(refusals) == 0,
      do: state

  def settle(state, {used, open_arenas, turn}) do
    state = state |> disturb(turn) |> wake(used, open_arenas)

    if map_size(state.credit.waits) == 0 and map_size(state.credit.asked) == 0 do
      state
    else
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
  end

  defp total_used(state), do: state.resources.used + ResourceManager.external_bytes(state)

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
  defdelegate quiet?(state, domain), to: CreditLedger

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

  defp outside?(domain, run), do: CreditLedger.outside?(domain, run)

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
  defp waits(state, domain), do: CreditLedger.waits(state, domain)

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

  defp moving?({_domain, turn}), do: now() - turn.moved < @still
  defp moved({domain, turn}), do: {domain, %{turn | moved: now()}}
  defp now, do: System.monotonic_time(:millisecond)

  defp put_turns(state, turns),
    do: %{state | credit: %{state.credit | turns: Map.merge(state.credit.turns, turns)}}

  defp waits?(credit, arena),
    do: is_map_key(credit.waits, arena) or is_map_key(credit.asked, arena)

  @doc "Notes that an arena of `run` closes."
  defdelegate close(state, arena, run), to: CreditLedger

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

  defp untry(state, arena), do: CreditLedger.untry(state, arena)

  # Any memory release or arena closure increments `release_epoch` and wakes
  # pre-lease waiters; leased waits wake once cumulative releases since the last
  # wake reach `Resources.small/1` or an arena closes.
  defp wake(state, used, open_arenas) do
    current = total_used(state)
    released = max(used - current, 0)
    arena_closed? = state.resources.open_arenas < open_arenas

    if released > 0 or arena_closed? do
      credit = state.credit
      cumulative = credit.released_since_wake + released
      wake_leased? = arena_closed? or cumulative >= Resources.small(state.resources)
      waits = if wake_leased?, do: wake_all(credit.waits), else: credit.waits
      next_released = if wake_leased?, do: 0, else: cumulative
      {pre_waiters, pre_monitors} = wake_pre_waiters(credit.pre_waiters, credit.pre_monitors)

      %{
        state
        | credit: %{
            credit
            | waits: waits,
              pre_waiters: pre_waiters,
              pre_monitors: pre_monitors,
              release_epoch: credit.release_epoch + 1,
              released_since_wake: next_released
          }
      }
    else
      state
    end
  end

  defp wake_pre_waiters(waiters, monitors) when map_size(waiters) == 0, do: {waiters, monitors}

  defp wake_pre_waiters(waiters, _monitors) do
    Enum.each(waiters, fn {_ref, %{monitor: monitor} = waiter} ->
      Process.demonitor(monitor, [:flush])
      notify(waiter, :retry)
    end)

    {%{}, %{}}
  end

  defp wake_all(waits) do
    Map.new(waits, fn {arena, wait} ->
      if not wait.woken?, do: notify(wait, :retry)
      {arena, %{wait | woken?: true}}
    end)
  end

  defp notify(%{worker: worker, ref: ref}, reply), do: send(worker, {:crawler_credit, ref, reply})

  defp leave(state, arena), do: CreditLedger.leave(state, arena)

  defp cap(capped, resources, run, change), do: CreditLedger.cap(capped, resources, run, change)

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

defmodule Crawler.Store.Server.Completion do
  @moduledoc false

  # Job completion: settles a scheduler claim and applies its page, alias,
  # and settlement effects. Owns `scheduler_workers` entries as they complete.

  alias Crawler.Fetcher.Requester
  alias Crawler.Job
  alias Crawler.Store.DB
  alias Crawler.Store.ExportRun
  alias Crawler.Store.PageCandidates
  alias Crawler.Store.Server.Pages
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.Settlements
  alias Crawler.Store.SourceManager

  def replay_terminal(state, claim, job) do
    {:ok, outcome, reuse} =
      Crawler.Store.Scheduler.terminal(state.scheduler, job.representation_id)

    {valid?, state} = Shared.reusable_source(state, reuse, Job.options(job))

    if valid? do
      state = %{
        state
        | scheduler_workers: Map.put(state.scheduler_workers, claim, %{worker: self(), job: job})
      }

      {:ok, state} = complete_worker_claim(state, claim, outcome, :completion, self())

      scheduler = Crawler.Store.Scheduler.release(state.scheduler, claim)

      {{:terminal, outcome},
       %{
         state
         | scheduler: scheduler,
           scheduler_workers: Map.delete(state.scheduler_workers, claim)
       }}
    else
      scheduler =
        state.scheduler
        |> Crawler.Store.Scheduler.invalidate(job.representation_id)
        |> Crawler.Store.Scheduler.park(claim)

      {:empty, %{state | scheduler: scheduler}}
    end
  end

  def claimed_options(scheduler, job, claim, mode) do
    job
    |> Job.options()
    |> Map.merge(%{
      target_handle: job.id,
      scheduler_claim: claim,
      prepared_request: job |> Job.prepared_request() |> Requester.attach(),
      scheduler_mode: mode,
      scheduler_kind: job.kind,
      representation_id: job.representation_id
    })
    |> resume(scheduler.resumed[job.id])
  end

  defp resume(opts, nil), do: opts

  defp resume(opts, resumed) do
    opts = Map.put(opts, :credit_resumed, resumed)
    if resumed.deadline, do: Map.put(opts, :crawler_deadline, resumed.deadline), else: opts
  end

  # Completes `claim` when `worker` holds it.
  def complete_worker_claim(state, claim, outcome, origin, worker) do
    case state.scheduler_workers[claim] do
      %{worker: ^worker} -> {:ok, complete_scheduler_claim(state, claim, outcome, origin)}
      _ -> {{:error, :stale}, state}
    end
  end

  def complete_scheduler_claim(state, claim, outcome, origin) do
    case state.scheduler_workers[claim] do
      %{job: job} ->
        case Crawler.Store.Scheduler.complete(state.scheduler, claim, outcome, origin) do
          {:ok, scheduler} ->
            state = %{state | scheduler: scheduler}
            state = complete_job_effects(state, claim, job, outcome)
            Shared.schedule_frontier(state)

          {:stale, scheduler} ->
            %{state | scheduler: scheduler}
        end

      _ ->
        state
    end
  end

  defp complete_job_effects(state, claim, job, outcome) do
    {scope, generation, queue} = job.authority

    state =
      if outcome.status == :limited,
        do: Shared.stop_at_job_limit(state, job, outcome.reason),
        else: state

    state = ExportRun.document(state, {scope, generation}, job, outcome)

    if Crawler.Job.Outcome.uncounted?(outcome) and
         Shared.current_work?(state, nil, scope, generation, queue) do
      DB.update({job.logical_key, scope}, fn page ->
        %{page | opts: Map.put(page.opts || %{}, :count_page, false)}
      end)
    end

    state = PageCandidates.complete(state, claim, job)
    state = Pages.count_landing(state, claim, job)
    state = Pages.consume_completed_alias(state, claim, job)
    state = Pages.cleanup_terminal_page(state, job)
    state = Settlements.claim_finished(state, claim)
    state = SourceManager.relieve(state, {scope, generation})

    if Map.has_key?(state.scopes, scope), do: Pages.settle_scope_work(state, scope), else: state
  end

  def reattempt_representation(state, job, id) do
    opts = Job.options(job)

    {{:ok, observation}, state} =
      Crawler.Store.CookieProof.validate(
        state,
        opts.scope,
        opts.generation,
        opts,
        opts[:cookie_proof]
      )

    scheduler =
      Crawler.Store.Scheduler.reattempt(state.scheduler, id, observation.proof)

    state = %{state | scheduler: scheduler}

    case Crawler.Frontier.outcome(scheduler.frontier, id) do
      %{status: :limited, reason: reason} ->
        Shared.stop_at_job_limit(state, job, reason)

      _ ->
        state
    end
  end
end

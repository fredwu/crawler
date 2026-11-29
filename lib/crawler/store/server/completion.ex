defmodule Crawler.Store.Server.Completion do
  @moduledoc false

  # Job completion: settles a scheduler claim and applies its page, alias,
  # and settlement effects. Owns `scheduler_workers` entries as they complete.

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

    {valid?, state} = Shared.reusable_source(state, reuse, job.opts)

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

  def claimed_options(job, claim, mode),
    do:
      Map.merge(job.opts, %{
        target_handle: job.id,
        scheduler_claim: claim,
        prepared_request: job.prepared_request,
        scheduler_mode: mode,
        scheduler_kind: job.kind,
        representation_id: job.representation_id
      })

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

    state =
      if outcome.status == :succeeded and page?(outcome, job),
        do: ExportRun.document(state, {scope, generation}, job),
        else: state

    if outcome.reason == :control_document and
         Shared.current_work?(state, nil, scope, generation, queue) do
      DB.update({job.logical_key, scope}, fn page ->
        %{page | opts: Map.put(page.opts || %{}, :count_page, false)}
      end)
    end

    state = PageCandidates.complete(state, claim, job)
    state = Pages.consume_completed_alias(state, claim, job)
    state = Pages.cleanup_terminal_page(state, job)
    state = Settlements.claim_finished(state, claim)
    state = SourceManager.relieve(state, {scope, generation})

    if Map.has_key?(state.scopes, scope), do: Pages.settle_scope_work(state, scope), else: state
  end

  # The parser finds that a page is a sitemap or a feed. A job that counts no page
  # has that outcome whatever it is.
  defp page?(%{reason: :control_document}, job), do: job.opts[:count_page] == false
  defp page?(_outcome, _job), do: true

  def reattempt_representation(state, job, id) do
    opts = job.opts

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

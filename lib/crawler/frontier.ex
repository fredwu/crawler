defmodule Crawler.Frontier do
  @moduledoc false

  alias Crawler.Frontier.Admission
  alias Crawler.Frontier.Claims
  alias Crawler.Frontier.Core
  alias Crawler.Frontier.Maintenance
  alias Crawler.Frontier.Retirement
  alias Crawler.Frontier.Ring
  alias Crawler.Frontier.Sharing
  alias Crawler.Job.Outcome
  alias Crawler.Limits

  defstruct limits: nil,
            runs: %{},
            queues: %{},
            queue_runs: %{},
            queue_jobs: %{},
            retired_queue_jobs: %{},
            wakeups: Ring.new(),
            jobs: %{},
            identities: %{},
            representations: %{},
            representation_counts: %{},
            representation_count: 0,
            claims: %{},
            pending: 0,
            metadata_bytes: 0,
            active_metadata_bytes: 0,
            payload_bytes: 0,
            limited: %{},
            stats: %{selected: 0, settled: 0, group_updates: 0, retired: 0}

  defdelegate claim_bytes, to: Core
  defdelegate sharer_bytes, to: Sharing

  @doc "What the Store keeps of a job that ran, beside what the frontier has of it."
  defdelegate page_bytes(job), to: Core

  def new(opts \\ %{}), do: %__MODULE__{limits: Limits.validate!(opts)}

  defdelegate admit(state, job, identity, charge), to: Admission

  @doc "The job of a run that answers for `identity`, or `nil`."
  defdelegate identified(state, key, identity, kind), to: Admission

  @doc "Charges what the Store keeps for a run until it forgets it."
  defdelegate hold(state, key, bytes), to: Admission

  @doc """
  Gives a waiting job another identity, with the options and the request that the
  new one is for. `payload` is what those two take.
  """
  defdelegate rebind(state, id, identity, opts, prepared \\ nil, payload \\ nil), to: Admission

  defdelegate seed(state, key, logical, succeeded?), to: Maintenance

  @doc """
  Counts two pages of a run as one: a redirect, which `claim` completed, and the
  page that it ended at. A page that is not counted yet is taken as counted. A
  claim that did not earn the count of its page changes nothing.
  """
  defdelegate count_once(state, key, claim, logical, landing), to: Maintenance

  defdelegate reset_completed(state, key), to: Maintenance

  @doc "Resets the completed-page count of every active run."
  defdelegate reset_completed(state), to: Maintenance

  @doc """
  The completed-page count of one run. This is the crawl's only page counter;
  `:max_pages` is enforced against it.
  """
  defdelegate completed(state, key), to: Maintenance

  @doc "Counts `count` completed pages in an active run, without a job."
  defdelegate add_completed(state, key, count), to: Maintenance

  @doc """
  Starts run `to` with the completed-page count of run `from`, so a scope keeps
  its count when its generation rotates.
  """
  defdelegate carry_completed(state, from, to), to: Maintenance

  defdelegate checkout(state, queue, budget \\ 64), to: Claims
  defdelegate claim_target(state, id), to: Claims
  defdelegate complete(state, claim, outcome), to: Claims
  defdelegate release(state, claim), to: Claims
  defdelegate wait(state, id, dependency), to: Claims
  defdelegate resume(state, id, kind \\ nil), to: Claims
  defdelegate settle_job(state, id, outcome), to: Claims
  defdelegate park_claim(state, claim, dependency), to: Claims
  defdelegate take_wakeups(state, batch \\ 64), to: Claims
  defdelegate ready?(state, queue), to: Claims
  defdelegate ready_count(state, queue), to: Claims
  defdelegate settle_batch(state, key, batch \\ 64), to: Maintenance
  defdelegate await_notification(state, id), to: Claims
  defdelegate acknowledge_notification(state, id), to: Claims
  defdelegate retry_unsuccessful(state, target), to: Admission

  def counts(state, key) do
    run = Map.get(state.runs, key, Core.new_run())
    %{completed: run.completed, reserved: run.reserved, controls: run.controls}
  end

  def pending(state), do: state.pending

  def pending(state, key) do
    case state.runs[key] do
      nil -> 0
      run -> run.pending
    end
  end

  def queue_pending(state, key, queue) do
    case state.runs[key] do
      nil -> 0
      run -> Map.get(run.queue_pending, queue, 0)
    end
  end

  def inflight(state, key) do
    case state.runs[key] do
      nil -> 0
      run -> Ring.size(run.claims)
    end
  end

  def bytes(state) do
    %{
      metadata: state.metadata_bytes,
      payload: state.payload_bytes
    }
  end

  def bytes(state, key) do
    run = Map.get(state.runs, key, Core.new_run())
    Map.take(run, [:metadata_bytes, :payload_bytes])
  end

  def outcome(state, id) do
    case state.jobs[id] do
      nil -> nil
      record -> record.outcome
    end
  end

  defdelegate run_key(job), to: Core

  def retire_run(state, key, outcome \\ Outcome.new(:cancelled, :run_retired), dispose? \\ true),
    do: Retirement.retire_run(state, key, outcome, dispose?)

  defdelegate retire_queue(state, queue), to: Retirement
  defdelegate retire_queue_batch(state, token, batch \\ 32), to: Retirement
  defdelegate retire_claims_batch(state, key, batch \\ 64), to: Retirement
  defdelegate maintain_batch(state, key, batch \\ 64), to: Maintenance
  defdelegate dispose_batch(state, key, batch \\ 64), to: Retirement
end

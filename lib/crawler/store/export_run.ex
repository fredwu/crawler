defmodule Crawler.Store.ExportRun do
  @moduledoc false

  alias Crawler.Store.ExportRun.Custody
  alias Crawler.Store.ExportRun.Finalizer
  alias Crawler.Store.ExportRun.Lifecycle
  alias Crawler.Store.ExportRun.Refresh
  alias Crawler.Store.ExportRun.Shared
  alias Crawler.Store.ExportRun.Staging

  # Lifecycle: status, creation, limits, CSS tracking, filesystem, and retirement
  defdelegate status(state, opts, paused?), to: Lifecycle
  defdelegate retired_status(state, opts, paused?), to: Lifecycle
  defdelegate css_revision(state, key, group, revision, credit), to: Lifecycle
  defdelegate css_committed(state, key), to: Lifecycle
  defdelegate reserve_settlement(state, run, target), to: Lifecycle
  defdelegate prepare(state, opts), to: Lifecycle
  defdelegate commit_admission(state, opts), to: Lifecycle
  defdelegate merge_admission(retired, candidate, key), to: Lifecycle
  defdelegate arm(state, opts, job, epoch), to: Lifecycle
  defdelegate automatic_pending?(state, scope), to: Lifecycle
  defdelegate filesystem(state, opts, epoch, reference, receipt), to: Lifecycle
  defdelegate activate(state, key, nonce, pid), to: Lifecycle
  defdelegate acquired(state, nonce, pid, result), to: Lifecycle
  defdelegate down(state, monitor, pid, reason), to: Lifecycle
  defdelegate terminal_result(state, pid, nonce, operation, result), to: Lifecycle
  defdelegate limit(state, key, reason), to: Lifecycle
  defdelegate stop_at_limit(state, scope, generation, reason), to: Lifecycle
  defdelegate stop_at_job_limit(state, job, reason), to: Lifecycle
  defdelegate job_limit(state, key, job, reason), to: Lifecycle
  defdelegate document(state, key, job, outcome), to: Lifecycle
  defdelegate retire(state, key, dispose? \\ true), to: Lifecycle
  defdelegate execution_ended(state, lease), to: Lifecycle
  defdelegate source_drained(state, key), to: Lifecycle

  # Custody: write reservation, payload credit custody, and staging acknowledgements
  defdelegate write(state, opts, epoch, operation, plan, credit, rendered), to: Custody
  defdelegate written(state, opts, job, epoch, operation, ticket, rendered), to: Custody
  defdelegate staged(state, pid, operation, result), to: Custody
  defdelegate abandon_reserved(state, opts, epoch, operation), to: Custody

  # Staging: target replies, source registration, candidates, discovery, and settlement
  defdelegate target_reply(state, opts, job, receipt, command), to: Staging
  defdelegate source(state, opts, epoch, job, operation, content_type, final_url), to: Staging

  defdelegate candidate(
                state,
                opts,
                epoch,
                target,
                version,
                descriptor,
                memberships,
                owner \\ nil
              ),
              to: Staging

  defdelegate discovered(
                state,
                opts,
                epoch,
                target,
                version,
                groups,
                bound,
                edges,
                edges_digest
              ),
              to: Staging

  defdelegate settle(state, job, outcome), to: Staging

  # Refresh: stylesheet refresh batches, group versions, and refresh-scoped updates
  defdelegate refresh_bytes(), to: Refresh
  defdelegate refresh_batch(state, opts, job, receipt, epoch, limit, metadata), to: Refresh
  defdelegate group_versions(state, opts, epoch, groups, receipt), to: Refresh
  defdelegate refresh_failed(state, opts, epoch, reason), to: Refresh
  defdelegate release_refresh(state, opts, epoch, receipt), to: Refresh

  defdelegate refresh_candidate(
                state,
                opts,
                job,
                epoch,
                target,
                version,
                descriptor,
                memberships
              ),
              to: Refresh

  defdelegate refresh_discovered(
                state,
                opts,
                job,
                epoch,
                target,
                version,
                groups,
                bound,
                edges,
                edges_digest
              ),
              to: Refresh

  # Finalizer: close, prepare, seal, atomic commit, and automatic driver lifecycle
  defdelegate close(state, opts), to: Finalizer
  defdelegate prepare(state, opts, job, epoch, token, cursor), to: Finalizer
  defdelegate seal(state, opts, job, receipt, epoch, token), to: Finalizer
  defdelegate sealed(state, opts, job, receipt, epoch, seal, cursor), to: Finalizer
  defdelegate commit(state, opts, job, epoch, token, seal, prepared, operation), to: Finalizer
  defdelegate run_driver(owner, nonce, options, closed, finalize), to: Finalizer
  defdelegate driver_result(state, monitor, nonce, pid, result), to: Finalizer
  defdelegate next_driver(state), to: Finalizer
  defdelegate driver_started(state, key, nonce, pid, monitor), to: Finalizer
  defdelegate driver_failed(state, key, nonce), to: Finalizer
  defdelegate driver_down(state, monitor, pid, reason), to: Finalizer

  # Shared: low-level record storage, budget accounting, failure, and scheduling primitives
  defdelegate context(record), to: Shared
  defdelegate quiescent?(state, key), to: Shared
  defdelegate fail(state, key, reason), to: Shared
  defdelegate cancel_waiter(state, reference, worker), to: Shared
  defdelegate wake_sources(state, key), to: Shared
  defdelegate schedule_sources(state, key), to: Shared
  defdelegate progress(state, key), to: Shared
  defdelegate schedule_pending(state), to: Shared
  defdelegate finalizer(state, opts, job, epoch, callback, wait? \\ false), to: Shared
  defdelegate change(state, opts, epoch, callback, wait? \\ false), to: Shared
  defdelegate export_limit(state, key, error), to: Shared
  defdelegate put(state, key, record), to: Shared
  defdelegate grow_owner(state, opts, record), to: Shared
end

defmodule Crawler.Store.ExportRun do
  @moduledoc false

  alias Crawler.Export.Filesystem
  alias Crawler.Export.Plan
  alias Crawler.Frontier
  alias Crawler.Frontier.Copies
  alias Crawler.Frontier.Ring
  alias Crawler.Job
  alias Crawler.Job.Outcome
  alias Crawler.Store.Authority
  alias Crawler.Store.Export
  alias Crawler.Store.ExportSource
  alias Crawler.Store.Funding
  alias Crawler.Store.Holds
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained
  alias Crawler.Store.Server.Css

  @owner_bytes 131_072
  @driver_bytes 16_384
  @close_retry 10
  # A settlement reservation's entry in its record.
  @settling_bytes 192
  @refresh_bytes 8_192

  def refresh_bytes, do: @refresh_bytes

  def status(state, opts, paused?) do
    key = {opts[:scope], opts[:generation]}

    case state.exports[key] do
      nil ->
        {:ok, nil}

      record ->
        public = Export.status(record.helper)
        phase = public_phase(record, paused?)
        run = state.scopes[opts[:scope]]

        {:ok,
         Map.merge(public, %{
           state: phase,
           reason: record.cleanup_failure || record.failure,
           ready?: phase == :ready,
           running?: phase in [:admitting, :finalizing] and not paused?,
           paused?: paused?,
           reported_limit: if(run, do: run.reported_limit)
         })}
    end
  end

  def retired_status(state, opts, paused?) do
    key = {opts[:scope], opts[:generation]}

    if readable_publication?(state, opts) or
         (not Map.has_key?(state.scopes, opts[:scope]) and
            match?(%{retired?: true, phase: :cleanup_failed}, state.exports[key])) or
         (not Map.has_key?(state.scopes, opts[:scope]) and not published?(state.exports[key]) and
            match?(%{retired?: true}, state.exports[key])),
       do: status(state, opts, paused?),
       else: {:error, :stale}
  end

  defp readable_publication?(state, opts) do
    scope = opts[:scope]

    Map.has_key?(state.scopes, scope) and
      Crawler.Store.State.generation(state, scope) === opts[:generation] and
      Crawler.Store.State.queue_active?(state, scope, opts[:queue]) and
      published?(state.exports[{scope, opts[:generation]}])
  end

  defp published?(%{helper: %{manifest: %{state: :ready}}}), do: true
  defp published?(_record), do: false

  defp public_phase(%{phase: :finishing}, _paused?), do: :finalizing
  defp public_phase(%{phase: :cleanup_failed}, _paused?), do: :failed
  defp public_phase(%{failure: {:limit, _}}, _paused?), do: :limited
  defp public_phase(%{failure: {:deadline, _}}, _paused?), do: :limited
  defp public_phase(%{failure: :stale}, _paused?), do: :cancelled
  defp public_phase(%{failure: failure}, _paused?) when not is_nil(failure), do: :failed
  defp public_phase(%{helper: %{manifest: %{state: :ready}}}, _paused?), do: :ready

  defp public_phase(%{helper: %{phase: phase}}, _paused?) when phase in [:preparing, :sealed],
    do: :finalizing

  defp public_phase(_record, true), do: :paused
  defp public_phase(_record, false), do: :admitting

  def close(state, opts) do
    key = {opts[:scope], opts.generation}

    if Crawler.Store.State.current?(state, opts[:scope], opts.generation) do
      case state.exports[key] do
        nil -> {{:error, :missing_export}, state}
        %{failure: failure} when not is_nil(failure) -> {{:error, failure}, state}
        %{helper: %{phase: phase}} when phase != :admitting -> {{:error, :closed_export}, state}
        record -> close_current(state, opts, record)
      end
    else
      {{:error, :stale}, state}
    end
  end

  defp close_current(state, opts, record) do
    if quiescent?(state, record.run) do
      opts = Map.put(opts, :run_deadline, state.scopes[opts[:scope]].run_deadline)
      opts = finalizer_options(opts, record)

      with :ok <- Crawler.Deadline.check(opts.run_deadline),
           {:accepted, target, scheduler} <-
             Crawler.Store.Scheduler.admit(state.scheduler, opts, nil, :finalize),
           :ok <- close_headroom(state, scheduler, opts),
           %{job: job} = scheduler.frontier.jobs[target],
           proof = %{
             close_token: make_ref(),
             seal_token: make_ref(),
             owner_css_epoch: record.css_epoch,
             quiescent?: true
           },
           {:ok, token, helper} <- Export.close(record.helper, record.epoch, proof, job),
           {:ok, frontier} <- Frontier.wait(scheduler.frontier, target, :finalizer_driver),
           candidate = %{state | scheduler: %{scheduler | frontier: frontier}},
           {:ok, state} <- grow_owner(candidate, opts, %{record | helper: helper}) do
        Authority.put_export_writer(opts[:scope], opts.generation, record.epoch, :closed)
        {{:ok, %{epoch: record.epoch, close_token: token, target_handle: target}}, state}
      else
        {:busy, _helper} -> {:busy, state}
        {:unfunded, error} -> {ResourceManager.unheld_credit_reply(state, error), state}
        {:limited, key, _scheduler} -> {{:error, {:limit, key}}, state}
        {:error, reason, _scheduler} -> {{:error, reason}, state}
        {:error, reason} -> {{:error, reason}, state}
      end
    else
      {:busy, state}
    end
  end

  defp close_headroom(state, scheduler, opts) do
    candidate = %{state | scheduler: scheduler}

    case Resources.admission(
           state.resources,
           {opts[:scope], opts.generation},
           0,
           0,
           ResourceManager.options(candidate, opts)
         ) do
      :ok ->
        :ok

      {:limited, key} ->
        {:error, {:limit, key}}

      {:blocked, _} ->
        ResourceManager.unheld_credit_reply(state, {:error, {:limit, :max_retained_bytes}})

      error ->
        error
    end
  end

  defp finalizer_options(opts, record) do
    opts
    |> Map.take(
      Map.keys(Crawler.Limits.defaults()) ++ [:scope, :generation, :run_deadline, :save_to]
    )
    |> Map.merge(%{
      url: "crawler:finalize:" <> record.id,
      queue: nil,
      count_page: false,
      force: false
    })
  end

  def quiescent?(state, key) do
    Frontier.pending(state.scheduler.frontier, key) == 0 and
      Crawler.Store.State.pending(state, elem(key, 0)) == 0 and
      Map.get(state.scheduler.notification_runs, key, 0) == 0 and
      Ring.size(Map.get(state.execution_runs, key, Ring.new())) == 0 and
      Map.get(state.css_unsettled, key, 0) == 0
  end

  @doc """
  Applies a stylesheet revision that its cache has committed, so it cannot be
  refused. `credit` is the receipt of its execution that reserved the growth; see
  `Export.invalidation_bytes/2`.
  """
  def css_revision(state, key, group, revision, credit) do
    case state.exports[key] do
      %{helper: %{phase: :admitting}, failure: nil} = record ->
        invalidate_css(state, key, group, revision, credit, record)

      _ ->
        state
    end
  end

  defp invalidate_css(state, key, group, revision, credit, record) do
    current = record.helper.groups[group]

    if current && current.version.revision === revision do
      state
    else
      serial = record.css_epoch + 1

      case Export.invalidate(record.helper, group, %{serial: serial, revision: revision}) do
        {:ok, helper} ->
          record = %{record | helper: helper, css_epoch: serial}
          growth = max(charge(record) - record.reserved_bytes, 0)
          state |> Css.spend(credit, growth) |> put(key, record)

        {:error, reason} ->
          fail(state, key, reason)
      end
    end
  end

  @doc """
  Reserves the charge that settling `target` adds to its export. Job admission
  can still be refused; the settlement cannot.
  """
  def reserve_settlement(state, run, target) do
    with %{failure: nil, helper: %{phase: :admitting} = helper} = record <- state.exports[run],
         %{job: %{kind: kind} = job} when kind in [:fetch, :interpret] <-
           state.scheduler.frontier.jobs[target],
         false <-
           Map.has_key?(helper.manifest.targets, target) or Map.has_key?(record.settling, target),
         {:ok, bytes} <- Export.admission_bytes(helper, job) do
      # The reservation keeps its own map entry.
      bytes = bytes + @settling_bytes
      settling = Map.put(record.settling, target, bytes)

      put(state, run, %{
        record
        | settling: settling,
          settling_bytes: record.settling_bytes + bytes
      })
    else
      _ -> state
    end
  end

  defp settling(record, target) do
    {bytes, settling} = Map.pop(record.settling, target, 0)
    %{record | settling: settling, settling_bytes: record.settling_bytes - bytes}
  end

  def ensure(state, opts) do
    case prepare(state, opts) do
      {{:ok, _} = reply, state} -> {reply, commit_admission(state, opts)}
      result -> result
    end
  end

  def prepare(state, opts) do
    key = {opts[:scope], opts.generation}

    case state.exports[key] do
      nil when is_nil(opts.save_to) ->
        {{:ok, nil}, state}

      nil ->
        if first_target?(state, key),
          do: create(state, opts, key),
          else: {{:error, {:snapshot, :export_configuration_changed}}, state}

      %{failure: reason} when not is_nil(reason) ->
        {{:error, reason}, state}

      record ->
        with :ok <- destination(record, opts.save_to),
             true <- record.helper.phase == :admitting or {:error, :closed_export},
             {:ok, record} <- prepare_automatic(record, opts) do
          {{:ok, context(record)}, put(state, key, record)}
        else
          error -> {error, state}
        end
    end
  end

  def commit_admission(state, opts) do
    case state.exports[{opts[:scope], opts.generation}] do
      %{helper: %{phase: :admitting}, failure: nil} = record ->
        Authority.put_export_writer(opts[:scope], opts.generation, record.epoch, :open)
        progress(state, record.run)

      _ ->
        state
    end
  end

  def merge_admission(retired, candidate, key) do
    case candidate.exports[key] do
      nil ->
        retired

      record ->
        %{
          retired
          | exports: Map.put(retired.exports, key, record),
            export_bytes: retired.export_bytes + record.reserved_bytes
        }
    end
  end

  defp first_target?(state, key) do
    case state.scheduler.frontier.runs[key] do
      nil -> true
      run -> MapSet.size(run.jobs) == 0
    end
  end

  def context(record) do
    Map.take(record, [:id, :epoch, :run, :root, :destination, :filesystem, :receipt, :limits])
  end

  @context_bytes 65_536
  @max_waiters 16

  def filesystem(state, opts, epoch, reference, receipt) do
    key = {opts[:scope], opts.generation}
    worker = state.executions[opts.execution_lease].worker

    waiter = %{
      worker: worker,
      lease: opts.execution_lease,
      queue: opts.queue,
      deadline: opts.crawler_deadline,
      receipt: receipt
    }

    case state.exports[key] do
      %{epoch: ^epoch, filesystem: pid, receipt: recovery} = record
      when is_pid(pid) and not is_nil(recovery) ->
        funded_context(state, key, record, waiter)

      %{epoch: ^epoch, phase: :failed, failure: reason} ->
        {{:error, reason}, state}

      %{epoch: ^epoch} = record when map_size(record.waiters) < @max_waiters ->
        with true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
             %{actual: nil, capacity: capacity} when capacity >= @context_bytes <-
               Resources.receipt(state.resources, receipt),
             {:ok, record, state} <- start_filesystem(record, state, opts) do
          record = %{record | waiters: Map.put(record.waiters, reference, waiter)}
          state = put(state, key, record)

          state = %{
            state
            | export_waiters: Map.put(state.export_waiters, reference, key),
              export_waiter_leases:
                Map.put(state.export_waiter_leases, opts.execution_lease, {reference, worker})
          }

          {{:pending, reference}, state}
        else
          false -> {{:error, :stale}, state}
          {:error, _} = error -> {error, state}
          _ -> {{:error, {:limit, :max_retained_bytes}}, state}
        end

      %{epoch: ^epoch} ->
        {{:error, {:limit, :export_waiters}}, state}

      _ ->
        {{:error, :stale_export}, state}
    end
  end

  def activate(state, key, nonce, pid) do
    case state.exports[key] do
      %{nonce: ^nonce, filesystem: ^pid, phase: :dormant} = record ->
        if live_run?(state, record) do
          send(pid, {:crawler_filesystem_activate, nonce, self()})
          put(state, key, %{record | phase: :acquiring})
        else
          retire(state, key)
        end

      _ ->
        state
    end
  end

  def acquired(state, nonce, pid, result) do
    case state.export_actors[pid] do
      nil -> state
      key -> acquired_run(state, key, nonce, pid, result)
    end
  end

  def cancel_waiter(state, reference, worker) do
    case state.export_waiters[reference] do
      nil ->
        state

      key ->
        record = state.exports[key]

        case record.waiters[reference] do
          %{worker: ^worker, lease: lease} ->
            record = %{record | waiters: Map.delete(record.waiters, reference)}

            %{
              put(state, key, record)
              | export_waiters: Map.delete(state.export_waiters, reference),
                export_waiter_leases: Map.delete(state.export_waiter_leases, lease)
            }

          _ ->
            state
        end
    end
  end

  def down(state, monitor, pid, reason) do
    case state.export_monitors[monitor] do
      {key, ^pid} ->
        state = %{
          state
          | export_monitors: Map.delete(state.export_monitors, monitor),
            export_actors: Map.delete(state.export_actors, pid)
        }

        # Verified DOWN: no queued write can run any more, so custody settles.
        state = release_all_custody(state, key)
        filesystem_down(state, key, state.exports[key], reason)

      _ ->
        state
    end
  end

  def terminal_result(state, pid, nonce, operation, result) do
    with key when not is_nil(key) <- state.export_actors[pid],
         %{terminal: %{pid: ^pid, nonce: ^nonce, operation: ^operation, result: nil} = terminal} =
           record <- state.exports[key],
         true <- result in [{:ok, :promoted}, {:ok, :aborted}, {:error, :cleanup_failed}] do
      terminal_progress(put(state, key, %{record | terminal: %{terminal | result: result}}), key)
    else
      _ -> state
    end
  end

  defp filesystem_down(state, key, %{phase: :unacquired} = record, _reason) do
    state = put(state, key, %{record | filesystem: nil, phase: :failed})
    if record.retired?, do: drop(state, key), else: state
  end

  defp filesystem_down(state, key, %{terminal: terminal} = record, _reason)
       when not is_nil(terminal) do
    result = terminal.result || {:error, :cleanup_failed}
    terminal = %{terminal | down?: true, result: result}
    record = %{record | filesystem: nil, terminal: terminal}
    terminal_progress(put(state, key, record), key)
  end

  defp filesystem_down(state, key, %{phase: :dormant} = record, _reason) do
    failure = record.failure || :stale
    record = %{record | filesystem: nil, phase: :failed, failure: failure}
    state = reply_waiters(put(state, key, record), key, {:error, failure})
    if record.retired?, do: drop(state, key), else: state
  end

  defp filesystem_down(state, key, record, reason) do
    failure = record.failure || failure_reason({:filesystem_down, reason})
    {scope, generation} = key

    if Crawler.Store.State.current?(state, scope, generation),
      do: Authority.put_export_writer(scope, generation, record.epoch, :closed)

    record = %{
      record
      | filesystem: nil,
        phase: :cleanup_failed,
        failure: failure,
        cleanup_failure: {:snapshot, :cleanup_failed}
    }

    reply_waiters(put(state, key, record), key, {:error, failure})
  end

  defp terminal_progress(state, key) do
    record = state.exports[key]

    if record.terminal.down? do
      terminal_complete(state, key, record)
    else
      state
    end
  end

  defp terminal_complete(state, key, record) do
    case {record.terminal.operation, record.terminal.result} do
      {:finish, {:ok, :promoted}} ->
        terminal_succeeded(state, key, record)

      {:abort, {:ok, outcome}} when outcome in [:promoted, :aborted] ->
        terminal_succeeded(state, key, record)

      _ ->
        put(state, key, %{
          record
          | phase: :cleanup_failed,
            cleanup_failure: {:snapshot, :cleanup_failed}
        })
    end
  end

  defp terminal_succeeded(state, key, record) do
    phase = if published?(record), do: :complete, else: :failed
    record = %{record | phase: phase, cleanup_failure: nil}
    state = state |> put(key, record) |> abandon(key)

    if record.retired? and
         (not published?(record) or disposable_publication?(state, record)),
       do: drop(state, key),
       else: state
  end

  defp disposable_publication?(state, %{run: {scope, generation}, retired?: true}) do
    not Map.has_key?(state.scopes, scope) or
      Crawler.Store.State.generation(state, scope) !== generation
  end

  defp disposable_publication?(_state, _record), do: false

  def fail(state, key, reason) do
    reason = failure_reason(reason)

    case state.exports[key] do
      %{helper: %{manifest: %{state: :ready}}} ->
        state

      %{failure: nil} = record ->
        {scope, generation} = key

        if Crawler.Store.State.current?(state, scope, generation),
          do: Authority.put_export_writer(scope, generation, record.epoch, :closed)

        record = %{record | failure: reason}
        state = put(state, key, record)
        state = reply_waiters(state, key, {:error, reason})
        state = wake_sources(state, key)

        if is_pid(record.filesystem) and Process.alive?(record.filesystem),
          do: stop_filesystem(state, key, record),
          else: abandon(state, key)

      _ ->
        state
    end
  end

  # Nothing reads the rows of an export that failed and whose files are gone. A finalizer
  # that a retired one still has does.
  defp abandon(state, key) do
    case state.exports[key] do
      %{failure: failure, retired?: false, helper: %{manifest: %{state: manifest}} = helper} =
          record
      when not is_nil(failure) and manifest != :ready ->
        put(state, key, %{
          record
          | helper: Export.abandon(helper, ExportSource.held(state, key)),
            target_contexts: %{},
            dispatch_base: nil
        })

      _ ->
        state
    end
  end

  # Limits that refuse one page, by the caller's own choice or because its server
  # is too slow. The archive is complete without that page, like without one that
  # its server refused.
  @page_limits [{:limit, :max_body}, {:limit, :max_pages}]
  @page_deadline {:deadline, :attempt}

  # What one document can exceed by its own content.
  @document_limits [
    :analysis_bytes,
    :max_analysis_bytes,
    :source_bytes,
    :source_regions,
    :occurrences,
    :lexical_facts,
    :edits
  ]
  @document_tags [nil, "a", "area", "iframe", "frame", "object", "embed", "meta", "form"]

  @doc """
  Records a limit that stopped part of the run. The run continues, but its
  export, which lacks that part, closes with the limit instead of an archive.
  """
  def limit(state, _key, reason) when reason in @page_limits, do: state

  def limit(state, key, @page_deadline), do: document_limit(state, key, @page_deadline)

  def limit(state, key, {kind, _} = reason) when kind in [:limit, :deadline] do
    case state.exports[key] do
      %{limit: nil, failure: nil, helper: %{phase: :admitting}} = record ->
        put(state, key, %{record | limit: failure_reason(reason)})

      _ ->
        state
    end
  end

  def limit(state, _key, _reason), do: state

  @doc """
  Like `limit/3` for the limit that ended `job`. A script, stylesheet, or picture
  that is too large to analyze leads to no page, so its archive is complete
  without it. A document's links are missing with it.
  """
  def job_limit(state, key, job, {:limit, limit} = reason) when limit in @document_limits do
    case role(job) do
      :document -> limit(state, key, reason)
      :asset -> document_limit(state, key, reason)
      :settled -> state
    end
  end

  def job_limit(state, key, _job, reason), do: limit(state, key, reason)

  # The settlement of styles has the options of the page that registered them.
  defp role(%{kind: :css_settlement}), do: :asset

  # A job that ended has no options left; its limit was recorded when it ended.
  defp role(%{opts: opts}) when map_size(opts) == 0, do: :settled

  defp role(job),
    do: if(Job.option(job, :html_tag) in @document_tags, do: :document, else: :asset)

  # Other jobs have no page, whatever options they have.
  @page_kinds [:fetch, :interpret]

  @doc "Records that a document of the run succeeded or failed."
  def document(state, _key, %{kind: kind}, _outcome) when kind not in @page_kinds, do: state

  def document(state, _key, _job, %{reason: :control_document}), do: state

  def document(state, key, job, %{status: status}) when status in [:succeeded, :failed] do
    field = if status == :succeeded, do: :document?, else: :failed_document?

    with %{^field => false} = record <- state.exports[key],
         :document <- role(job),
         true <- page?(record, job) do
      put(state, key, %{record | field => true})
    else
      _ -> state
    end
  end

  def document(state, _key, _job, _outcome), do: state

  # What these elements have is a document or a picture, which the response says.
  @embedding_tags ["iframe", "frame", "object", "embed"]

  defp page?(record, job) do
    if Job.option(job, :reference_tag) in @embedding_tags do
      response = record.helper.manifest.responses[job.representation_id]
      Crawler.MediaType.html?(response[:content_type])
    else
      true
    end
  end

  defp document_limit(state, key, reason) do
    case state.exports[key] do
      %{failure: nil, document_limit: nil, helper: %{phase: :admitting}} = record ->
        put(state, key, %{record | document_limit: reason})

      _ ->
        state
    end
  end

  def retire(state, key, dispose? \\ true) do
    case state.exports[key] do
      nil ->
        state

      %{helper: %{manifest: %{state: :ready}}} = record ->
        state = put(state, key, %{record | retired?: true})
        if dispose? and is_nil(record.filesystem), do: drop(state, key), else: state

      %{retired?: true} ->
        state

      record ->
        record = %{record | retired?: true, failure: record.failure || :stale}
        state = put(state, key, record)
        state = reply_waiters(state, key, {:error, :stale})
        state = wake_sources(state, key)
        if record.driver && is_pid(record.driver.pid), do: Process.exit(record.driver.pid, :kill)

        if is_nil(record.filesystem),
          do: drop(state, key),
          else: stop_filesystem(state, key, record)
    end
  end

  defp stop_filesystem(state, _key, %{phase: :dormant, filesystem: pid}) do
    Process.exit(pid, :shutdown)
    state
  end

  defp stop_filesystem(state, _key, %{phase: :unacquired}), do: state

  defp stop_filesystem(state, key, record), do: start_terminal(state, key, record, :abort)

  defp start_terminal(state, key, %{terminal: nil} = record, operation) do
    nonce = make_ref()

    terminal = %{
      pid: record.filesystem,
      nonce: nonce,
      operation: operation,
      result: nil,
      down?: false
    }

    Filesystem.terminate_owned(record.filesystem, operation, nonce)
    put(state, key, %{record | terminal: terminal})
  end

  defp start_terminal(state, _key, _record, _operation), do: state

  def execution_ended(state, lease) do
    state = elem(release_refresh(state, lease), 1)

    state =
      case state.executions[lease] do
        %{export_operation: {epoch, operation}, opts: opts} ->
          elem(
            abandon_reserved(state, Map.put(opts, :execution_lease, lease), epoch, operation),
            1
          )

        _ ->
          state
      end

    case state.export_waiter_leases[lease] do
      nil -> state
      {reference, worker} -> cancel_waiter(state, reference, worker)
    end
  end

  defp start_filesystem(%{filesystem: nil} = record, state, opts) do
    nonce = make_ref()

    with {:ok, pid, monitor} <-
           Filesystem.spawn_acquisition(
             record.root,
             record.destination,
             nonce,
             Crawler.Limits.filesystem(opts)
           ) do
      record = %{record | filesystem: pid, nonce: nonce, phase: :dormant}

      state = %{
        state
        | export_monitors: Map.put(state.export_monitors, monitor, {record.run, pid}),
          export_actors: Map.put(state.export_actors, pid, record.run)
      }

      send(self(), {:activate_export_filesystem, record.run, nonce, pid})
      {:ok, record, state}
    end
  end

  defp start_filesystem(record, state, _opts), do: {:ok, record, state}

  defp acquired_run(state, key, nonce, pid, result) do
    case state.exports[key] do
      %{nonce: ^nonce, filesystem: ^pid, phase: :acquiring} = record ->
        acquired_result(state, key, record, result)

      _ ->
        state
    end
  end

  defp acquired_result(state, key, record, {:ok, receipt}) do
    with true <-
           receipt.root == record.root and receipt.destination == record.destination and
             receipt.mode == :managed,
         {:ok, _} <- Retained.bytes(receipt, @context_bytes) do
      record = %{record | receipt: receipt}
      state = put(state, key, record)

      if live_run?(state, record) do
        state = put(state, key, %{record | phase: :ready})
        reply_waiters(state, key, :ready)
      else
        retire(state, key)
      end
    else
      _ -> retire(state, key)
    end
  end

  defp acquired_result(state, {scope, generation} = key, record, {:error, :unclaimed, reason}) do
    failure = failure_reason(reason)

    if Crawler.Store.State.current?(state, scope, generation),
      do: Authority.put_export_writer(scope, generation, record.epoch, :closed)

    state = put(state, key, %{record | phase: :unacquired, failure: record.failure || failure})
    state = reply_waiters(state, key, {:error, failure})
    wake_sources(state, key)
  end

  defp acquired_result(state, key, record, {:error, :partial, reason}) do
    record = partial_receipt(record, reason)
    fail(put(state, key, record), key, reason)
  end

  defp acquired_result(state, key, _record, {:error, reason}), do: fail(state, key, reason)

  defp partial_receipt(record, {:setup, _reason, receipt}) do
    if receipt.root == record.root and receipt.destination == record.destination and
         receipt.mode == :managed and match?({:ok, _}, Retained.bytes(receipt, @context_bytes)),
       do: %{record | receipt: receipt},
       else: record
  end

  defp partial_receipt(record, _reason), do: record

  defp failure_reason({:limit, key}) when is_atom(key), do: {:limit, key}

  defp failure_reason({:limit, {domain, key}}) when is_atom(domain) and is_atom(key),
    do: {:limit, {domain, key}}

  defp failure_reason({:deadline, kind}) when kind in [:run, :attempt], do: {:deadline, kind}
  defp failure_reason({:snapshot, reason}) when is_atom(reason), do: {:snapshot, reason}

  defp failure_reason({:filesystem_down, reason}) when reason in [:normal, :shutdown, :killed],
    do: {:filesystem_down, reason}

  defp failure_reason(:stale), do: :stale
  defp failure_reason(reason) when is_atom(reason), do: {:snapshot, reason}
  defp failure_reason(_reason), do: {:snapshot, :export_failed}

  defp reply_waiters(state, key, result) do
    record = state.exports[key]

    Enum.reduce(record.waiters, state, fn {reference, waiter}, state ->
      {reply, state} =
        if result == :ready,
          do: funded_context(state, key, state.exports[key], waiter),
          else: {result, state}

      send(waiter.worker, {:crawler_export_filesystem, reference, reply})
      cancel_waiter(state, reference, waiter.worker)
    end)
  end

  defp funded_context(state, {scope, generation}, record, waiter) do
    with true <- Authority.current?(scope, generation, waiter.queue, waiter.lease),
         true <- Authority.execution_current?(waiter.lease, waiter.worker),
         :ok <- Crawler.Deadline.check(waiter.deadline),
         true <- Authority.resource_current?(waiter.receipt, waiter.lease, waiter.worker),
         {:ok, bytes} <- Retained.bytes(context(record), @context_bytes),
         {:ok, state} <-
           ResourceManager.transition(
             state,
             Resources.commit(state.resources, waiter.receipt, waiter.lease, bytes)
           ) do
      {{:ok, context(record)}, state}
    else
      false -> {{:error, :stale}, state}
      {:error, _} = error -> {error, state}
    end
  end

  defp live_run?(state, %{run: {scope, generation}, retired?: retired?}) do
    not retired? and Crawler.Store.State.current?(state, scope, generation) and
      case state.scopes[scope].run_deadline do
        nil -> true
        deadline -> Crawler.Deadline.check(deadline) == :ok
      end
  end

  @doc "Makes every waiter for the run's sources ready and schedules their replies."
  def wake_sources(state, key) do
    case state.exports[key] do
      nil ->
        state

      record ->
        schedule_sources(put(state, key, %{record | source_ready: record.source_waiters}), key)
    end
  end

  def schedule_sources(state, key) do
    record = state.exports[key]

    if not record.source_scheduled? and Ring.size(record.source_ready) > 0 do
      send(self(), {:export_source_ready, key})
      put(state, key, %{record | source_scheduled?: true})
    else
      state
    end
  end

  def source_drained(state, key) do
    case state.exports[key] do
      %{retired?: true, filesystem: nil} -> drop(state, key)
      _ -> state
    end
  end

  defp drop(state, key) do
    case state.exports[key] do
      %{filesystem: filesystem} when is_pid(filesystem) ->
        state

      %{cleanup_failure: failure} when not is_nil(failure) ->
        state

      %{driver: driver} when not is_nil(driver) ->
        state

      record ->
        if Ring.size(record.source_waiters) == 0,
          do: drop_record(state, key, record),
          else: wake_sources(state, key)
    end
  end

  defp drop_record(state, key, record) do
    state = release_all_custody(state, key)

    %{
      state
      | exports: Map.delete(state.exports, key),
        export_pending: Ring.delete(state.export_pending, key),
        export_bytes: state.export_bytes - record.reserved_bytes
    }
  end

  @maximum_grants 10

  @doc """
  Reserve one write and take custody of its payload credit before the executor
  enqueues the bytes. The Store holds every receipt backing the payload until the
  filesystem reports the write or its shutdown is verified.

  The write's descriptor and Manifest charges and its custody are reserved
  together, with the rendered record that a `{seal, target}` in `rendered` names.
  When current credit cannot pay them all, the write is not applied, and the
  caller may send it again. Its confirmation needs no more credit.
  """
  def write(state, opts, epoch, operation, %Plan{} = plan, credit, rendered) do
    key = {opts[:scope], opts.generation}
    execution = state.executions[opts.execution_lease]

    with %{epoch: ^epoch, failure: nil, filesystem: filesystem} = record
         when is_pid(filesystem) <- state.exports[key],
         true <- is_nil(execution[:export_operation]) or {:error, :operation_pending},
         execution = Map.put(execution, :lease, opts.execution_lease),
         {:ok, receipts} <- payload_receipts(state, opts, execution, plan, credit),
         {:ok, helper} <-
           Export.reserve(record.helper, epoch, operation, plan, rendered_target(rendered)),
         record = %{record | helper: helper},
         {:ok, grown} <- grow_owner(state, opts, record),
         {:ok, custody, grown} <- take_custody(grown, execution, receipts, opts) do
      custody = Map.put(custody, :lease, opts.execution_lease)
      record = %{grown.exports[key] | custody: Map.put(record.custody, operation, custody)}
      {:ok, set_operation(put(grown, key, record), opts, {epoch, operation})}
    else
      %{epoch: ^epoch, failure: reason} when not is_nil(reason) ->
        {{:error, reason}, state}

      {:unfunded, error} ->
        {ResourceManager.credit_reply(state, error, opts.execution_lease), state}

      {:error, _} = error ->
        {error, export_limit(state, key, error)}

      # Custody that could not be taken was settled again; the owner's growth goes too.
      {error, %{} = grown} ->
        {error, put(grown, key, state.exports[key])}

      _ ->
        {{:error, :stale_export}, state}
    end
  end

  def write(state, _opts, _epoch, _operation, _plan, _credit, _rendered),
    do: {{:error, :invalid_plan}, state}

  defp rendered_target({_seal, target}) when is_reference(target), do: target
  defp rendered_target(_rendered), do: nil

  @doc "Confirm a completed write; idempotent with the filesystem's own notice."
  def written(state, opts, job, epoch, operation, ticket, rendered) when is_reference(ticket) do
    key = {opts[:scope], opts.generation}

    case state.exports[key] do
      %{epoch: ^epoch} ->
        {reply, state} = complete_write(state, key, operation, {:ok, ticket})
        state = clear_operation(state, opts.execution_lease, {epoch, operation})

        case {reply, rendered} do
          {:ok, {seal, target}} -> rendered(state, opts, job, epoch, seal, target, operation)
          {:ok, nil} -> {:ok, state}
          {reply, _} -> {reply, state}
        end

      _ ->
        {{:error, :stale_export}, state}
    end
  end

  def written(state, _opts, _job, _epoch, _operation, _ticket, _rendered),
    do: {{:error, :invalid_acknowledgement}, state}

  @doc "A filesystem actor's write result reaches the owner independently of its caller."
  def staged(state, pid, operation, result) do
    with key when not is_nil(key) <- state.export_actors[pid],
         %{filesystem: ^pid} = record <- state.exports[key],
         true <-
           Map.has_key?(record.custody, operation) or
             Map.has_key?(record.helper.pending, operation) do
      lease = record.custody[operation][:lease]
      {_reply, state} = complete_write(state, key, operation, result)

      case state.executions[lease] do
        %{export_operation: {epoch, ^operation}} ->
          clear_operation(state, lease, {epoch, operation})

        _ ->
          state
      end
    else
      _ -> state
    end
  end

  defp complete_write(state, key, operation, result) do
    state = release_custody(state, key, operation)
    record = state.exports[key]

    case {result, Export.written(record.helper, operation)} do
      {_result, _written} when not is_nil(record.failure) ->
        {{:error, record.failure}, state}

      {{:ok, _ticket}, {:ok, helper}} ->
        {:ok, put(state, key, %{record | helper: helper})}

      {{:ok, _ticket}, {:existing, _helper}} ->
        {:ok, state}

      {{:ok, _ticket}, {:error, reason}} ->
        {{:error, reason}, fail(state, key, reason)}

      {{:error, reason}, _written} ->
        {{:error, failure_reason(reason)}, fail(state, key, reason)}

      _ ->
        {{:error, :invalid_write_result}, fail(state, key, :invalid_write_result)}
    end
  end

  defp payload_receipts(state, opts, execution, plan, credit) do
    with {:ok, funding} <-
           Funding.validate(state.resources, credit, opts.execution_lease, execution.worker),
         true <- funding.arena == execution.arena,
         true <- funding.run === {opts[:scope], opts.generation},
         true <- map_size(funding.grants) <= @maximum_grants,
         true <- exclusive?(state, funding, plan) do
      payload_refs(funding, plan)
    else
      _ -> {:error, :unfunded}
    end
  end

  # An output's workspace was narrowed to it, so the workspace no longer pays
  # for what another holder may still use.
  defp exclusive?(state, funding, %Plan{area: :archive}) do
    holders = Resources.receipt(state.resources, funding.overlap).holders
    map_size(holders) == 1 and is_map_key(holders, funding.holder)
  end

  defp exclusive?(_state, _funding, _plan), do: true

  defp payload_refs(funding, %Plan{kind: :source, root_ownership: :borrowed} = plan) do
    if funding.backing_capacity >= plan.root_bytes,
      do: {:ok, funding.backing},
      else: {:error, {:limit, :backing_capacity}}
  end

  defp payload_refs(funding, %Plan{kind: :source, root_ownership: :retained} = plan) do
    if funding.retained_capacity >= plan.root_bytes,
      do: {:ok, funding.retained},
      else: {:error, {:limit, :retained_capacity}}
  end

  defp payload_refs(funding, %Plan{} = plan) do
    if funding.overlap_capacity >= plan.bytes,
      do: {:ok, [funding.overlap]},
      else: {:error, {:limit, :receipt_capacity}}
  end

  # Custody that other work's credit blocks is settled again and answers
  # `{:error, :credit_busy}`, so the client sends the write again.
  defp take_custody(state, execution, receipts, opts) do
    Enum.reduce_while(receipts, {:ok, %{created: [], shared: []}, state}, fn receipt,
                                                                             {:ok, custody, state} ->
      case hold(state, execution, receipt) do
        {:created, state} ->
          {:cont,
           {:ok, %{custody | created: [receipt | custody.created]}, count(state, receipt, 1)}}

        {:shared, state} ->
          {:cont,
           {:ok, %{custody | shared: [receipt | custody.shared]}, count(state, receipt, 1)}}

        {error, state} ->
          state = settle_custody(state, custody)
          {:halt, {ResourceManager.credit_reply(state, error, opts.execution_lease), state}}
      end
    end)
  end

  defp hold(state, execution, receipt) do
    owner = self()

    case Resources.receipt(state.resources, receipt) do
      %{holders: %{^owner => %{status: status, lease: lease, arena: arena}}}
      when status in [:owned, :adopted, :retained] ->
        if shared_hold?(state, execution, receipt, {lease, arena}),
          do: {:shared, state},
          else: {{:error, :invalid_store_grant}, state}

      %{holders: %{^owner => %{status: :pending, origin: origin}}}
      when origin == execution.worker ->
        adopted(
          ResourceManager.transition(state, Resources.adopt(state.resources, receipt, owner))
        )

      %{holders: holders} = record when not is_map_key(holders, owner) ->
        role =
          if record.kind == :response and is_integer(record[:copy_bytes]),
            do: :backing,
            else: :copy

        result =
          Resources.retain_from(
            ResourceManager.ledger(state),
            receipt,
            execution.arena,
            execution.lease,
            execution.worker,
            owner,
            role
          )

        case ResourceManager.transition(state, result) do
          {:ok, state} ->
            adopted(
              ResourceManager.transition(state, Resources.adopt(state.resources, receipt, owner))
            )

          {error, state} ->
            {error, state}
        end

      _ ->
        {{:error, :invalid_store_grant}, state}
    end
  end

  # A source that another execution of the run fetched can be staged by this one
  # first. The Store's hold, which that execution made, then pays for it: custody
  # defers the release of the hold until the write ends.
  defp shared_hold?(_state, %{lease: lease, arena: arena}, receipt, {lease, arena}),
    do: Authority.resource_current?(receipt, lease, self())

  defp shared_hold?(state, execution, receipt, {_lease, _arena}),
    do: Resources.receipt(state.resources, receipt).run === execution_run(state, execution)

  defp execution_run(state, execution), do: state.resources.arenas[execution.arena].run

  defp adopted({:ok, state}), do: {:created, state}
  defp adopted({error, state}), do: {error, state}

  defp count(state, receipt, 1), do: %{state | holds: Holds.put(state.holds, receipt, :export)}
  defp count(state, receipt, -1), do: %{state | holds: Holds.drop(state.holds, receipt, :export)}

  defp release_custody(state, key, operation) do
    case state.exports[key] do
      %{custody: %{^operation => custody} = all} = record ->
        state = put(state, key, %{record | custody: Map.delete(all, operation)})
        settle_custody(state, custody)

      _ ->
        state
    end
  end

  defp release_all_custody(state, key) do
    case state.exports[key] do
      %{custody: custody} ->
        Enum.reduce(Map.keys(custody), state, &release_custody(&2, key, &1))

      _ ->
        state
    end
  end

  defp settle_custody(state, custody) do
    state =
      Enum.reduce(custody.created, state, fn receipt, state ->
        state |> count(receipt, -1) |> release_held(receipt, true)
      end)

    Enum.reduce(custody.shared, state, fn receipt, state ->
      state |> count(receipt, -1) |> release_held(receipt, false)
    end)
  end

  defp release_held(state, receipt, created?) do
    if Holds.custody?(state.holds, receipt) do
      state
    else
      {deferred?, holds} = Holds.take_deferred(state.holds, receipt)

      if created? or deferred?,
        do: ResourceManager.release_owner(%{state | holds: holds}, receipt),
        else: state
    end
  end

  def abandon_reserved(state, opts, epoch, operation) do
    key = {opts[:scope], opts.generation}

    with %{export_operation: {^epoch, ^operation}} = execution <-
           state.executions[opts.execution_lease],
         %{epoch: ^epoch, helper: %{pending: pending}} <- state.exports[key],
         true <- Map.has_key?(pending, operation) do
      {:ok, fail(state, key, io_failure(execution))}
    else
      _ -> {{:error, :stale_operation}, state}
    end
  end

  # What ended the execution in the middle of a write.
  defp io_failure(execution) do
    case Crawler.Deadline.check(execution.deadline) do
      {:error, {:deadline, _} = reason} -> reason
      :ok -> :export_io_failed
    end
  end

  defp clear_operation(state, lease, operation) do
    case state.executions[lease] do
      %{export_operation: ^operation} = execution ->
        %{
          state
          | executions: Map.put(state.executions, lease, Map.delete(execution, :export_operation))
        }

      _ ->
        state
    end
  end

  defp set_operation(state, opts, operation) do
    execution = Map.put(state.executions[opts.execution_lease], :export_operation, operation)
    %{state | executions: Map.put(state.executions, opts.execution_lease, execution)}
  end

  # With `wait?`, a command whose manifest growth other work's credit blocks
  # is not applied and the finalizer sends it again.
  def finalizer(state, opts, job, epoch, callback, wait? \\ false) do
    change(
      state,
      opts,
      epoch,
      fn record ->
        if job.kind == :finalize and record.helper.finalizer &&
             record.helper.finalizer.id === job.id,
           do: callback.(record),
           else: {:error, :stale_finalizer}
      end,
      wait?
    )
  end

  @prepare_batch 16

  @doc "Register up to one bounded batch of prepared targets from their discovery records."
  def prepare(state, opts, job, epoch, token, cursor) do
    finalizer(
      state,
      opts,
      job,
      epoch,
      fn record ->
        targets = Export.sequenced(record.helper, cursor, @prepare_batch)

        case Export.prepare(record.helper, token, cursor, @prepare_batch) do
          {:more, next, helper} ->
            end_discovery({:more, next}, %{record | helper: helper}, targets)

          {:done, helper} ->
            end_discovery(:done, %{record | helper: helper}, targets)

          error ->
            error
        end
      end,
      true
    )
  end

  defp end_discovery(reply, record, targets) do
    result =
      Enum.reduce_while(targets, {:ok, record}, fn target, {:ok, record} ->
        case end_discovery(record, target) do
          {:ok, record} -> {:cont, {:ok, record}}
          error -> {:halt, error}
        end
      end)

    with {:ok, record} <- result, do: {:reply, {:ok, reply}, record}
  end

  # A target that has settled, and that no stylesheet can change, dispatches no more.
  defp rested(record, target) do
    case record.helper.targets do
      %{^target => %{resting: resting}} when not is_nil(resting) -> end_discovery(record, target)
      _ -> {:ok, record}
    end
  end

  # A target that is refreshed no more needs only its public ID.
  defp end_discovery(record, target) do
    case record.target_contexts do
      %{^target => %{dispatch_context: {_dispatch, bytes}} = assigned} ->
        with {:ok, helper} <- Export.charge(record.helper, -bytes) do
          contexts = %{record.target_contexts | target => %{assigned | dispatch_context: nil}}
          {:ok, %{record | helper: helper, target_contexts: contexts}}
        end

      _ ->
        {:ok, record}
    end
  end

  @doc "Seals the export, and answers with the first batch of its artifacts."
  def seal(state, opts, job, receipt, epoch, token) do
    with {:ok, %{limit: nil} = record, capacity} <-
           finalizer_receipt(state, opts, job, receipt, epoch),
         :ok <- reached(record),
         true <-
           match?(%{close_proof: %{close_token: ^token}}, record.helper) or {:error, :stale_close} do
      batch(state, opts, receipt, record, capacity, nil, &Export.seal(&1, token))
    else
      {:ok, %{limit: limit}, _capacity} -> {{:error, limit}, state}
      {:error, _reason} = error -> {error, state}
    end
  end

  @doc "Answers with the batch of sealed artifacts after `cursor`."
  def sealed(state, opts, job, receipt, epoch, seal, cursor) do
    with {:ok, record, capacity} <- finalizer_receipt(state, opts, job, receipt, epoch),
         true <-
           match?(%{phase: :sealed, close_proof: %{seal_token: ^seal}}, record.helper) or
             {:error, :stale_seal} do
      batch(state, opts, receipt, record, capacity, cursor, &{:ok, &1})
    else
      {:error, _reason} = error -> {error, state}
    end
  end

  # Charges the owner's copy of the batch and raises the reply receipt, both to what
  # the retained records measure, before the batch is built. The owner keeps no
  # copy, so its charge ends with this turn. A refusal changes nothing, so a seal
  # that is sent again also reserves before it builds.
  defp batch(state, opts, receipt, record, capacity, cursor, seal) do
    with {:ok, targets, next, bytes} <-
           Export.batch(record.helper, cursor, reply_ceiling(opts, capacity)),
         {:ok, reserved} <- grow_owner(state, opts, record, bytes),
         {:ok, reserved} <-
           extend_reply(reserved, receipt, opts.execution_lease, capacity, bytes),
         {:ok, helper} <- seal.(record.helper),
         payload =
           helper |> Export.payload(targets) |> Map.merge(%{targets: targets, next: next}),
         {:ok, reserved} <- grow_owner(reserved, opts, %{record | helper: helper}),
         {:ok, next} <- commit_reply(reserved, opts, receipt, max(bytes, capacity), bytes) do
      {{:ok, payload}, next}
    else
      {:unfunded, error} ->
        {ResourceManager.shortfall_reply(state, error, opts.execution_lease), state}

      {{:error, _reason} = error, _state} ->
        {error, state}

      {:error, _reason} = error ->
        {error, state}
    end
  end

  # A run whose documents were all refused has nothing to archive.
  defp reached(%{document_limit: limit, document?: false}) when not is_nil(limit),
    do: {:error, limit}

  # A page that its server or the crawl's own rules refused is missing from the
  # archive by choice. One that failed is not, so a run whose pages all failed has no
  # archive either, whatever assets they led to.
  defp reached(%{failed_document?: true, document?: false}),
    do: {:error, {:snapshot, :no_page}}

  defp reached(_record), do: :ok

  # The write reserved this record's charge, so the confirmation cannot be
  # short of credit.
  defp rendered(state, opts, job, epoch, seal, target, operation) do
    finalizer(state, opts, job, epoch, fn record ->
      with {:ok, helper} <- Export.rendered(record.helper, epoch, seal, target, operation),
           {:ok, helper} <- Export.drop_output(helper, operation),
           do: {:reply, :ok, %{record | helper: helper}}
    end)
  end

  def commit(state, opts, job, epoch, token, seal, prepared, operation) do
    result =
      finalizer(state, opts, job, epoch, fn record ->
        with true <- record.helper.phase == :sealed or {:error, :unsealed_export},
             true <- is_nil(record.terminal) or {:error, :terminal_pending},
             true <- record.helper.close_proof.close_token === token or {:error, :stale_close},
             true <-
               record.helper.close_proof.owner_css_epoch === record.css_epoch or
                 {:error, :stale_css},
             true <- record.helper.close_proof.seal_token === seal or {:error, :stale_seal},
             true <- Map.get(state.css_unsettled, record.run, 0) == 0 or {:error, :pending_css},
             true <- map_size(record.custody) == 0 or {:error, :pending_io},
             true <-
               Filesystem.prepared_for?(prepared, record.receipt) or
                 {:error, :foreign_preparation},
             :ok <- Export.validate_commit(record.helper, epoch, seal, job.id, operation),
             {:ok, helper} <-
               Export.promoted(record.helper, operation, Outcome.new(:succeeded)),
             :ok <- Filesystem.promote(prepared) do
          {:reply, :promoted, %{record | helper: helper}}
        end
      end)

    case result do
      {:promoted, state} ->
        state = start_finish(state, opts)
        observer = state.executions[opts.execution_lease].observer

        send(observer, {
          :crawler_export_published,
          self(),
          job.id,
          epoch,
          token
        })

        {{:ok, :committed}, state}

      error ->
        cancel_preparation(state, opts, prepared)

        error
    end
  end

  defp cancel_preparation(state, opts, prepared) do
    case state.exports[{opts[:scope], opts.generation}] do
      %{receipt: receipt} ->
        if Filesystem.prepared_for?(prepared, receipt), do: Filesystem.cancel(prepared)

      _ ->
        :ok
    end
  end

  defp start_finish(state, opts) do
    key = {opts[:scope], opts.generation}
    record = %{state.exports[key] | phase: :finishing}
    start_terminal(state, key, record, :finish)
  end

  defp finalizer_receipt(state, opts, job, receipt, epoch) do
    worker = state.executions[opts.execution_lease].worker

    with true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
         %{kind: :snapshot, actual: nil, capacity: capacity} <-
           Resources.receipt(state.resources, receipt),
         %{epoch: ^epoch, failure: nil, helper: %{finalizer: %{id: target}}} = record <-
           state.exports[{opts[:scope], opts.generation}],
         true <- job.kind == :finalize and job.id === target do
      {:ok, record, capacity}
    else
      _ -> {:error, :stale_finalizer}
    end
  end

  def target_reply(state, opts, job, receipt, command) do
    worker = state.executions[opts.execution_lease].worker
    key = {opts[:scope], opts.generation}

    with true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
         %{kind: :snapshot, actual: nil, capacity: capacity} <-
           Resources.receipt(state.resources, receipt),
         {:ok, payload} <- target_payload(state.exports[key], job, command),
         payload =
           if(command == :context and is_map(payload),
             do: Map.put(payload, :context_receipt, receipt),
             else: payload
           ),
         {:ok, retained} <- Retained.bytes(payload, capacity),
         {:ok, copy} <- Retained.copy_bytes(payload, capacity),
         true <- max(retained, copy) + 512 <= capacity or {:error, {:limit, :max_retained_bytes}} do
      case ResourceManager.transition(
             state,
             Resources.commit(
               state.resources,
               receipt,
               opts.execution_lease,
               max(retained, copy) + 512
             )
           ) do
        {:ok, state} -> {{:ok, payload}, state}
        {error, state} -> {error, state}
      end
    else
      false -> {{:error, :stale_resource}, state}
      {:error, _} = error -> {error, state}
      _ -> {{:error, :unfunded_export_reply}, state}
    end
  end

  defp target_payload(nil, _job, :context), do: {:ok, nil}

  defp target_payload(%{failure: reason}, _job, _command) when not is_nil(reason),
    do: {:error, reason}

  defp target_payload(
         %{helper: %{finalizer: %{id: id}}} = record,
         %{kind: :finalize, id: id} = job,
         :context
       ),
       do: context_payload(record, job)

  defp target_payload(_record, %{kind: :finalize}, :context),
    do: {:error, :stale_finalizer}

  defp target_payload(record, job, :context), do: context_payload(record, job)

  defp target_payload(%{epoch: epoch} = record, job, {:source_info, epoch}) do
    response = record.helper.manifest.responses[job.representation_id]

    info =
      if response,
        do: %{response: response, plan: record.helper.staged[response.source_handle]}

    {:ok, info}
  end

  defp target_payload(_record, _job, _command), do: {:error, :stale_export}

  defp context_payload(record, job) do
    payload =
      Map.put(context(record), :job, %{job | opts: %{}, prepared_request: nil, logical_key: nil})

    if job.kind in [:fetch, :interpret],
      do: {:ok, Map.put(payload, :assignment, assignment(record, job))},
      else: {:ok, payload}
  end

  defp assignment(record, job) do
    case record.target_contexts[job.id] do
      nil ->
        public = opaque_id(record.id, job.id)
        mode = Job.option(job, :discovery_mode, :parse)
        assigned = %{public_id: public, discovery_mode: mode, dispatch_context: nil}
        assignment(record, job.id, job.representation_id, assigned)

      assigned ->
        dispatch = dispatch_context(assigned.dispatch_context)

        assignment(record, job.id, job.representation_id, %{assigned | dispatch_context: dispatch})
    end
  end

  # The paths and the row's versions follow from what the record keeps.
  defp assignment(record, target, representation, assigned) do
    row = record.helper.targets[target]

    Map.merge(assigned, %{
      target: target,
      version: if(row, do: row.version, else: 0),
      candidate: if(row, do: row.descriptor),
      bound: if(row, do: row.bound),
      source_path: "sources/" <> opaque_id(record.id, representation),
      lexical_path: "metadata/lexical/" <> assigned.public_id,
      bound_prefix: bound_prefix(assigned)
    })
  end

  defp bound_prefix(%{public_id: public}), do: "metadata/bound/" <> public <> "/"

  # Targets share one dispatch base; each target retains only the keys it changes.
  defp dispatch_context({dispatch, _bytes}), do: Job.Options.all(dispatch)
  defp dispatch_context(nil), do: nil

  defp share_dispatch(%{dispatch_base: nil} = record, dispatch) do
    with {:ok, bytes} <- Retained.copy_bytes(dispatch, record.limits.max_manifest_bytes),
         {:ok, helper} <- Export.charge(record.helper, bytes),
         do: {:ok, {dispatch, 0}, %{record | helper: helper, dispatch_base: dispatch}}
  end

  defp share_dispatch(record, dispatch) do
    {dispatch, bytes, _seen} = Copies.share_options(dispatch, record.dispatch_base, %{})
    {:ok, {dispatch, bytes}, record}
  end

  defp opaque_id(export, target) do
    :crypto.mac(:hmac, :sha256, export, :erlang.term_to_binary(target))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 24)
  end

  defp remember_context(record, job, final_url) do
    if Map.has_key?(record.target_contexts, job.id) do
      {:ok, record}
    else
      opts = Job.options(job)

      dispatch =
        opts
        |> Map.drop([
          :prepared_request,
          :scheduler_claim,
          :scheduler_mode,
          :scheduler_kind,
          :execution_lease,
          :crawler_deadline,
          :return_reservation,
          :return_workspace,
          :analysis,
          :interpretation,
          :headers,
          :content_type,
          :css_tokens,
          :css_references,
          :document_styles,
          :body_resource,
          :page_resource,
          :before_publish,
          :source_revision,
          :source_entity_bytes
        ])
        |> Map.put(:force, false)
        |> Map.put(:depth, opts.depth + 1)
        |> Map.put(:referrer_url, final_url)
        |> Map.put(:alias_url, final_url)
        |> Crawler.Cookies.assign_landed_site(final_url)

      dispatch =
        if dispatch[:worker_base] === opts.url,
          do: Map.put(dispatch, :worker_base, final_url),
          else: dispatch

      with {:ok, {_dispatch, own} = shared, record} <- share_dispatch(record, dispatch),
           %{public_id: public, discovery_mode: mode} = assignment(record, job),
           assigned = %{public_id: public, discovery_mode: mode, dispatch_context: shared},
           {:ok, bytes} <- assigned_bytes(record, assigned),
           {:ok, helper} <- Export.charge(record.helper, bytes + own) do
        {:ok,
         %{
           record
           | helper: helper,
             target_contexts: Map.put(record.target_contexts, job.id, assigned)
         }}
      end
    end
  end

  # The Manifest's record of the target pays for its ID.
  defp assigned_bytes(record, assigned) do
    limit = record.limits.max_manifest_bytes

    with {:error, _} <- Plan.entry(nil, assigned, limit, [:dispatch_context]),
         do: {:error, {:limit, :max_manifest_bytes}}
  end

  def source(state, opts, epoch, job, operation, content_type, final_url) do
    change(
      state,
      opts,
      epoch,
      fn record ->
        with %{source_revision: revision} when is_reference(revision) <-
               state.executions[opts.execution_lease],
             %{source_revision: ^revision} = plan <- record.helper.staged[operation],
             :ok <-
               validate_source_witness(
                 state.executions[opts.execution_lease],
                 record,
                 job,
                 operation,
                 plan,
                 content_type,
                 final_url
               ),
             {:ok, helper} <- admit(record.helper, epoch, job),
             {:ok, helper} <-
               register_response(helper, epoch, job, operation, content_type, final_url),
             record = settling(%{record | helper: helper}, job.id),
             {:ok, record} <- remember_context(record, job, final_url) do
          {:reply, :ok, record}
        else
          {:error, _} = error -> error
          _ -> {:error, :source_revision_mismatch}
        end
      end,
      true
    )
  end

  defp validate_source_witness(execution, record, job, operation, plan, content_type, final_url) do
    case record.helper.manifest.responses[job.representation_id] do
      %{source_handle: ^operation} ->
        Crawler.Store.SourceWitness.validate_existing(execution, plan, content_type, final_url)

      _ ->
        Crawler.Store.SourceWitness.validate_registration(
          execution,
          plan,
          content_type,
          final_url
        )
    end
  end

  defp register_response(helper, epoch, job, operation, content_type, final_url) do
    case helper.manifest.responses[job.representation_id] do
      nil ->
        Export.response(helper, epoch, job.id, operation, content_type, final_url)

      response ->
        with {:ok, online} <- Crawler.Export.Paths.online(final_url),
             true <-
               (response.source_handle === operation and
                  response.source_revision === helper.staged[operation].source_revision and
                  response.content_type === Crawler.Export.Paths.content_type(content_type) and
                  response.url === online) or {:error, :source_witness_mismatch},
             do: {:ok, helper}
    end
  end

  def candidate(state, opts, epoch, target, version, descriptor, memberships, owner \\ nil) do
    case candidate_once(state, opts, epoch, target, version, descriptor, memberships, owner) do
      {{:error, :stale_group_version}, state} when is_nil(owner) ->
        retry_initial_candidate(state, opts, epoch, target, version, descriptor, memberships)

      result ->
        result
    end
  end

  defp retry_initial_candidate(state, opts, epoch, target, version, descriptor, memberships) do
    execution = state.executions[opts.execution_lease]

    with {:ok, bytes} <- Retained.copy_bytes(memberships, opts.max_manifest_bytes) do
      case ResourceManager.transition(
             state,
             Resources.reserve(
               ResourceManager.ledger(state),
               execution.arena,
               opts.execution_lease,
               :scratch,
               bytes + 4096,
               self()
             )
           ) do
        {{:ok, receipt}, state} ->
          case adopt_owner(state, receipt, execution.worker) do
            {:ok, ^receipt, state} ->
              {result, state} =
                retry_current_memberships(
                  state,
                  opts,
                  epoch,
                  target,
                  version,
                  descriptor,
                  memberships
                )

              {result, ResourceManager.release_owner(state, receipt)}

            {error, state} ->
              {error, state}
          end

        {error, state} ->
          {ResourceManager.credit_reply(state, error, opts.execution_lease), state}
      end
    else
      error -> {error, state}
    end
  end

  defp retry_current_memberships(state, opts, epoch, target, version, descriptor, memberships) do
    groups = state.exports[{opts[:scope], opts.generation}].helper.groups

    current =
      Enum.reduce_while(memberships, {:ok, %{}}, fn {id, _}, {:ok, found} ->
        case groups[id] do
          %{version: version} -> {:cont, {:ok, Map.put(found, id, version)}}
          _ -> {:halt, {:error, :unknown_css_group}}
        end
      end)

    with {:ok, current} <- current do
      case candidate_once(state, opts, epoch, target, version, descriptor, current, nil) do
        {{:ok, _}, state} -> {:superseded, state}
        result -> result
      end
    else
      error -> {error, state}
    end
  end

  defp candidate_once(state, opts, epoch, target, version, descriptor, memberships, owner) do
    change(
      state,
      opts,
      epoch,
      fn record ->
        with %{public_id: public} <- record.target_contexts[target],
             true <-
               (is_map(descriptor) and descriptor[:public_id] === public) or
                 {:error, :invalid_public_id} do
          descriptor = %{descriptor | public_id: public}

          case Export.candidate(record.helper, target, version, descriptor, memberships, owner) do
            {status, next_version, helper} when status in [:ok, :existing] ->
              {:reply, {:ok, next_version}, %{record | helper: helper}}

            error ->
              error
          end
        else
          nil -> {:error, :missing_target_source}
          error -> error
        end
      end,
      true
    )
  end

  def refresh_batch(state, opts, job, receipt, epoch, limit, metadata)
      when is_integer(limit) and limit in 1..16 do
    key = {opts[:scope], opts.generation}
    worker = state.executions[opts.execution_lease].worker

    with true <- job.kind in [:fetch, :interpret, :css_settlement],
         %{epoch: ^epoch, failure: nil} = record <- state.exports[key],
         true <- receipt !== metadata,
         true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
         true <- is_nil(state.executions[opts.execution_lease][:export_refresh]),
         %{kind: :snapshot, actual: nil, capacity: capacity} <-
           Resources.receipt(state.resources, receipt) do
      refresh_reply(state, opts, record, receipt, capacity, limit, metadata)
    else
      _ -> {{:error, :stale_export}, state}
    end
  end

  def refresh_batch(state, _opts, _job, _receipt, _epoch, _limit, _metadata),
    do: {{:error, :invalid_batch_limit}, state}

  def group_versions(state, opts, epoch, groups, receipt) do
    worker = state.executions[opts.execution_lease].worker

    with %{epoch: ^epoch, failure: nil, helper: %{phase: :admitting} = helper} <-
           state.exports[{opts[:scope], opts.generation}],
         true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
         %{kind: :snapshot, actual: nil, capacity: capacity} <-
           Resources.receipt(state.resources, receipt),
         {:ok, versions} <- selected_group_versions(helper, groups, capacity - 4096, 16, %{}),
         {:ok, bytes} <- Retained.copy_bytes(versions, capacity) do
      case ResourceManager.transition(
             state,
             Resources.commit(state.resources, receipt, opts.execution_lease, bytes)
           ) do
        {:ok, state} -> {{:ok, versions}, state}
        {error, state} -> {error, state}
      end
    else
      {:error, _} = error -> {error, state}
      _ -> {{:error, :stale_export}, state}
    end
  end

  defp selected_group_versions(_helper, [], _remaining, _count, versions), do: {:ok, versions}

  defp selected_group_versions(helper, [id | ids], remaining, count, versions)
       when remaining >= 0 and count > 0 do
    with %{version: version} <- helper.groups[id],
         {:ok, bytes} <- Retained.copy_bytes({id, version}, remaining),
         true <- bytes + 128 <= remaining or {:error, {:limit, :max_retained_bytes}} do
      selected_group_versions(
        helper,
        ids,
        remaining - bytes - 128,
        count - 1,
        Map.put(versions, id, version)
      )
    else
      nil -> {:error, :unknown_css_group}
      error -> error
    end
  end

  defp selected_group_versions(_helper, _ids, _remaining, _count, _versions),
    do: {:error, {:limit, :max_retained_bytes}}

  defp refresh_reply(state, opts, record, receipt, capacity, limit, metadata) do
    case reserve_refresh(state, opts, metadata) do
      {:ok, metadata, state} ->
        {reply, state} =
          select_refresh(state, opts, record, receipt, capacity, limit, metadata)

        if state.executions[opts.execution_lease][:export_refresh],
          do: {reply, state},
          else: {reply, ResourceManager.release_owner(state, metadata)}

      {error, state} ->
        {error, state}
    end
  end

  defp reserve_refresh(state, opts, receipt) do
    execution = state.executions[opts.execution_lease]
    lease = opts.execution_lease
    arena = execution.arena
    worker = execution.worker

    with true <- Authority.resource_current?(receipt, lease, worker),
         %{
           kind: :snapshot,
           lease: ^lease,
           arena: ^arena,
           executor: ^worker,
           actual: nil,
           capacity: @refresh_bytes,
           holders: holders
         } <- Resources.receipt(state.resources, receipt),
         %{status: :pending, lease: ^lease, arena: ^arena, origin: ^worker} <- holders[self()] do
      adopt_owner(state, receipt, worker)
    else
      _ -> {{:error, :unfunded_export_reply}, state}
    end
  end

  defp adopt_owner(state, receipt, worker) do
    case ResourceManager.transition(state, Resources.adopt(state.resources, receipt, self())) do
      {:ok, state} ->
        {_, state} =
          ResourceManager.transition(state, Resources.release(state.resources, receipt, worker))

        {:ok, receipt, state}

      {error, state} ->
        state = ResourceManager.release_owner(state, receipt)

        {_, state} =
          ResourceManager.transition(state, Resources.release(state.resources, receipt, worker))

        {error, state}
    end
  end

  defp select_refresh(state, opts, record, receipt, capacity, limit, metadata) do
    eligible = fn target ->
      match?(%{status: :succeeded}, Frontier.outcome(state.scheduler.frontier, target))
    end

    owner = {opts.execution_lease, receipt}

    case Export.refresh_batch(record.helper, limit, eligible, owner) do
      {:ok, ids, visited, helper} ->
        ceiling = reply_ceiling(opts, capacity)

        with {:ok, rows} <- refresh_rows(record, helper, ids, ceiling),
             payload = {:batch, rows, visited},
             {:ok, bytes} <- Retained.copy_bytes(payload, ceiling),
             {:ok, grown} <- grow_owner(state, opts, %{record | helper: helper}) do
          case commit_reply(grown, opts, receipt, capacity, bytes) do
            {:ok, state} ->
              remember_refresh(state, opts, receipt, metadata, owner, ids, helper, payload)

            {error, _grown} ->
              {error, state}
          end
        else
          {:unfunded, error} ->
            {ResourceManager.shortfall_reply(state, error, opts.execution_lease), state}

          error ->
            {error, state}
        end

      # Nothing was visited, so nothing changed.
      {status, _helper} when status in [:waiting, :done] ->
        {status, state}

      error ->
        {error, state}
    end
  end

  # A funded reply is measured against `:max_manifest_bytes`, not against the
  # small receipt that the client reserves for it.
  defp reply_ceiling(opts, capacity), do: max(capacity, opts[:max_manifest_bytes] || capacity)

  # Raises the reply receipt to the measured copy before the Store replies, so
  # credit is reserved before the client allocates the copy, then commits it.
  # A raise that other work's credit blocks leaves the reply unapplied.
  defp commit_reply(state, opts, receipt, capacity, bytes) do
    lease = opts.execution_lease

    with {:ok, state} <- extend_reply(state, receipt, lease, capacity, bytes),
         do:
           ResourceManager.transition(
             state,
             Resources.commit(state.resources, receipt, lease, bytes)
           )
  end

  defp extend_reply(state, _receipt, _lease, capacity, bytes) when bytes <= capacity,
    do: {:ok, state}

  defp extend_reply(state, receipt, lease, _capacity, bytes) do
    extended = Resources.extend(ResourceManager.ledger(state), receipt, lease, bytes)

    case ResourceManager.transition(state, extended) do
      {:ok, state} -> {:ok, state}
      {error, state} -> {ResourceManager.shortfall_reply(state, error, lease), state}
    end
  end

  defp remember_refresh(state, _opts, _receipt, _metadata, _owner, [], _helper, payload),
    do: {{:ok, payload}, state}

  defp remember_refresh(state, opts, receipt, metadata, owner, ids, helper, payload) do
    selected = Map.new(ids, &{&1, helper.targets[&1].version})
    run = {opts[:scope], opts.generation}

    batch = %{
      owner: owner,
      receipt: receipt,
      metadata: metadata,
      selected: selected,
      epoch: state.exports[run].epoch,
      css_epoch: state.exports[run].css_epoch,
      run: run
    }

    case Retained.bytes(batch, @refresh_bytes) do
      {:ok, _} ->
        execution = Map.put(state.executions[opts.execution_lease], :export_refresh, batch)

        {{:ok, payload},
         %{state | executions: Map.put(state.executions, opts.execution_lease, execution)}}

      {:error, reason} ->
        state =
          case Export.release_refresh(helper, owner, Map.to_list(selected)) do
            {:ok, helper} -> put(state, run, %{state.exports[run] | helper: helper})
            {:error, cleanup_reason} -> fail(state, run, cleanup_reason)
          end

        {{:error, reason}, state}
    end
  end

  # What a refresh can be refused for now and not later.
  @passing [
    :stale,
    :stale_assignment,
    :stale_epoch,
    :stale_export,
    :stale_group_version,
    :stale_operation,
    :stale_refresh,
    :stale_resource,
    :stale_source,
    :stale_write,
    :superseded,
    :credit_busy,
    :source_busy,
    :operation_pending,
    :pending_io
  ]

  @doc """
  Ends the export with the reason that a refresh failed for. The rows of a refresh that
  was refused for now wait for another one, which `unfinished/2` provides.
  """
  def refresh_failed(state, opts, epoch, reason) do
    key = {opts[:scope], opts.generation}

    case state.exports[key] do
      %{epoch: ^epoch, failure: nil, helper: %{phase: :admitting}} = record ->
        refused(state, key, record, reason)

      _ ->
        state
    end
  end

  # An attempt's time is that of the job that the refresh was in.
  defp refused(state, key, record, {:deadline, _kind} = reason),
    do: put(state, key, %{record | refresh_error: reason})

  defp refused(state, _key, _record, reason) when reason in @passing, do: state
  defp refused(state, key, _record, reason), do: fail(state, key, reason)

  def release_refresh(state, opts, epoch, receipt) do
    case state.executions[opts.execution_lease] do
      %{export_refresh: %{epoch: ^epoch, receipt: ^receipt}} ->
        release_refresh(state, opts.execution_lease)

      _ ->
        {{:ok, false}, state}
    end
  end

  defp release_refresh(state, lease) do
    case state.executions[lease] do
      %{export_refresh: batch} = execution when not is_nil(batch) ->
        state = %{
          state
          | executions: Map.put(state.executions, lease, Map.delete(execution, :export_refresh))
        }

        {reply, state} = requeue_refresh(state, batch)
        {reply, ResourceManager.release_owner(state, batch.metadata)}

      _ ->
        {{:ok, false}, state}
    end
  end

  defp requeue_refresh(state, batch) do
    case state.exports[batch.run] do
      %{epoch: epoch, failure: nil, helper: %{phase: :admitting} = helper} = record
      when epoch === batch.epoch ->
        progressed? =
          record.css_epoch != batch.css_epoch or
            Enum.any?(batch.selected, fn {target, version} ->
              row = helper.targets[target]
              not row.dirty? or row.version != version
            end)

        case Export.release_refresh(helper, batch.owner, Map.to_list(batch.selected)) do
          {:ok, helper} -> {{:ok, progressed?}, put(state, batch.run, %{record | helper: helper})}
          {:error, reason} -> {{:error, reason}, fail(state, batch.run, reason)}
        end

      _ ->
        {{:ok, false}, state}
    end
  end

  defp refresh_rows(record, helper, ids, capacity) do
    Enum.reduce_while(ids, {:ok, [], 4096}, fn id, {:ok, rows, used} ->
      row = helper.targets[id]
      descriptor = row.descriptor
      staged = helper.staged
      source = staged[descriptor.source_operation]
      lexical = staged[descriptor.lexical_operation]
      bound = if row.bound, do: staged[row.bound.operation]

      assigned = record.target_contexts[id]
      dispatch = dispatch_context(assigned.dispatch_context)
      representation = helper.manifest.targets[id].representation_id

      assignment =
        assignment(
          %{record | helper: helper},
          id,
          representation,
          %{assigned | dispatch_context: dispatch}
        )

      raw = {descriptor, row.memberships, source, lexical, bound, row.bound, assignment}

      with {:ok, bytes} <- Retained.copy_bytes(raw, max(div(capacity - used, 2), 0)),
           next = used + 4096 + 2 * bytes,
           true <- next <= capacity or {:error, {:limit, :max_retained_bytes}} do
        groups =
          Map.new(row.memberships, fn {group, _} -> {group, helper.groups[group].version} end)

        payload = %{
          target: id,
          version: row.version,
          descriptor: descriptor,
          source: source,
          lexical: lexical,
          bound: bound,
          bound_descriptor: row.bound,
          assignment: assignment,
          groups: groups
        }

        {:cont, {:ok, [payload | rows], next}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows, _} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  def refresh_candidate(state, opts, job, epoch, target, version, descriptor, memberships) do
    with {:ok, owner} <- refresh_target(state, opts, job, epoch, target, version) do
      {reply, state} =
        candidate(state, opts, epoch, target, version, descriptor, memberships, owner)

      state =
        case reply do
          {:ok, version} -> update_refresh_version(state, opts.execution_lease, target, version)
          _ -> state
        end

      {reply, state}
    else
      error -> {error, state}
    end
  end

  def refresh_discovered(state, opts, job, epoch, target, version, groups, bound, edges) do
    case refresh_target(state, opts, job, epoch, target, version) do
      {:ok, _owner} -> discovered(state, opts, epoch, target, version, groups, bound, edges)
      :superseded -> superseded_refresh(state, opts, epoch, target, bound)
      error -> {error, state}
    end
  end

  defp refresh_target(state, opts, job, epoch, target, version) do
    run = {opts[:scope], opts.generation}

    with true <- job.kind in [:fetch, :interpret, :css_settlement],
         %{epoch: ^epoch, failure: nil, helper: %{phase: :admitting, targets: targets}} <-
           state.exports[run],
         %{epoch: ^epoch, selected: selected, owner: owner} <-
           state.executions[opts.execution_lease][:export_refresh],
         true <- selected[target] === version,
         %{job: canonical} <- state.scheduler.frontier.jobs[target],
         true <- canonical.kind in [:fetch, :interpret],
         true <- Frontier.run_key(canonical) === run do
      case targets[target] do
        %{dirty?: true, version: ^version, refresh_owner: ^owner} -> {:ok, owner}
        _ -> :superseded
      end
    else
      _ -> {:error, :stale_refresh}
    end
  end

  # The refresh lost its target before discovery; its staged bound version goes too.
  defp superseded_refresh(state, opts, epoch, target, bound) do
    case change(state, opts, epoch, &superseded(&1, target, bound)) do
      {{:superseded, released}, state} ->
        discard(state.exports[{opts[:scope], opts.generation}], released)
        {:superseded, state}

      result ->
        result
    end
  end

  defp update_refresh_version(state, lease, target, version) do
    execution = state.executions[lease]
    batch = execution.export_refresh
    batch = %{batch | selected: Map.put(batch.selected, target, version)}
    %{state | executions: Map.put(state.executions, lease, %{execution | export_refresh: batch})}
  end

  # The files of released plans are discarded only once the owner has committed
  # the decision that released them.
  def discovered(state, opts, epoch, target, version, groups, bound, edges) do
    result =
      change(
        state,
        opts,
        epoch,
        fn record ->
          case Export.discovered(record.helper, target, version, groups, bound, edges) do
            {:ok, helper, released} ->
              with {:ok, record} <- rested(%{record | helper: helper}, target),
                   do: {:reply, {:ok, released}, record}

            {:existing, helper} ->
              {:reply, {:ok, []}, %{record | helper: helper}}

            {:superseded, helper} ->
              superseded(%{record | helper: helper}, target, bound)

            error ->
              error
          end
        end,
        true
      )

    case result do
      {{status, released}, state} when status in [:ok, :superseded] ->
        discard(state.exports[{opts[:scope], opts.generation}], released)
        {status, state}

      result ->
        result
    end
  end

  # A discovery that was superseded leaves the bound version it staged unused.
  defp superseded(record, target, bound) do
    prefix = assignment_prefix(record, target)

    with {:ok, helper, released} <- Export.discard_bound(record.helper, target, bound, prefix),
         do: {:reply, {:superseded, released}, %{record | helper: helper}}
  end

  defp assignment_prefix(record, target) do
    case record.target_contexts[target] do
      %{} = assigned -> bound_prefix(assigned)
      nil -> nil
    end
  end

  defp discard(%{filesystem: filesystem}, plans) when is_pid(filesystem),
    do: Enum.each(plans, &Filesystem.discard(filesystem, &1.area, &1.path))

  defp discard(_record, _plans), do: :ok

  def settle(state, %{kind: kind} = job, outcome) when kind in [:fetch, :interpret] do
    key = Crawler.Frontier.run_key(job)

    case state.exports[key] do
      nil ->
        {:ok, state}

      # A failed export holds no reservation for the growth and no longer closes.
      %{failure: failure} when not is_nil(failure) ->
        {:ok, state}

      record ->
        with {:ok, helper} <- admit(record.helper, record.epoch, job),
             {:ok, helper} <- settle_helper(helper, record.epoch, job.id, outcome),
             {:ok, record} <- rested(%{record | helper: helper}, job.id) do
          record = settling(record, job.id)
          {:ok, progress(put(state, key, record), key)}
        else
          error -> error
        end
    end
  end

  def settle(state, %{kind: :finalize} = job, %Outcome{status: status} = outcome) do
    key = Frontier.run_key(job)

    case state.exports[key] do
      %{helper: %{finalizer: %{id: target}}} = record when target === job.id ->
        if status == :succeeded and record.helper.manifest.state == :ready,
          do: {:ok, state},
          else: {:ok, fail(state, key, outcome.reason || :finalizer_failed)}

      _ ->
        {:ok, state}
    end
  end

  def settle(state, job, _outcome), do: {:ok, progress(state, Frontier.run_key(job))}

  # With `wait?`, a growth that other work's credit blocks answers
  # `{:error, :credit_busy}` unapplied, and the client asks again.
  def change(state, opts, epoch, callback, wait? \\ false) do
    key = {opts[:scope], opts.generation}

    case state.exports[key] do
      %{epoch: ^epoch, failure: reason} when not is_nil(reason) ->
        {{:error, reason}, state}

      %{epoch: ^epoch} = record ->
        case callback.(record) |> funded(state, opts, record) do
          {:reply, reply, next} -> {reply, put(state, key, next)}
          {:unfunded, error} -> unfunded(state, key, opts, error, wait?)
          {:superseded, _helper} -> {:superseded, state}
          {:error, _reason} = error -> {error, export_limit(state, key, error)}
        end

      _ ->
        {{:error, :stale_export}, state}
    end
  end

  @export_limits [
    :max_manifest_bytes,
    :max_staged_bytes,
    :max_staged_metadata_bytes,
    :max_files,
    :max_artifacts,
    :max_edges,
    :max_targets,
    :max_representations
  ]

  @doc "An export-wide cap stays exceeded, so the archive cannot complete."
  def export_limit(state, key, {:error, {:limit, limit} = reason}) when limit in @export_limits,
    do: fail(state, key, reason)

  def export_limit(state, _key, _error), do: state

  defp create(state, opts, key) do
    with {:ok, root, destination} <- path(opts.save_to),
         limits = Crawler.Limits.export(opts),
         id = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower),
         epoch = make_ref(),
         {:ok, helper} <- Export.new(id, key, epoch, limits),
         bytes = charge(%{helper: helper, settling_bytes: 0}),
         :ok <- export_admission(state, key, bytes, opts),
         {:ok, automatic} <- automatic_options(opts) do
      record = %{
        id: id,
        epoch: epoch,
        run: key,
        root: root,
        destination: destination,
        limits: limits,
        helper: helper,
        filesystem: nil,
        receipt: nil,
        nonce: nil,
        phase: :unopened,
        retired?: false,
        failure: nil,
        cleanup_failure: nil,
        limit: nil,
        document_limit: nil,
        document?: false,
        failed_document?: false,
        refresh_error: nil,
        unfinished: nil,
        waiters: %{},
        css_epoch: 0,
        css_commits: 0,
        settling: %{},
        settling_bytes: 0,
        custody: %{},
        dispatch_base: nil,
        target_contexts: %{},
        source_owners: %{},
        source_waiters: Ring.new(),
        source_ready: Ring.new(),
        source_scheduled?: false,
        automatic: automatic,
        driver: nil,
        terminal: nil,
        reserved_bytes: bytes
      }

      state = %{
        state
        | exports: Map.put(state.exports, key, record),
          export_bytes: state.export_bytes + bytes
      }

      {{:ok, context(record)}, state}
    else
      {:limited, reason} -> {{:error, {:limit, reason}}, state}
      {:blocked, _} -> {{:error, {:limit, :max_retained_bytes}}, state}
      {:error, _} = error -> {error, state}
    end
  end

  defp prepare_automatic(%{automatic: nil} = record, opts) do
    with {:ok, automatic} <- automatic_options(opts),
         do: {:ok, %{record | automatic: automatic}}
  end

  defp prepare_automatic(record, _opts), do: {:ok, record}

  defp automatic_options(%{queue: queue} = opts) when is_pid(queue),
    do: finalizer_projection(opts)

  defp automatic_options(_opts), do: {:ok, nil}

  defp finalizer_projection(opts) do
    options =
      Map.take(
        opts,
        Map.keys(Crawler.Limits.defaults()) ++
          [:scope, :generation, :run_deadline, :save_to, :workers]
      )

    with {:ok, retained} <- Retained.bytes(options, @driver_bytes),
         {:ok, copy} <- Retained.copy_bytes(options, @driver_bytes),
         true <-
           retained + copy <= @driver_bytes or {:error, {:limit, :max_retained_bytes}},
         do: {:ok, options}
  end

  def arm(state, opts, job, epoch) do
    key = {opts[:scope], opts.generation}

    with true <- job.kind in [:fetch, :interpret],
         %{epoch: ^epoch, failure: nil, helper: %{phase: :admitting} = helper} = record <-
           state.exports[key],
         # A later CSS revision can dirty a staged row again; refresh settles it before close.
         %{descriptor: descriptor} when not is_nil(descriptor) <- helper.targets[job.id],
         :ok <- destination(record, opts.save_to),
         {:ok, options} <- finalizer_projection(opts) do
      record = %{record | automatic: record.automatic || options}
      {:ok, progress(put(state, key, record), key)}
    else
      {:error, _} = error -> {error, state}
      _ -> {{:error, :unstaged_export}, state}
    end
  end

  def automatic_pending?(state, scope) do
    case state.scopes[scope] do
      nil ->
        false

      _ ->
        automatic_run_pending?(
          state.exports[{scope, Crawler.Store.State.generation(state, scope)}]
        )
    end
  end

  defp automatic_run_pending?(%{phase: :finishing}), do: true

  defp automatic_run_pending?(%{automatic: options, failure: nil, retired?: false} = record)
       when not is_nil(options),
       do: record.helper.manifest.state not in [:ready, :failed, :cancelled]

  defp automatic_run_pending?(_record), do: false

  def progress(state, key) do
    case state.exports[key] do
      %{
        automatic: automatic,
        driver: nil,
        failure: nil,
        retired?: false,
        helper: %{phase: :admitting}
      }
      when not is_nil(automatic) ->
        pending = Ring.put(state.export_pending, key)
        if not state.export_scheduled?, do: send(self(), :export_pending)
        %{state | export_pending: pending, export_scheduled?: true}

      _ ->
        state
    end
  end

  def schedule_pending(state) do
    if Ring.size(state.export_pending) > 0 and not state.export_scheduled? do
      send(self(), :export_pending)
      %{state | export_scheduled?: true}
    else
      state
    end
  end

  def run_driver(owner, nonce, options, closed, finalize) do
    owner_monitor = Process.monitor(owner)

    receive do
      {:activate_export_driver, ^nonce, monitor} when is_reference(monitor) ->
        result = finalize.(options, closed)

        result =
          case result do
            {:ok, :committed} -> :committed
            {:error, reason} -> failure_reason(reason)
            _ -> {:snapshot, :finalizer_failed}
          end

        send(owner, {:crawler_export_finalized, monitor, nonce, self(), result})

      {:DOWN, ^owner_monitor, :process, ^owner, _} ->
        :ok
    after
      Crawler.Deadline.remaining(options.run_deadline) -> :ok
    end
  end

  def driver_result(state, monitor, nonce, pid, result) do
    case state.export_drivers[monitor] do
      {key, ^pid} ->
        case state.exports[key] do
          %{driver: %{nonce: ^nonce, pid: ^pid} = driver} = record ->
            put(state, key, %{record | driver: %{driver | result: result}})

          _ ->
            state
        end

      _ ->
        state
    end
  end

  def next_driver(state) do
    case Ring.take(state.export_pending) do
      :empty ->
        {:empty, %{state | export_scheduled?: false}}

      {:ok, key, pending} ->
        state = %{state | export_pending: pending}
        reserve_driver(state, key)
    end
  end

  defp reserve_driver(state, key) do
    case state.exports[key] do
      %{
        automatic: options,
        driver: nil,
        failure: nil,
        retired?: false,
        helper: %{phase: :admitting}
      }
      when not is_nil(options) ->
        case close(state, options) do
          {{:ok, _closed}, %{exports: %{^key => %{limit: limit}}} = state}
          when not is_nil(limit) ->
            {:skip, fail_finalizer(state, key, limit)}

          {{:ok, closed}, state} ->
            nonce = make_ref()

            record = %{
              state.exports[key]
              | driver: %{nonce: nonce, pid: nil, monitor: nil, result: nil}
            }

            {{:launch, key, nonce, options, closed}, put(state, key, record)}

          {:busy, state} ->
            {:skip, unfinished(state, key)}

          # Other work holds the credit that closing needs; ask again shortly,
          # until the run deadline fails the close.
          {{:error, :credit_busy}, state} ->
            Process.send_after(self(), {:export_close_retry, key}, @close_retry)
            {:skip, state}

          {{:error, reason}, state} ->
            {:skip, fail(state, key, reason)}
        end

      _ ->
        {:skip, state}
    end
  end

  # Rows that a refresh left are another's to finish only while there is other work.
  # With none left, a CSS runner refreshes them, for as long as that makes progress. A
  # job of the run that succeeded without its page can have no other.
  defp unfinished(state, key) do
    with true <- quiescent?(state, key) do
      record = state.exports[key]
      work = Export.unfinished(record.helper)

      cond do
        Enum.any?(work.unstaged, &queued?(state, &1)) -> fail(state, key, :unstaged_metadata)
        work.left == 0 -> state
        true -> refresh_unfinished(state, key, record, work)
      end
    else
      _ -> state
    end
  end

  # A direct call brings its own work, so a later one can still stage the target.
  defp queued?(state, target) do
    {_scope, _generation, queue} = state.scheduler.frontier.jobs[target].job.authority
    is_pid(queue)
  end

  defp refresh_unfinished(state, key, record, work) do
    versions = %{epoch: record.css_epoch, commits: record.css_commits}

    with %{} = unfinished <- Export.advanced(record.unfinished, work, versions),
         {:ok, state} <- Css.refresh(state, key, work.groups) do
      put(state, key, %{state.exports[key] | unfinished: unfinished})
    else
      _ -> fail(state, key, unfinished_reason(state, record, work.groups))
    end
  end

  @doc "Counts a result of a stylesheet group that its cache has kept."
  def css_committed(state, key) do
    case state.exports[key] do
      %{helper: %{phase: :admitting}} = record ->
        put(state, key, %{record | css_commits: record.css_commits + 1})

      _ ->
        state
    end
  end

  defp unfinished_reason(state, record, groups) do
    record.limit || Css.unsettled(state, record.run, groups) || record.document_limit ||
      record.refresh_error || :refresh_failed
  end

  def driver_started(state, key, nonce, pid, monitor)
      when is_pid(pid) and is_reference(monitor) do
    case state.exports[key] do
      %{driver: %{nonce: ^nonce, pid: nil} = driver} = record ->
        record = %{record | driver: %{driver | pid: pid, monitor: monitor}}

        state = %{
          put(state, key, record)
          | export_drivers: Map.put(state.export_drivers, monitor, {key, pid})
        }

        send(pid, {:activate_export_driver, nonce, monitor})
        state

      _ ->
        Process.exit(pid, :kill)
        state
    end
  end

  def driver_failed(state, key, nonce) do
    case state.exports[key] do
      %{driver: %{nonce: ^nonce, pid: nil}} = record ->
        state = put(state, key, %{record | driver: nil})
        fail_finalizer(state, key, :finalizer_start_failed)

      _ ->
        state
    end
  end

  def driver_down(state, monitor, pid, _reason) do
    case state.export_drivers[monitor] do
      {key, ^pid} ->
        state = %{state | export_drivers: Map.delete(state.export_drivers, monitor)}
        record = state.exports[key]
        state = put(state, key, %{record | driver: nil})

        state =
          if record.helper.manifest.state == :ready,
            do: state,
            else: fail_finalizer(state, key, driver_failure(record))

        if disposable_publication?(state, record) and is_nil(record.filesystem),
          do: drop(state, key),
          else: state

      _ ->
        state
    end
  end

  defp driver_failure(%{retired?: true}), do: :stale

  defp driver_failure(%{driver: %{result: result}})
       when not is_nil(result) and result != :committed,
       do: result

  defp driver_failure(_record), do: :finalizer_failed

  defp fail_finalizer(state, key, reason) do
    state = fail(state, key, reason)
    target = state.exports[key].helper.finalizer.id
    outcome = Outcome.from_result({:error, state.exports[key].failure})
    {_status, frontier} = Frontier.settle_job(state.scheduler.frontier, target, outcome)
    scheduler = %{state.scheduler | frontier: frontier}
    scheduler = Crawler.Store.Scheduler.observe_terminal(scheduler, target, :local)
    %{state | scheduler: scheduler}
  end

  defp path(value) when is_binary(value) and byte_size(value) in 1..4096 do
    if String.valid?(value) and not String.contains?(value, <<0>>) do
      value = Path.expand(value)
      {:ok, Path.dirname(value), Path.basename(value)}
    else
      {:error, :invalid_export_path}
    end
  end

  defp path(_value), do: {:error, :invalid_export_path}

  defp destination(_record, nil), do: :ok

  defp destination(record, value) do
    case path(value) do
      {:ok, root, destination} when root == record.root and destination == record.destination ->
        :ok

      _ ->
        {:error, :export_destination_changed}
    end
  end

  defp admit(helper, epoch, job) do
    case Export.admit(helper, epoch, job) do
      {status, helper} when status in [:ok, :existing] -> {:ok, helper}
      error -> error
    end
  end

  defp settle_helper(helper, epoch, target, outcome) do
    case Export.settle(helper, epoch, target, outcome) do
      {status, helper} when status in [:ok, :existing] -> {:ok, helper}
      error -> error
    end
  end

  # Like a job admission, an export that current credit blocks is admitted
  # while other work holds credit that it will release.
  defp export_admission(state, key, bytes, opts) do
    case Resources.admission(state.resources, key, bytes, 0, ResourceManager.options(state, opts)) do
      {:blocked, _} = blocked -> if ResourceManager.releasable?(state), do: :ok, else: blocked
      result -> result
    end
  end

  defp unfunded(state, key, opts, error, wait?) do
    if wait? and ResourceManager.credit_waits?(state, opts[:execution_lease]),
      do: {{:error, :credit_busy}, state},
      else: {error, fail(state, key, elem(error, 1))}
  end

  @doc """
  Stores an export record and charges what it holds now: the owner record plus
  its manifest and descriptors, which grow on demand up to `:max_manifest_bytes`,
  and what it reserved for settlements. A record that no longer admits work has
  no settlement left to pay, so its settlement reservations end here, whatever
  custody its writes still hold. A retired record keeps the rest of its charge
  until it is dropped.
  """
  def put(state, key, record) do
    record = end_settlements(record)

    %{reserved_bytes: previous, settling_bytes: settling} =
      Map.get(state.exports, key, record)

    charged =
      if record.retired?,
        do: max(charge(record), previous - settling),
        else: charge(record)

    %{
      state
      | exports: Map.put(state.exports, key, %{record | reserved_bytes: charged}),
        export_bytes: state.export_bytes + charged - previous
    }
  end

  defp end_settlements(%{failure: nil, helper: %{phase: :admitting}} = record), do: record
  defp end_settlements(record), do: %{record | settling: %{}, settling_bytes: 0}

  defp charge(%{helper: helper, settling_bytes: settling}),
    do: @owner_bytes + helper.manifest.metadata_bytes + helper.descriptor_bytes + settling

  @doc """
  Charges the record's growth, or answers `{:unfunded, error}`. A reservation
  that depends on the growth follows it, so the ledger that funds the
  reservation already counts the growth.
  """
  def grow_owner(state, opts, record) do
    with {:reply, :ok, record} <-
           funded({:reply, :ok, record}, state, opts, state.exports[record.run]),
         do: {:ok, put(state, record.run, record)}
  end

  # Charges `extra` beside the record until the record is stored again.
  defp grow_owner(state, opts, record, extra) do
    helper = %{record.helper | descriptor_bytes: record.helper.descriptor_bytes + extra}
    grow_owner(state, opts, %{record | helper: helper})
  end

  # A command that grows the export's charge needs that credit in both the
  # Store-wide and the run's retained budget. Without it the command is not
  # applied; `change/5` then ends the export at that limit.
  defp funded({:reply, _reply, next} = result, state, opts, record) do
    growth = charge(next) - record.reserved_bytes

    if growth <= 0 do
      result
    else
      capacity =
        Resources.capacity(state.resources, record.run, ResourceManager.options(state, opts))

      if growth <= min(capacity.global, capacity.run),
        do: result,
        else: {:unfunded, {:error, {:limit, :max_retained_bytes}}}
    end
  end

  defp funded(result, _state, _opts, _record), do: result
end

defmodule Crawler.Store.ExportRun.Lifecycle do
  @moduledoc false

  alias Crawler.Export.Filesystem
  alias Crawler.Frontier.Ring
  alias Crawler.Job
  alias Crawler.Store.Authority
  alias Crawler.Store.CssState
  alias Crawler.Store.Export
  alias Crawler.Store.ExportRun.Custody
  alias Crawler.Store.ExportRun.Refresh
  alias Crawler.Store.ExportRun.Shared
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained
  alias Crawler.Store.Server.Shared, as: ServerShared

  @driver_bytes 16_384
  # A settlement reservation's entry in its record.
  @settling_bytes 192
  @context_bytes 65_536
  @max_waiters 16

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

  # Other jobs have no page, whatever options they have.
  @page_kinds [:fetch, :interpret]

  # What these elements have is a document or a picture, which the response says.
  @embedding_tags ["iframe", "frame", "object", "embed"]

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
         (not Map.has_key?(state.scopes, opts[:scope]) and
            not Shared.published?(state.exports[key]) and
            match?(%{retired?: true}, state.exports[key])),
       do: status(state, opts, paused?),
       else: {:error, :stale}
  end

  defp readable_publication?(state, opts) do
    scope = opts[:scope]

    Map.has_key?(state.scopes, scope) and
      Crawler.Store.State.generation(state, scope) === opts[:generation] and
      Crawler.Store.State.queue_active?(state, scope, opts[:queue]) and
      Shared.published?(state.exports[{scope, opts[:generation]}])
  end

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
          growth = max(Shared.charge(record) - record.reserved_bytes, 0)
          state |> CssState.spend(credit, growth) |> Shared.put(key, record)

        {:error, reason} ->
          Shared.fail(state, key, reason)
      end
    end
  end

  @doc "Counts a result of a stylesheet group that its cache has kept."
  def css_committed(state, key) do
    case state.exports[key] do
      %{helper: %{phase: :admitting}} = record ->
        Shared.put(state, key, %{record | css_commits: record.css_commits + 1})

      _ ->
        state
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

      Shared.put(state, run, %{
        record
        | settling: settling,
          settling_bytes: record.settling_bytes + bytes
      })
    else
      _ -> state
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
          {{:ok, Shared.context(record)}, Shared.put(state, key, record)}
        else
          error -> {error, state}
        end
    end
  end

  def commit_admission(state, opts) do
    case state.exports[{opts[:scope], opts.generation}] do
      %{helper: %{phase: :admitting}, failure: nil} = record ->
        Authority.put_export_writer(opts[:scope], opts.generation, record.epoch, :open)
        Shared.progress(state, record.run)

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

  defp create(state, opts, key) do
    with {:ok, root, destination} <- path(opts.save_to),
         limits = Crawler.Limits.export(opts),
         id = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower),
         epoch = make_ref(),
         {:ok, helper} <- Export.new(id, key, epoch, limits),
         bytes = Shared.charge(%{helper: helper, settling_bytes: 0}),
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

      {{:ok, Shared.context(record)}, state}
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
      {:ok, Shared.progress(Shared.put(state, key, record), key)}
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

  # Like a job admission, an export that current credit blocks is admitted
  # while other work holds credit that it will release.
  defp export_admission(state, key, bytes, opts) do
    options = ResourceManager.options(state, opts)

    case Resources.admission(state.resources, key, bytes, 0, options) do
      {:blocked, _} = blocked -> if ResourceManager.releasable?(state), do: :ok, else: blocked
      result -> result
    end
  end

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
        Shared.funded_context(state, key, record, waiter)

      %{epoch: ^epoch, phase: :failed, failure: reason} ->
        {{:error, reason}, state}

      %{epoch: ^epoch} = record when map_size(record.waiters) < @max_waiters ->
        with true <- Authority.resource_current?(receipt, opts.execution_lease, worker),
             %{actual: nil, capacity: capacity} when capacity >= @context_bytes <-
               Resources.receipt(state.resources, receipt),
             {:ok, record, state} <- start_filesystem(record, state, opts) do
          record = %{record | waiters: Map.put(record.waiters, reference, waiter)}
          state = Shared.put(state, key, record)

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
          Shared.put(state, key, %{record | phase: :acquiring})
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

  def down(state, monitor, pid, reason) do
    case state.export_monitors[monitor] do
      {key, ^pid} ->
        state = %{
          state
          | export_monitors: Map.delete(state.export_monitors, monitor),
            export_actors: Map.delete(state.export_actors, pid)
        }

        # Verified DOWN: no queued write can run any more, so custody settles.
        state = Custody.release_all_custody(state, key)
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
      terminal_progress(
        Shared.put(state, key, %{record | terminal: %{terminal | result: result}}),
        key
      )
    else
      _ -> state
    end
  end

  defp filesystem_down(state, key, %{phase: :unacquired} = record, _reason) do
    state = Shared.put(state, key, %{record | filesystem: nil, phase: :failed})
    if record.retired?, do: drop(state, key), else: state
  end

  defp filesystem_down(state, key, %{terminal: terminal} = record, _reason)
       when not is_nil(terminal) do
    result = terminal.result || {:error, :cleanup_failed}
    terminal = %{terminal | down?: true, result: result}
    record = %{record | filesystem: nil, terminal: terminal}
    terminal_progress(Shared.put(state, key, record), key)
  end

  defp filesystem_down(state, key, %{phase: :dormant} = record, _reason) do
    failure = record.failure || :stale
    record = %{record | filesystem: nil, phase: :failed, failure: failure}
    state = Shared.reply_waiters(Shared.put(state, key, record), key, {:error, failure})
    if record.retired?, do: drop(state, key), else: state
  end

  defp filesystem_down(state, key, record, reason) do
    failure = record.failure || Shared.failure_reason({:filesystem_down, reason})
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

    Shared.reply_waiters(Shared.put(state, key, record), key, {:error, failure})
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
        Shared.put(state, key, %{
          record
          | phase: :cleanup_failed,
            cleanup_failure: {:snapshot, :cleanup_failed}
        })
    end
  end

  defp terminal_succeeded(state, key, record) do
    phase = if Shared.published?(record), do: :complete, else: :failed
    record = %{record | phase: phase, cleanup_failure: nil}
    state = state |> Shared.put(key, record) |> Shared.abandon(key)

    if record.retired? and
         (not Shared.published?(record) or Shared.disposable_publication?(state, record)),
       do: drop(state, key),
       else: state
  end

  @doc """
  Records a limit that stopped part of the run. The run continues, but its
  export, which lacks that part, closes with the limit instead of an archive.
  """
  def limit(state, _key, reason) when reason in @page_limits, do: state

  def limit(state, key, @page_deadline), do: document_limit(state, key, @page_deadline)

  def limit(state, key, {kind, _} = reason) when kind in [:limit, :deadline] do
    case state.exports[key] do
      %{limit: nil, failure: nil, helper: %{phase: :admitting}} = record ->
        Shared.put(state, key, %{record | limit: Shared.failure_reason(reason)})

      _ ->
        state
    end
  end

  def limit(state, _key, _reason), do: state

  @doc """
  Records a limit that stopped work of the run, so that work's pages are missing
  from the run's export too.
  """
  def stop_at_limit(state, scope, generation, reason) do
    state
    |> ServerShared.note_limit(scope, generation, reason)
    |> limit({scope, generation}, reason)
  end

  @doc "Like `stop_at_limit/4` for the limit that ended `job`."
  def stop_at_job_limit(state, %{authority: {scope, generation, _queue}} = job, reason) do
    state
    |> ServerShared.note_limit(scope, generation, reason)
    |> job_limit({scope, generation}, job, reason)
  end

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

  @doc "Records that a document of the run succeeded or failed."
  def document(state, _key, %{kind: kind}, _outcome) when kind not in @page_kinds, do: state

  def document(state, _key, _job, %{reason: :control_document}), do: state

  def document(state, key, job, %{status: status}) when status in [:succeeded, :failed] do
    field = if status == :succeeded, do: :document?, else: :failed_document?

    with %{^field => false} = record <- state.exports[key],
         :document <- role(job),
         true <- page?(record, job) do
      Shared.put(state, key, %{record | field => true})
    else
      _ -> state
    end
  end

  def document(state, _key, _job, _outcome), do: state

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
        Shared.put(state, key, %{record | document_limit: reason})

      _ ->
        state
    end
  end

  def retire(state, key, dispose? \\ true) do
    case state.exports[key] do
      nil ->
        state

      %{helper: %{manifest: %{state: :ready}}} = record ->
        state = Shared.put(state, key, %{record | retired?: true})
        if dispose? and is_nil(record.filesystem), do: drop(state, key), else: state

      %{retired?: true} ->
        state

      record ->
        record = %{record | retired?: true, failure: record.failure || :stale}
        state = Shared.put(state, key, record)
        state = Shared.reply_waiters(state, key, {:error, :stale})
        state = Shared.wake_sources(state, key)
        if record.driver && is_pid(record.driver.pid), do: Process.exit(record.driver.pid, :kill)

        if is_nil(record.filesystem),
          do: drop(state, key),
          else: Shared.stop_filesystem(state, key, record)
    end
  end

  def execution_ended(state, lease) do
    state = elem(Refresh.release_refresh_lease(state, lease), 1)

    state =
      case state.executions[lease] do
        %{export_operation: {epoch, operation}, opts: opts} ->
          elem(
            Custody.abandon_reserved(
              state,
              Map.put(opts, :execution_lease, lease),
              epoch,
              operation
            ),
            1
          )

        _ ->
          state
      end

    case state.export_waiter_leases[lease] do
      nil -> state
      {reference, worker} -> Shared.cancel_waiter(state, reference, worker)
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
      state = Shared.put(state, key, record)

      if live_run?(state, record) do
        state = Shared.put(state, key, %{record | phase: :ready})
        Shared.reply_waiters(state, key, :ready)
      else
        retire(state, key)
      end
    else
      _ -> retire(state, key)
    end
  end

  defp acquired_result(state, {scope, generation} = key, record, {:error, :unclaimed, reason}) do
    failure = Shared.failure_reason(reason)

    if Crawler.Store.State.current?(state, scope, generation),
      do: Authority.put_export_writer(scope, generation, record.epoch, :closed)

    state =
      Shared.put(state, key, %{record | phase: :unacquired, failure: record.failure || failure})

    state = Shared.reply_waiters(state, key, {:error, failure})
    Shared.wake_sources(state, key)
  end

  defp acquired_result(state, key, record, {:error, :partial, reason}) do
    record = partial_receipt(record, reason)
    Shared.fail(Shared.put(state, key, record), key, reason)
  end

  defp acquired_result(state, key, _record, {:error, reason}), do: Shared.fail(state, key, reason)

  defp partial_receipt(record, {:setup, _reason, receipt}) do
    if receipt.root == record.root and receipt.destination == record.destination and
         receipt.mode == :managed and match?({:ok, _}, Retained.bytes(receipt, @context_bytes)),
       do: %{record | receipt: receipt},
       else: record
  end

  defp partial_receipt(record, _reason), do: record

  defp live_run?(state, %{run: {scope, generation}, retired?: retired?}) do
    not retired? and Crawler.Store.State.current?(state, scope, generation) and
      case state.scopes[scope].run_deadline do
        nil -> true
        deadline -> Crawler.Deadline.check(deadline) == :ok
      end
  end

  def source_drained(state, key) do
    case state.exports[key] do
      %{retired?: true, filesystem: nil} -> drop(state, key)
      _ -> state
    end
  end

  def drop(state, key) do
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
          else: Shared.wake_sources(state, key)
    end
  end

  defp drop_record(state, key, record) do
    state = Custody.release_all_custody(state, key)

    %{
      state
      | exports: Map.delete(state.exports, key),
        export_pending: Ring.delete(state.export_pending, key),
        export_bytes: state.export_bytes - record.reserved_bytes
    }
  end
end

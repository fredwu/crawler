defmodule Crawler.Store.ExportRun.Finalizer do
  @moduledoc false

  alias Crawler.Export.Filesystem
  alias Crawler.Frontier
  alias Crawler.Frontier.Ring
  alias Crawler.Job.Outcome
  alias Crawler.Store.Authority
  alias Crawler.Store.CssState
  alias Crawler.Store.Export
  alias Crawler.Store.ExportRun.Lifecycle
  alias Crawler.Store.ExportRun.Shared
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  @close_retry 10
  @prepare_batch 16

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
    if Shared.quiescent?(state, record.run) do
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
           {:ok, state} <- Shared.grow_owner(candidate, opts, %{record | helper: helper}) do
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

  @doc "Register up to one bounded batch of prepared targets from their discovery records."
  def prepare(state, opts, job, epoch, token, cursor) do
    Shared.finalizer(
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
        case Shared.end_discovery(record, target) do
          {:ok, record} -> {:cont, {:ok, record}}
          error -> {:halt, error}
        end
      end)

    with {:ok, record} <- result, do: {:reply, {:ok, reply}, record}
  end

  @doc "Seals the export, and answers with the first batch of its artifacts."
  def seal(state, opts, job, receipt, epoch, token) do
    with {:ok, %{limit: nil} = record, capacity} <-
           finalizer_receipt(state, opts, job, receipt, epoch),
         :ok <- reached(record),
         true <-
           match?(%{close_proof: %{close_token: ^token}}, record.helper) or
             {:error, :stale_close} do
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
           Export.batch(record.helper, cursor, Shared.reply_ceiling(opts, capacity)),
         {:ok, reserved} <- Shared.grow_owner(state, opts, record, bytes),
         {:ok, reserved} <-
           Shared.extend_reply(reserved, receipt, opts.execution_lease, capacity, bytes),
         {:ok, helper} <- seal.(record.helper),
         payload =
           helper |> Export.payload(targets) |> Map.merge(%{targets: targets, next: next}),
         {:ok, reserved} <- Shared.grow_owner(reserved, opts, %{record | helper: helper}),
         {:ok, next} <-
           Shared.commit_reply(reserved, opts, receipt, max(bytes, capacity), bytes) do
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

  def commit(state, opts, job, epoch, token, seal, prepared, operation) do
    result =
      Shared.finalizer(state, opts, job, epoch, fn record ->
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
    Shared.start_terminal(state, key, record, :finish)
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

  def run_driver(owner, nonce, options, closed, finalize) do
    owner_monitor = Process.monitor(owner)

    receive do
      {:activate_export_driver, ^nonce, monitor} when is_reference(monitor) ->
        result = finalize.(options, closed)

        result =
          case result do
            {:ok, :committed} -> :committed
            {:error, reason} -> Shared.failure_reason(reason)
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
            Shared.put(state, key, %{record | driver: %{driver | result: result}})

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

            {{:launch, key, nonce, options, closed}, Shared.put(state, key, record)}

          {:busy, state} ->
            {:skip, unfinished(state, key)}

          # Other work holds the credit that closing needs; ask again shortly,
          # until the run deadline fails the close.
          {{:error, :credit_busy}, state} ->
            Process.send_after(self(), {:export_close_retry, key}, @close_retry)
            {:skip, state}

          {{:error, reason}, state} ->
            {:skip, Shared.fail(state, key, reason)}
        end

      _ ->
        {:skip, state}
    end
  end

  # Rows that a refresh left are another's to finish only while there is other work.
  # With none left, a CSS runner refreshes them, for as long as that makes progress. A
  # job of the run that succeeded without its page can have no other.
  defp unfinished(state, key) do
    with true <- Shared.quiescent?(state, key) do
      record = state.exports[key]
      work = Export.unfinished(record.helper)

      cond do
        Enum.any?(work.unstaged, &queued?(state, &1)) ->
          Shared.fail(state, key, :unstaged_metadata)

        work.left == 0 ->
          state

        true ->
          refresh_unfinished(state, key, record, work)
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
         {:ok, state} <- CssState.refresh(state, key, work.groups) do
      Shared.put(state, key, %{state.exports[key] | unfinished: unfinished})
    else
      _ -> Shared.fail(state, key, unfinished_reason(state, record, work.groups))
    end
  end

  defp unfinished_reason(state, record, groups) do
    record.limit || CssState.unsettled(state, record.run, groups) || record.document_limit ||
      record.refresh_error || :refresh_failed
  end

  def driver_started(state, key, nonce, pid, monitor)
      when is_pid(pid) and is_reference(monitor) do
    case state.exports[key] do
      %{driver: %{nonce: ^nonce, pid: nil} = driver} = record ->
        record = %{record | driver: %{driver | pid: pid, monitor: monitor}}

        state = %{
          Shared.put(state, key, record)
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
        state = Shared.put(state, key, %{record | driver: nil})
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
        state = Shared.put(state, key, %{record | driver: nil})

        state =
          if record.helper.manifest.state == :ready,
            do: state,
            else: fail_finalizer(state, key, driver_failure(record))

        if Shared.disposable_publication?(state, record) and is_nil(record.filesystem),
          do: Lifecycle.drop(state, key),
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
    state = Shared.fail(state, key, reason)
    target = state.exports[key].helper.finalizer.id
    outcome = Outcome.from_result({:error, state.exports[key].failure})
    {_status, frontier} = Frontier.settle_job(state.scheduler.frontier, target, outcome)
    scheduler = %{state.scheduler | frontier: frontier}
    scheduler = Crawler.Store.Scheduler.observe_terminal(scheduler, target, :local)
    %{state | scheduler: scheduler}
  end
end

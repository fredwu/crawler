defmodule Crawler.Store.Server.Shared do
  @moduledoc false

  # Shared checks and small effects for the handler modules: run, queue, and
  # execution currency, limit notes, frontier and queue-ticket scheduling, and
  # release of rejected pre-granted copies. It owns no state.

  alias Crawler.Store.Authority
  alias Crawler.Store.DB
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Settlements
  alias Crawler.Store.State

  def reusable_source(state, %{disposition: :candidate, dependency: :initial}, _opts),
    do: {true, state}

  def reusable_source(
        state,
        %{disposition: :candidate, dependency: {:redirect_jar, proof}},
        opts
      ) do
    case Crawler.Store.CookieProof.validate(state, opts[:scope], opts[:generation], opts, proof) do
      {{:ok, %{verdict: :current}}, state} -> {true, state}
      {_result, state} -> {false, state}
    end
  end

  def reusable_source(state, _receipt, _opts), do: {false, state}

  def terminate_owned_executor(%{worker: worker, observer: observer}) when is_pid(observer),
    do: Process.exit(worker, :kill)

  def terminate_owned_executor(_record), do: :ok

  def retirement_result(state, {scope, generation} = key) do
    case state.scheduler.frontier.runs[key] do
      %{retired_outcome: %{status: :limited, reason: reason}} ->
        {:error, reason}

      _ ->
        scope_retirement_result(state, scope, generation)
    end
  end

  def frontier_count(state, scope, counter) do
    if Map.has_key?(state.scopes, scope) do
      key = {scope, State.generation(state, scope)}

      case counter do
        :pending -> Crawler.Frontier.pending(state.scheduler.frontier, key)
        :inflight -> Crawler.Frontier.inflight(state.scheduler.frontier, key)
      end
    else
      0
    end
  end

  def schedule_frontier(%{scheduler_scheduled?: true} = state), do: state

  def schedule_frontier(state) do
    send(self(), :frontier_transition)
    %{state | scheduler_scheduled?: true}
  end

  def alias_representation?(state, opts) do
    case state.scheduler.claims[opts[:scheduler_claim]] do
      %{representation: representation, job: target} ->
        representation === opts[:representation_id] and target === opts[:target_handle]

      _ ->
        false
    end
  end

  def current_claim_execution?(state, opts, worker) do
    claim = opts[:scheduler_claim]

    case state.executions[opts[:execution_lease]] do
      %{worker: ^worker, opts: %{scheduler_claim: ^claim} = owned} ->
        Authority.execution_current?(opts[:execution_lease], worker) and
          {opts[:scope], opts[:generation], opts[:queue]} ===
            {owned[:scope], owned[:generation], owned[:queue]} and
          current_work?(
            state,
            opts[:execution_lease],
            owned[:scope],
            owned[:generation],
            owned[:queue]
          )

      _ ->
        false
    end
  end

  def reject_export_pregrant(state, {:export, opts, command}, worker) do
    case command do
      {:funded_command, receipt, _, _} ->
        release_rejected_pregrant(state, opts, worker, receipt, :response)

      {:funded_reply, _, {:refresh_batch, _, _, metadata}} ->
        release_rejected_pregrant(state, opts, worker, metadata, :snapshot)

      _ ->
        state
    end
  end

  def reject_export_pregrant(state, _request, _worker), do: state

  def reject_source_pregrant(state, {:source_cache, opts, command}, worker) do
    receipt =
      case command do
        {:acquire, _, _, receipt} when is_reference(receipt) ->
          receipt

        {:acquire_decoded, _, receipt} when is_reference(receipt) ->
          receipt

        {kind, _, %{copy_receipt: receipt}}
        when kind in [:publish, :publish_decoded] and is_reference(receipt) ->
          receipt

        _ ->
          nil
      end

    release_rejected_pregrant(state, opts, worker, receipt, :response)
  end

  def reject_source_pregrant(state, {:complete_page, _, _, _, _, _, receipt}, worker),
    do: reject_alias_completion(state, receipt, worker)

  def reject_source_pregrant(state, {:claim_custom_storage, opts, receipt}, worker),
    do: release_rejected_pregrant(state, opts, worker, receipt, :source)

  def reject_source_pregrant(state, {:settlement_payload, _, _, opts, receipt}, worker),
    do: release_rejected_pregrant(state, opts, worker, receipt, :source)

  def reject_source_pregrant(state, {:retain_alias, _, _, _, opts, receipt}, worker),
    do: release_rejected_pregrant(state, opts, worker, receipt, :source)

  def reject_source_pregrant(state, _request, _worker), do: state

  def clear_physical_source(state, lease) do
    Crawler.Store.SourceWitness.clear(state, lease)
  end

  def remember_physical_source(state, lease, source),
    do: Crawler.Store.SourceWitness.remember(state, lease, source)

  def current_source_execution?(state, opts, worker) do
    target = opts[:target_handle]
    representation = opts[:representation_id]

    current_claim_execution?(state, opts, worker) and
      match?(
        %{job: ^target, representation: ^representation},
        state.scheduler.claims[opts[:scheduler_claim]]
      )
  end

  def release_rejected_pregrant(state, opts, worker, receipt, kind) do
    case Resources.receipt(state.resources, receipt) do
      %{kind: ^kind, holders: holders} ->
        case holders[self()] do
          %{status: :pending, origin: ^worker, lease: lease} when lease == opts.execution_lease ->
            elem(
              ResourceManager.transition(
                state,
                Resources.release(state.resources, receipt, self())
              ),
              1
            )

          _ ->
            state
        end

      _ ->
        state
    end
  end

  def relay_resource(receipt, lease, producer, holder, payload, reply_to, ref) do
    if Authority.resource_current?(receipt, lease, producer) and
         Authority.resource_current?(receipt, lease, holder) do
      send(holder, {:crawler_resource_delivery, receipt, lease, reply_to, ref, payload})
      :ok
    else
      {:error, :stale}
    end
  end

  def note_limit(state, scope, generation, {kind, _} = reason)
      when kind in [:limit, :deadline] do
    case state.scopes[scope] do
      %{reported_limit: nil} = run ->
        if State.generation(state, scope) === generation,
          do: State.put_scope(state, scope, %{run | reported_limit: reason}),
          else: state

      _ ->
        state
    end
  end

  def note_limit(state, _scope, _generation, _reason), do: state

  @doc """
  Records a limit that stopped work of the run, so that work's pages are missing
  from the run's export too.
  """
  def stop_at_limit(state, scope, generation, reason) do
    state
    |> note_limit(scope, generation, reason)
    |> Crawler.Store.ExportRun.limit({scope, generation}, reason)
  end

  @doc "Like `stop_at_limit/4` for the limit that ended `job`."
  def stop_at_job_limit(state, %{authority: {scope, generation, _queue}} = job, reason) do
    state
    |> note_limit(scope, generation, reason)
    |> Crawler.Store.ExportRun.job_limit({scope, generation}, job, reason)
  end

  def existing_claim_scope?(state, claim) do
    Map.has_key?(state.scopes, claim.scope) and
      State.generation(state, claim.scope) === claim.generation and
      State.queue_active?(state, claim.scope, claim.queue)
  end

  def counted_target?(state, target, run) when is_reference(target) do
    case state.scheduler.frontier.jobs[target] do
      %{job: job, outcome: %{status: :succeeded}} -> Crawler.Frontier.run_key(job) === run
      _ -> false
    end
  end

  def counted_target?(_state, _target, _run), do: true

  def count_completed_page(state, false, _scope), do: state

  def count_completed_page(state, _count, scope), do: count_page(state, scope)

  def count_page(state, scope) do
    key = {scope, State.generation(state, scope)}
    frontier = Crawler.Frontier.add_completed(state.scheduler.frontier, key, 1)
    %{state | scheduler: %{state.scheduler | frontier: frontier}}
  end

  def reject_alias_completion(state, receipt, worker) do
    case Resources.receipt(state.resources, receipt) do
      %{kind: :source, executor: ^worker, lease: lease} ->
        release_rejected_pregrant(state, %{execution_lease: lease}, worker, receipt, :source)

      _ ->
        state
    end
  end

  def arm_run_timer(run, scope, generation, deadline) do
    timer =
      run.run_timer ||
        Process.send_after(
          self(),
          {:expire_run, scope, generation},
          Crawler.Deadline.remaining(deadline)
        )

    %{run | run_deadline: deadline, run_timer: timer}
  end

  def arm_rotated_run_timer(state, scope) do
    case state.scopes[scope] do
      %{outcome: :open, run_deadline: %Crawler.Deadline{} = deadline} = run ->
        run = arm_run_timer(run, scope, State.generation(state, scope), deadline)
        State.put_scope(state, scope, run)

      _ ->
        state
    end
  end

  defp queue_ready?(state, queue),
    do:
      Crawler.Frontier.ready?(state.scheduler.frontier, queue) or Settlements.ready?(state, queue)

  def ensure_queue_ticket(state, queue) when is_pid(queue),
    do: Crawler.QueueTickets.ensure(queue, if(queue_ready?(state, queue), do: 1, else: 0))

  def ensure_queue_ticket(_state, _queue), do: :ok

  def monitor_queue(state, queue) when is_pid(queue) do
    if Map.has_key?(state.monitors, queue) do
      state
    else
      %{state | monitors: Map.put(state.monitors, queue, Process.monitor(queue))}
    end
  end

  def monitor_queue(state, _queue), do: state

  def admission_authorized?(state, lease, opts, reset?) do
    case lease do
      nil ->
        true

      lease ->
        case state.executions[lease] do
          %{opts: bound} ->
            not reset? and bound.scope === opts[:scope] and
              (is_nil(opts[:generation]) or bound.generation == opts[:generation]) and
              Authority.current?(bound.scope, bound.generation, bound.queue, lease)

          _ ->
            false
        end
    end
  end

  def current_work?(state, lease, scope, generation, queue) do
    execution? =
      case lease do
        nil ->
          true

        lease ->
          case state.executions[lease] do
            %{opts: bound} ->
              bound.scope === scope and (is_nil(generation) or bound.generation == generation) and
                (is_nil(queue) or bound.queue == queue) and
                Authority.current?(bound.scope, bound.generation, bound.queue, lease)

            _ ->
              false
          end
      end

    execution? and State.current?(state, scope, generation) and queue_available?(state, queue) and
      State.queue_active?(state, scope, queue)
  end

  def queue_available?(_state, nil), do: true

  def queue_available?(state, queue) when is_pid(queue) do
    Process.alive?(queue) and not MapSet.member?(state.closing, queue)
  end

  def queue_available?(_state, _queue), do: false

  def unregister_scope(scope), do: DB.drop_scope(scope)

  def resource_execution_current?(state, lease, worker) do
    case state.executions[lease] do
      %{worker: ^worker, preparation?: true, deadline: deadline} ->
        Process.alive?(worker) and Crawler.Deadline.check(deadline) == :ok

      _ ->
        Authority.execution_current?(lease, worker)
    end
  end

  def reply_consumed_resource(state, receipt) do
    case Resources.receipt(state.resources, receipt) do
      %{holders: holders} ->
        if match?(%{status: status} when status in [:pending, :abandoned], holders[self()]) do
          {_, state} =
            ResourceManager.transition(
              state,
              Resources.release(state.resources, receipt, self())
            )

          {:noreply, state}
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  defp scope_retirement_result(state, scope, generation) do
    case state.scopes[scope] do
      %{outcome: {:limited, reason}} ->
        if State.generation(state, scope) == generation,
          do: {:error, reason},
          else: {:error, :stale}

      _ ->
        {:error, :stale}
    end
  end
end

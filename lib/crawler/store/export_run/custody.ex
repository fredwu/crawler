defmodule Crawler.Store.ExportRun.Custody do
  @moduledoc false

  alias Crawler.Export.Plan
  alias Crawler.Store.Authority
  alias Crawler.Store.Export
  alias Crawler.Store.ExportRun.Shared
  alias Crawler.Store.Funding
  alias Crawler.Store.Holds
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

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
         {:ok, grown} <- Shared.grow_owner(state, opts, record),
         {:ok, custody, grown} <- take_custody(grown, execution, receipts, opts) do
      custody = Map.put(custody, :lease, opts.execution_lease)
      record = %{grown.exports[key] | custody: Map.put(record.custody, operation, custody)}
      {:ok, set_operation(Shared.put(grown, key, record), opts, {epoch, operation})}
    else
      %{epoch: ^epoch, failure: reason} when not is_nil(reason) ->
        {{:error, reason}, state}

      {:unfunded, error} ->
        {ResourceManager.credit_reply(state, error, opts.execution_lease), state}

      {:error, _} = error ->
        {error, Shared.export_limit(state, key, error)}

      # Custody that could not be taken was settled again; the owner's growth goes too.
      {error, %{} = grown} ->
        {error, Shared.put(grown, key, state.exports[key])}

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
        {:ok, Shared.put(state, key, %{record | helper: helper})}

      {{:ok, _ticket}, {:existing, _helper}} ->
        {:ok, state}

      {{:ok, _ticket}, {:error, reason}} ->
        {{:error, reason}, Shared.fail(state, key, reason)}

      {{:error, reason}, _written} ->
        {{:error, Shared.failure_reason(reason)}, Shared.fail(state, key, reason)}

      _ ->
        {{:error, :invalid_write_result}, Shared.fail(state, key, :invalid_write_result)}
    end
  end

  # The write reserved this record's charge, so the confirmation cannot be
  # short of credit.
  defp rendered(state, opts, job, epoch, seal, target, operation) do
    Shared.finalizer(state, opts, job, epoch, fn record ->
      with {:ok, helper} <- Export.rendered(record.helper, epoch, seal, target, operation),
           {:ok, helper} <- Export.drop_output(helper, operation),
           do: {:reply, :ok, %{record | helper: helper}}
    end)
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
    Enum.reduce_while(
      receipts,
      {:ok, %{created: [], shared: []}, state},
      fn receipt, {:ok, custody, state} ->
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
      end
    )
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
        state = Shared.put(state, key, %{record | custody: Map.delete(all, operation)})
        settle_custody(state, custody)

      _ ->
        state
    end
  end

  def release_all_custody(state, key) do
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
      {:ok, Shared.fail(state, key, io_failure(execution))}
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
end

defmodule Crawler.Store.ExportSource do
  @moduledoc false

  # One execution stages each representation's source; others wait for it. An
  # owner keeps at most @batch waiters. Excess callers get `:source_busy` and
  # back off within their own deadline, so contention never fails the export.
  # They count as waiting for that owner until they ask again.
  # Each owner or waiter is charged @metadata until its role clears.

  alias Crawler.Deadline
  alias Crawler.Frontier.Ring
  alias Crawler.Store.Authority
  alias Crawler.Store.CreditLedger
  alias Crawler.Store.Export
  alias Crawler.Store.ExportRun
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  @metadata 4_096
  @batch 16

  @doc "Whether `lease` still owns this source and has all the waiters that it may have."
  def full?(state, run, representation, lease) do
    case state.exports[run] do
      %{source_owners: %{^representation => %{lease: ^lease, waiters: waiters}}} ->
        Ring.size(waiters) >= @batch

      _ ->
        false
    end
  end

  @doc "What the owners and waiters of `run` are charged."
  def held(state, run) do
    roles = for {_lease, %{export_source: %{run: ^run}}} <- state.executions, do: @metadata
    Enum.sum(roles)
  end

  def info(state, opts, job, receipt, epoch, from) do
    key = {opts.scope, opts.generation}
    execution = state.executions[opts.execution_lease]
    record = state.exports[key]

    with %{epoch: ^epoch, failure: nil, retired?: false} <- record,
         %{source_revision: revision} when is_reference(revision) <- execution,
         true <- Authority.resource_current?(receipt, opts.execution_lease, execution.worker),
         %{kind: :snapshot, actual: nil} <- Resources.receipt(state.resources, receipt),
         :ok <- Deadline.check(execution.deadline) do
      acquire(state, opts, job, receipt, epoch, from)
    else
      _ -> immediate(state, opts, job, receipt, epoch)
    end
  end

  defp acquire(state, opts, job, receipt, epoch, from) do
    key = {opts.scope, opts.generation}
    record = state.exports[key]
    representation = job.representation_id
    owner = record.source_owners[representation]

    cond do
      Map.has_key?(record.helper.manifest.responses, representation) ->
        immediate(state, opts, job, receipt, epoch)

      is_nil(owner) ->
        claim(state, opts, job, receipt, epoch)

      owner.lease === opts.execution_lease ->
        immediate(state, opts, job, receipt, epoch)

      Ring.size(owner.waiters) >= @batch ->
        %{arena: arena} = state.executions[opts.execution_lease]
        reason = {:source, key, representation, owner.lease}
        {:reply, {:error, :source_busy}, CreditLedger.block(state, arena, reason)}

      true ->
        wait(state, opts, job, receipt, epoch, from, owner)
    end
  end

  defp claim(state, opts, job, receipt, epoch) do
    key = {opts.scope, opts.generation}

    case charge(state, opts, key) do
      {:ok, state, record} ->
        owner = %{lease: opts.execution_lease, waiters: Ring.new()}

        record = %{
          record
          | source_owners: Map.put(record.source_owners, job.representation_id, owner)
        }

        state = put(state, key, record)
        state = associate(state, opts.execution_lease, key, job, epoch, :owner)
        immediate(state, opts, job, receipt, epoch)

      refused ->
        refuse(state, opts, key, refused)
    end
  end

  defp wait(state, opts, job, receipt, epoch, from, owner) do
    key = {opts.scope, opts.generation}
    lease = opts.execution_lease

    case charge(state, opts, key) do
      {:ok, state, record} ->
        owner = %{owner | waiters: Ring.put(owner.waiters, lease)}

        record = %{
          record
          | source_owners: Map.put(record.source_owners, job.representation_id, owner),
            source_waiters: Ring.put(record.source_waiters, lease)
        }

        state =
          associate(put(state, key, record), lease, key, job, epoch, {:waiter, from, receipt})

        {:noreply, ResourceManager.blocked(state, elem(from, 0), true)}

      refused ->
        refuse(state, opts, key, refused)
    end
  end

  # A role that other work's credit blocks answers `{:error, :credit_busy}`, and
  # the caller asks again.
  defp refuse(state, opts, _key, {:unfunded, error}),
    do: {:reply, ResourceManager.credit_reply(state, error, opts.execution_lease), state}

  defp refuse(state, _opts, key, error),
    do: {:reply, error, ExportRun.export_limit(state, key, error)}

  defp associate(state, lease, key, job, epoch, role) do
    source = %{
      run: key,
      target: job.id,
      representation: job.representation_id,
      revision: state.executions[lease].source_revision,
      epoch: epoch,
      role: role
    }

    %{
      state
      | executions: Map.update!(state.executions, lease, &Map.put(&1, :export_source, source))
    }
  end

  defp charge(state, opts, key) do
    record = state.exports[key]

    with {:ok, helper} <- Export.charge(record.helper, @metadata),
         {:ok, state} <- ExportRun.grow_owner(state, opts, %{record | helper: helper}),
         do: {:ok, state, state.exports[key]}
  end

  def registered(state, opts, representation) do
    key = {opts.scope, opts.generation}
    record = state.exports[key]

    case record.source_owners[representation] do
      %{lease: lease, waiters: waiters} when lease === opts.execution_lease ->
        ready =
          Enum.reduce(waiters.members, record.source_ready, fn {lease, _}, ready ->
            Ring.put(ready, lease)
          end)

        record = %{
          record
          | source_owners: Map.delete(record.source_owners, representation),
            source_ready: ready
        }

        state = clear(put(state, key, record), lease)
        ExportRun.schedule_sources(state, key)

      _ ->
        state
    end
  end

  def drain(state, key) do
    case state.exports[key] do
      nil ->
        state

      record ->
        state = put(state, key, %{record | source_scheduled?: false})
        state = drain(state, key, @batch)
        state |> ExportRun.schedule_sources(key) |> ExportRun.source_drained(key)
    end
  end

  defp drain(state, _key, 0), do: state

  defp drain(state, key, remaining) do
    case Ring.take(state.exports[key].source_ready) do
      :empty ->
        state

      {:ok, lease, ready} ->
        record = state.exports[key]

        record = %{
          record
          | source_ready: ready,
            source_waiters: Ring.delete(record.source_waiters, lease)
        }

        state = reply(put(state, key, record), lease)
        drain(state, key, remaining - 1)
    end
  end

  defp reply(state, lease) do
    case state.executions[lease] do
      %{export_source: %{role: {:waiter, from, receipt}} = source} = execution ->
        {reply, state} = waiter_reply(state, lease, execution, source, receipt)
        GenServer.reply(from, reply)
        state |> clear(lease) |> ResourceManager.blocked(elem(from, 0), false)

      _ ->
        state
    end
  end

  defp waiter_reply(state, lease, execution, source, receipt) do
    {scope, generation} = source.run
    opts = Map.put(execution.opts, :execution_lease, lease)
    record = state.exports[source.run]

    with %{} <- record,
         true <- record.epoch === source.epoch and not record.retired?,
         true <- execution.source_revision === source.revision,
         true <- Authority.current?(scope, generation, execution.opts.queue, lease),
         true <- Authority.execution_current?(lease, execution.worker),
         :ok <- Deadline.check(execution.deadline),
         %{job: job} <- state.scheduler.frontier.jobs[source.target] do
      ExportRun.target_reply(state, opts, job, receipt, {:source_info, source.epoch})
    else
      {:error, {:deadline, _}} = error -> {error, state}
      _ -> {{:error, :stale}, state}
    end
  end

  def execution_ended(state, lease) do
    case state.executions[lease] do
      %{export_source: source} -> ended(state, lease, source)
      _ -> state
    end
  end

  defp ended(state, lease, %{run: key, role: :owner} = source) do
    state = clear(state, lease)

    case state.exports[key] do
      %{source_owners: owners} ->
        case owners[source.representation] do
          %{lease: ^lease} = owner ->
            owner_ended(state, key, source.representation, owner)

          _ ->
            state
        end

      _ ->
        state
    end
  end

  defp ended(state, lease, %{run: key, representation: representation}) do
    case state.exports[key] do
      nil ->
        clear(state, lease)

      record ->
        owners =
          case record.source_owners[representation] do
            nil ->
              record.source_owners

            owner ->
              Map.put(record.source_owners, representation, %{
                owner
                | waiters: Ring.delete(owner.waiters, lease)
              })
          end

        record = %{
          record
          | source_owners: owners,
            source_waiters: Ring.delete(record.source_waiters, lease),
            source_ready: Ring.delete(record.source_ready, lease)
        }

        clear(put(state, key, record), lease)
    end
  end

  # An owner that ends before it stages fails the export, and its waiters learn
  # of that failure now, not at their call timeout.
  defp owner_ended(state, key, representation, owner) do
    record = state.exports[key]
    waiters = Map.keys(owner.waiters.members)

    record = %{
      record
      | source_owners: Map.delete(record.source_owners, representation),
        source_waiters: Enum.reduce(waiters, record.source_waiters, &Ring.delete(&2, &1))
    }

    state = state |> put(key, record) |> ExportRun.fail(key, :source_staging_failed)
    Enum.reduce(waiters, state, &reply(&2, &1))
  end

  defp clear(state, lease) do
    case state.executions[lease] do
      %{export_source: source} = execution ->
        state = %{
          state
          | executions: Map.put(state.executions, lease, Map.delete(execution, :export_source))
        }

        refund(state, source.run)

      _ ->
        state
    end
  end

  defp refund(state, key) do
    with %{helper: helper} = record <- state.exports[key],
         {:ok, helper} <- Export.charge(helper, -@metadata) do
      put(state, key, %{record | helper: helper})
    else
      _ -> state
    end
  end

  defp immediate(state, opts, job, receipt, epoch) do
    {reply, state} = ExportRun.target_reply(state, opts, job, receipt, {:source_info, epoch})
    {:reply, reply, state}
  end

  defp put(state, key, record), do: ExportRun.put(state, key, record)
end

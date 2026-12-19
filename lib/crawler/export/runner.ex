defmodule Crawler.Export.Runner do
  @moduledoc false
  # Finalizes one closed managed export through its admitted canonical Job.
  #
  # The caller supplies the original normalized options and the Store export
  # closure result. Preparation registers each target's recorded discovery in
  # bounded Store batches; it does not discover new targets or change bindings.
  # Rendering takes the sealed artifacts in batches too. It links copied artifacts
  # to their staged sources and renders rewritten ones, at most the run's
  # `:workers` at once. Store retains publication and readiness authority.

  alias Crawler.Execution
  alias Crawler.Export.Client
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Renders
  alias Crawler.Export.Runtime
  alias Crawler.Store

  def finalize(original_opts, %{epoch: epoch, close_token: close, target_handle: target} = closed)
      when is_map(original_opts) and is_reference(epoch) and is_reference(close) and
             is_reference(target) do
    Execution.run_finalizer(Map.merge(original_opts, closed), fn owned ->
      case Client.context(owned) do
        {:ok, export} ->
          receipt = export.context_receipt

          try do
            consume_context(owned, closed, export, Map.get(original_opts, :workers, 1))
          after
            Store.release_resource(receipt)
          end

        error ->
          error
      end
    end)
  end

  defp consume_context(owned, closed, export, workers) do
    with true <- export.epoch === closed.epoch or {:error, :stale_export},
         true <- export.job.id === closed.target_handle or {:error, :stale_finalizer},
         {:ok, filesystem} <- Client.filesystem(owned, closed.epoch),
         :ok <- prepare_all(owned, closed, nil) do
      runtime = Runtime.new(owned, closed.epoch, export.job, filesystem)
      seal_and_render(owned, closed, runtime, workers)
    end
  end

  defp prepare_all(owned, closed, cursor) do
    case Client.prepare(owned, closed.epoch, closed.close_token, cursor) do
      {:ok, {:more, next}} when is_integer(next) and (is_nil(cursor) or next > cursor) ->
        prepare_all(owned, closed, next)

      {:ok, {:more, _next}} ->
        {:error, :invalid_cursor}

      {:ok, :done} ->
        :ok

      error ->
        error
    end
  end

  defp seal_and_render(owned, closed, runtime, workers) do
    case Client.seal(owned, closed.epoch, closed.close_token) do
      {:ok, %{snapshot: %{id: id, seal_token: seal}} = payload, receipt} ->
        with {:ok, entries} <-
               render(owned, closed, runtime, workers, payload, receipt, Finalizer.entries()),
             do: publish(owned, closed, runtime, id, seal, entries)

      error ->
        error
    end
  end

  # Each batch ends before the next one starts, so the memory of one does not add to
  # that of another. Only its entries in the public manifest stay.
  defp render(owned, closed, runtime, workers, payload, receipt, entries) do
    result =
      try do
        with :ok <- Renders.run(owned, runtime, payload, workers),
             do: add_entries(owned, entries, payload.snapshot)
      after
        Store.release_resource(receipt)
      end

    with {:ok, entries} <- result do
      case next_batch(owned, closed, payload) do
        :done ->
          {:ok, entries}

        {:ok, payload, receipt} ->
          render(owned, closed, runtime, workers, payload, receipt, entries)

        error ->
          error
      end
    end
  end

  defp next_batch(_owned, _closed, %{next: nil}), do: :done

  defp next_batch(owned, closed, %{snapshot: %{seal_token: seal}, next: next}),
    do: Client.sealed(owned, closed.epoch, seal, next)

  # The execution holds the receipt of each batch's entries until it ends.
  defp add_entries(owned, entries, snapshot) do
    with {:ok, bytes} <- Finalizer.entry_bytes(entries, snapshot, owned.max_manifest_bytes),
         {:ok, receipt} <- Store.reserve_resource(owned, :snapshot, bytes) do
      entries = Finalizer.add_entries(entries, snapshot)
      with :ok <- Store.commit_resource(receipt, bytes), do: {:ok, entries}
    end
  end

  defp publish(owned, closed, runtime, id, seal, entries) do
    with {:ok, manifest_operation} <- public_manifest(owned, runtime, id, entries),
         {:ok, prepared} <- Runtime.prepare(runtime) do
      Client.commit(
        owned,
        closed.epoch,
        closed.close_token,
        seal,
        prepared,
        manifest_operation
      )
    end
  end

  defp public_manifest(owned, runtime, id, entries) do
    with {:ok, receipt} <-
           Store.reserve_resource(owned, :snapshot, Finalizer.manifest_bytes(entries)) do
      try do
        credit = %{retained: [], backing: [], overlap: receipt, unavailable: 0}

        with {:ok, funding} <- Store.resource_funding(owned, credit),
             do: Runtime.public_manifest(runtime, id, entries, funding)
      after
        Store.release_resource(receipt)
      end
    end
  end
end

defmodule Crawler.Export.Runner do
  @moduledoc """
  Finalizes one closed managed export through its admitted canonical Job.

  The caller supplies the original normalized options and the Store export closure
  result. Preparation registers each target's recorded discovery in bounded
  Store batches; it does not discover new targets or change bindings. Rendering
  links copied artifacts to their staged sources and renders rewritten ones.
  Store retains publication and readiness authority.
  """

  alias Crawler.Export.Runtime
  alias Crawler.Store
  alias Crawler.Store.Execution

  def finalize(original_opts, %{epoch: epoch, close_token: close, target_handle: target} = closed)
      when is_map(original_opts) and is_reference(epoch) and is_reference(close) and
             is_reference(target) do
    Execution.run_finalizer(Map.merge(original_opts, closed), fn owned ->
      case Store.export_context(owned) do
        {:ok, export} ->
          receipt = export.context_receipt

          try do
            consume_context(owned, closed, export)
          after
            Store.release_resource(receipt)
          end

        error ->
          error
      end
    end)
  end

  defp consume_context(owned, closed, export) do
    with true <- export.epoch === closed.epoch or {:error, :stale_export},
         true <- export.job.id === closed.target_handle or {:error, :stale_finalizer},
         {:ok, filesystem} <- Store.export_filesystem(owned, closed.epoch),
         :ok <- prepare_all(owned, closed, nil) do
      seal_and_render(owned, closed, Runtime.new(owned, closed.epoch, export.job, filesystem))
    end
  end

  defp prepare_all(owned, closed, cursor) do
    case Store.export_prepare(owned, closed.epoch, closed.close_token, cursor) do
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

  defp seal_and_render(owned, closed, runtime) do
    case Store.export_seal(owned, closed.epoch, closed.close_token) do
      {:ok, payload, receipt} ->
        try do
          render_and_commit(owned, closed, runtime, payload)
        after
          Store.release_resource(receipt)
        end

      error ->
        error
    end
  end

  defp render_and_commit(owned, closed, runtime, %{snapshot: snapshot} = payload) do
    with :ok <- render_all(owned, runtime, payload),
         {:ok, manifest_operation} <- public_manifest(owned, runtime, snapshot),
         {:ok, prepared} <- Runtime.prepare(runtime) do
      Store.export_commit(
        owned,
        closed.epoch,
        closed.close_token,
        snapshot.seal_token,
        prepared,
        manifest_operation
      )
    end
  end

  defp render_all(owned, runtime, %{snapshot: snapshot, staged: staged}) do
    Enum.reduce_while(snapshot.artifacts, :ok, fn {target, artifact}, :ok ->
      case render_one(owned, runtime, snapshot, staged, target, artifact) do
        {:ok, _operation} -> {:cont, :ok}
        {:ok, _operation, _stats} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp render_one(owned, runtime, snapshot, staged, target, %{render_mode: :copy} = artifact) do
    with_workspace(owned, staged[artifact.source_handle].bytes, 0, fn funding ->
      Runtime.link(runtime, snapshot, target, staged, {snapshot.seal_token, target}, funding)
    end)
  end

  defp render_one(owned, runtime, snapshot, staged, target, artifact) do
    metadata = staged[artifact.analysis_handle]

    capacity =
      max(metadata.bound_budget.limit - metadata.unavailable, metadata.read_capacity + 1)

    with_workspace(owned, capacity, metadata.unavailable, fn funding ->
      Runtime.render(runtime, snapshot, target, staged, {snapshot.seal_token, target}, funding)
    end)
  end

  defp public_manifest(owned, runtime, snapshot) do
    with {:ok, receipt, capacity} <-
           Store.reserve_resource_up_to(owned, :snapshot, owned.max_manifest_bytes) do
      try do
        credit = %{retained: [], backing: [], overlap: receipt, unavailable: 0}

        with {:ok, funding} <- Store.resource_funding(owned, credit),
             do: Runtime.public_manifest(runtime, snapshot, capacity, funding)
      after
        Store.release_resource(receipt)
      end
    end
  end

  defp with_workspace(owned, bytes, unavailable, callback) do
    with {:ok, receipt} <- Store.reserve_resource(owned, :snapshot, bytes) do
      try do
        credit = %{retained: [], backing: [], overlap: receipt, unavailable: unavailable}
        with {:ok, funding} <- Store.resource_funding(owned, credit), do: callback.(funding)
      after
        Store.release_resource(receipt)
      end
    end
  end
end

defmodule Crawler.Export.Runner do
  @moduledoc """
  Finalizes one closed managed export through its admitted canonical Job.

  The caller supplies the original normalized options and the Store export closure
  result. Preparation registers each target's recorded discovery in bounded
  Store batches; it does not discover new targets or change bindings. Rendering
  links copied artifacts to their staged sources and renders rewritten ones, at
  most the run's `:workers` at once. Store retains publication and readiness
  authority.
  """

  alias Crawler.Execution
  alias Crawler.Export.Client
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
      {:ok, payload, receipt} ->
        try do
          render_and_commit(owned, closed, runtime, payload, workers)
        after
          Store.release_resource(receipt)
        end

      error ->
        error
    end
  end

  defp render_and_commit(owned, closed, runtime, %{snapshot: snapshot} = payload, workers) do
    with :ok <- Renders.run(owned, runtime, payload, workers),
         {:ok, manifest_operation} <- public_manifest(owned, runtime, snapshot),
         {:ok, prepared} <- Runtime.prepare(runtime) do
      Client.commit(
        owned,
        closed.epoch,
        closed.close_token,
        snapshot.seal_token,
        prepared,
        manifest_operation
      )
    end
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
end

defmodule Crawler.Export.Runtime do
  @moduledoc false
  # Funded staging steps inside one existing canonical Job execution.
  #
  # Every write has three steps. `Client.write/6` reserves the Manifest slot and,
  # for an artifact's output, its rendered record. It gives the Store custody of
  # the payload credit before any byte reaches the filesystem. The executor then
  # calls the per-export filesystem directly, bounded by its deadline; the
  # filesystem reports the result to the Store itself before it replies.
  # `Client.written/5` confirms the result. The Store settles the credit on that
  # completion or after verified filesystem shutdown, never on a caller timeout or
  # exit, so no credit is refunded while queued work can run. A write waits for
  # the credit it needs. In the credit mode `:try` it answers `{:unapplied, error}`
  # at once instead, so a caller that holds credit can release some before it
  # sends the write again.
  #
  # Render and preparation require a finalizer Job; the Store proves the current
  # claim, closed admission and sealed immutable snapshot. `render_output/5` makes
  # no Store call, so a render helper can run it under its own hold;
  # `stage_output/6` stages that output from the executor.

  alias Crawler.Deadline
  alias Crawler.Export.Client
  alias Crawler.Export.Filesystem
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Plan
  alias Crawler.Export.StagedIO
  alias Crawler.Job
  alias Crawler.Store
  alias Crawler.Store.Funding

  # Answers to a write that current credit cannot pay. The write is not applied.
  @short [:credit_busy, {:limit, :arena_capacity}, {:limit, :max_retained_bytes}]

  @derive {Inspect, only: []}
  @enforce_keys [:job, :opts, :epoch, :filesystem, :recovery_receipt]
  defstruct @enforce_keys

  def new(opts, epoch, %Job{} = job, %{filesystem: filesystem, receipt: receipt})
      when is_pid(filesystem) and is_map(receipt) do
    %__MODULE__{
      job: job,
      opts: opts,
      epoch: epoch,
      filesystem: filesystem,
      recovery_receipt: receipt
    }
  end

  def stage_source(runtime, path, bytes, source_revision, root_mode, %Funding{} = funding) do
    with {:ok, operation, _plan} <-
           stage_source_plan(runtime, path, bytes, source_revision, root_mode, funding),
         do: {:ok, operation}
  end

  @doc false
  def stage_source_plan(runtime, path, bytes, source_revision, root_mode, %Funding{} = funding) do
    with {:ok, plan} <- StagedIO.plan_source(path, bytes, source_revision, root_mode),
         {:ok, operation} <- write_plan(runtime, plan, bytes, funding),
         do: {:ok, operation, plan}
  end

  @doc "Write one metadata ETF whose plan and bytes `StagedIO.encode/5` produced."
  def stage_metadata(runtime, %Plan{kind: :metadata} = plan, bytes, %Funding{} = funding),
    do: write_plan(runtime, plan, bytes, funding)

  @doc """
  Render one rewritten artifact to its output bytes and archive plan, as
  `{:ok, plan, bytes, stats}`. It makes no Store call, so the holder of
  `funding` may be a render helper of the finalizer. `receipt` is the
  recovery receipt that locates the staged files.
  """
  def render_output(receipt, snapshot, target, staged, %Funding{} = funding) do
    with {:ok, bytes, stats} <- Finalizer.render(snapshot, target, staged, receipt, funding),
         {:ok, plan} <- Finalizer.plan_output(snapshot, target, bytes),
         :ok <- StagedIO.authorized(funding, :binary.referenced_byte_size(bytes)),
         do: {:ok, plan, bytes, stats}
  end

  @doc """
  Stage output from `render_output/5`. `credit` names the workspace that paid
  for the output as its overlap; the executor holds it, and has already
  narrowed it to the output size. `mode` is the credit mode.
  """
  def stage_output(runtime, %Plan{kind: :archive} = plan, bytes, credit, rendered, mode \\ :wait) do
    with :ok <- finalizer(runtime), do: write_credit(runtime, plan, bytes, credit, rendered, mode)
  end

  @doc """
  Stage one copied artifact as a hard link to its staged source. `funding`
  covers the source bytes in case the filesystem must fall back to a copy.
  `mode` is the credit mode.
  """
  def link(runtime, snapshot, target, staged, rendered, %Funding{} = funding, mode \\ :wait) do
    with {:ok, link_spec} <-
           begin_link(runtime, snapshot, target, staged, rendered, funding, mode) do
      runtime.filesystem
      |> Filesystem.link(
        link_spec.operation,
        {:source, link_spec.source_path},
        {:archive, link_spec.archive_path},
        link_spec.bytes,
        timeout(runtime)
      )
      |> finish_link(runtime, link_spec.operation, rendered)
    end
  end

  @doc false
  def begin_link(
        runtime,
        snapshot,
        target,
        staged,
        rendered,
        %Funding{} = funding,
        mode \\ :wait
      ) do
    with :ok <- finalizer(runtime),
         %{source_handle: handle, path: path} <- snapshot.artifacts[target],
         %Plan{kind: :source} = source <- staged[handle],
         :ok <- StagedIO.authorized(funding, source.bytes) do
      plan = %Plan{
        kind: :archive,
        area: :archive,
        path: path,
        bytes: source.bytes,
        digest: source.digest
      }

      operation = make_ref()
      credit = StagedIO.credit_spec(funding)

      with :ok <- custody(runtime, operation, plan, credit, rendered, mode) do
        {:ok,
         %{
           operation: operation,
           source_path: source.path,
           archive_path: path,
           bytes: source.bytes
         }}
      end
    else
      nil -> {:error, :ineligible_target}
      %Plan{} -> {:error, :source_revision_mismatch}
      error -> error
    end
  end

  @doc false
  def finish_link(result, runtime, operation, rendered),
    do: written(result, runtime, operation, rendered)

  @doc "Stage the public manifest of the export `id` from `Finalizer.add_entries/2`."
  def public_manifest(runtime, id, entries, %Funding{} = funding) do
    with :ok <- finalizer(runtime),
         {:ok, plan, bytes} <- Finalizer.public_manifest(id, entries, funding),
         :ok <- narrow(funding, bytes),
         do: write_plan(runtime, plan, bytes, funding)
  end

  @doc "Seal the filesystem within the deadline; the prepared handle belongs to the Store."
  def prepare(runtime) do
    with :ok <- finalizer(runtime) do
      case Filesystem.prepare(runtime.filesystem, timeout(runtime)) do
        {:ok, prepared} = result ->
          if Filesystem.prepared?(prepared), do: result, else: {:error, :invalid_preparation}

        {:error, :timeout} ->
          deadline_error(runtime)

        {:error, _} = error ->
          error
      end
    end
  end

  defp finalizer(%__MODULE__{job: %Job{kind: :finalize}}), do: :ok
  defp finalizer(_runtime), do: {:error, :wrong_job_kind}

  # Custody costs the receipt's committed size, so the Store never doubles a
  # workspace that is larger than its output.
  defp narrow(%Funding{} = funding, bytes) do
    with :ok <- StagedIO.authorized(funding, :binary.referenced_byte_size(bytes)),
         do: Store.commit_resource(funding.overlap, :binary.referenced_byte_size(bytes))
  end

  defp write_plan(runtime, %Plan{} = plan, bytes, funding) do
    with :ok <- StagedIO.authorized(funding, 0),
         do: write_credit(runtime, plan, bytes, StagedIO.credit_spec(funding), nil, :wait)
  end

  defp write_credit(runtime, plan, bytes, credit, rendered, mode) do
    operation = make_ref()

    with :ok <- custody(runtime, operation, plan, credit, rendered, mode) do
      written(stage_bytes(runtime, operation, plan, bytes), runtime, operation, rendered)
    end
  end

  defp stage_bytes(runtime, operation, %Plan{digest: digest} = plan, bytes)
       when is_binary(bytes) and is_binary(digest) and byte_size(digest) == 32 do
    Filesystem.stage_digested(
      runtime.filesystem,
      operation,
      plan.area,
      plan.path,
      bytes,
      digest,
      timeout(runtime)
    )
  end

  defp stage_bytes(runtime, operation, plan, bytes) do
    Filesystem.stage(runtime.filesystem, operation, plan.area, plan.path, bytes, timeout(runtime))
  end

  defp custody(runtime, operation, plan, credit, rendered, :wait),
    do: Client.write(runtime.opts, runtime.epoch, operation, plan, credit, rendered)

  defp custody(runtime, operation, plan, credit, rendered, :try) do
    case Client.try_write(runtime.opts, runtime.epoch, operation, plan, credit, rendered) do
      {:error, reason} = error when reason in @short -> {:unapplied, error}
      reply -> reply
    end
  end

  defp written({:ok, ticket}, runtime, operation, rendered) do
    with :ok <-
           Client.written(runtime.opts, runtime.epoch, operation, ticket, rendered),
         do: {:ok, operation}
  end

  defp written({:error, :timeout}, runtime, _operation, _rendered), do: deadline_error(runtime)
  defp written({:error, _} = error, _runtime, _operation, _rendered), do: error
  defp written(_result, _runtime, _operation, _rendered), do: {:error, :invalid_write_result}

  defp timeout(runtime), do: Deadline.remaining(runtime.opts.crawler_deadline)

  defp deadline_error(runtime), do: {:error, {:deadline, runtime.opts.crawler_deadline.kind}}
end

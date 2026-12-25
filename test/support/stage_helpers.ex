defmodule Crawler.StageHelpers do
  @moduledoc false

  alias Crawler.Deadline
  alias Crawler.Export.Client
  alias Crawler.Export.Filesystem
  alias Crawler.Export.Manifest
  alias Crawler.Export.Plan
  alias Crawler.Export.Runtime
  alias Crawler.Export.Stage
  alias Crawler.Export.StagedIO
  alias Crawler.Store

  @doc "Stages the source of a page in a fresh export context."
  def source(runtime, prepared, credit, assignment) do
    with_context(runtime.opts, fn export ->
      with {:ok, _source_info} <-
             Stage.source_with_context(runtime, export, prepared, credit, assignment),
           do: :ok
    end)
  end

  @doc "Stages a page in a fresh export context, from its registered source."
  def stage(runtime, prepared, credit, assignment, bindings) do
    with_context(runtime.opts, fn export ->
      with {:ok, info, receipt} <- Client.source_info(runtime.opts, export.epoch) do
        try do
          Stage.stage_with_context(runtime, export, prepared, credit, assignment, bindings, info)
        after
          Store.release_resource(receipt)
        end
      end
    end)
  end

  def stage_source(runtime, path, bytes, source_revision, root_mode, funding) do
    with {:ok, operation, _plan} <-
           Runtime.stage_source_plan(runtime, path, bytes, source_revision, root_mode, funding),
         do: {:ok, operation}
  end

  @doc "Takes the steps of a copy link in one process."
  def link(runtime, snapshot, target, staged, rendered, funding) do
    with {:ok, link} <-
           Runtime.begin_link(runtime, snapshot, target, staged, rendered, funding, :wait) do
      runtime.filesystem
      |> Filesystem.link(
        link.operation,
        {:source, link.source_path},
        {:archive, link.archive_path},
        link.bytes,
        Deadline.remaining(runtime.opts.crawler_deadline)
      )
      |> Runtime.finish_link(runtime, link.operation, rendered)
    end
  end

  @doc "Plans the metadata of an analysis with the digest of its own edges."
  def plan_metadata(path, source, analysis, original, bound, css_revision, lineage) do
    {:ok, edges} = Manifest.edges(bound.occurrences, analysis.revision)

    StagedIO.plan_metadata(
      path,
      source,
      analysis,
      original,
      bound,
      css_revision,
      lineage,
      Plan.edge_digest(edges)
    )
  end

  @doc "The artifacts of a snapshot, in the order of their paths."
  def artifacts(snapshot),
    do: snapshot |> Manifest.unsorted_artifacts() |> Enum.sort_by(fn {_, item} -> item.path end)

  def with_context(opts, consume) do
    with {:ok, export} <- Client.context(opts) do
      try do
        consume.(export)
      after
        Store.release_resource(export.context_receipt)
      end
    end
  end
end

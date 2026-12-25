defmodule Crawler.ManifestHelpers do
  @moduledoc false

  alias Crawler.Export.Manifest

  def put_edges(state, source, occurrences) do
    revision = state.interpretations[source].analysis_revision

    with {:ok, edges} <- Manifest.edges(occurrences, revision),
         do: Manifest.put_edges(state, source, edges)
  end

  @doc "The snapshot of every artifact, with the sealed manifest."
  def seal(state, epoch, token) do
    with {:ok, sealed} <- Manifest.seal(state, epoch, token) do
      targets = for {target, %{outcome: :succeeded}} <- sealed.targets, do: target
      {:ok, Manifest.snapshot(sealed, targets), sealed}
    end
  end
end

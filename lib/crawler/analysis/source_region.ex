defmodule Crawler.Analysis.SourceRegion do
  @moduledoc false

  alias Crawler.Analysis.Budget

  @enforce_keys [:id, :kind, :source]
  defstruct [:id, :kind, :source, :parent, :span, :mapping, :facts, children: [], metadata: %{}]

  # A part of a mapping with its spans, its cell, and its place in an index.
  @segment_words 16

  @doc """
  The parts of the decoded source with their places in the parent, in order. The
  mapping of an attribute follows from the segments that its tag keeps.
  """
  def mapping(%__MODULE__{mapping: :attribute, span: {start, length}} = region) do
    for {at, len, source_at, source_len} <-
          region.metadata.attribute.segments || [{0, length, 0, length}] do
      %{decoded_span: {at, len}, span: {start + source_at, source_len}, kind: :attribute}
    end
  end

  def mapping(%__MODULE__{mapping: mapping}) when is_list(mapping), do: mapping

  @doc "Budget bytes for the parts and an index of them."
  def mapping_bytes(%__MODULE__{mapping: :attribute} = region),
    do: Budget.heap(@segment_words, length(region.metadata.attribute.segments || [nil]))

  def mapping_bytes(%__MODULE__{mapping: mapping}), do: Budget.heap(3, length(mapping))

  @doc "Whether the source is the decoded value of an attribute."
  def attribute?(%__MODULE__{mapping: mapping, metadata: metadata}),
    do: (mapping == :attribute or is_list(mapping)) and metadata[:attribute] != nil
end

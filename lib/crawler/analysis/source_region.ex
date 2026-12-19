defmodule Crawler.Analysis.SourceRegion do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Core
  alias Crawler.HTMLSpans.Tags

  @enforce_keys [:id, :kind, :source]
  defstruct [:id, :kind, :source, :parent, :span, :mapping, :facts, children: [], metadata: %{}]

  # A part of a mapping with its spans, its cell, and its place in an index.
  @segment_words 16

  @doc "The tags of a document, in order."
  def tags(%__MODULE__{facts: %{tags: %Tags{} = tags}, source: source}),
    do: Tags.stream(tags, source)

  def tags(%__MODULE__{facts: %{tags: tags}}), do: tags

  @doc "The tags of a document with this name, which is `base` or `meta`."
  def tags(%__MODULE__{facts: %{tags: %Tags{} = tags}, source: source}, name),
    do: Tags.named(tags, source, name)

  def tags(%__MODULE__{facts: %{tags: tags}}, name), do: Stream.filter(tags, &(&1.name == name))

  @doc "The most that the policy of one tag of a document can take."
  def policy_scratch(%__MODULE__{facts: %{tags: %Tags{policy: bytes}}}), do: bytes

  def policy_scratch(%__MODULE__{facts: %{tags: tags}}),
    do: Enum.reduce(tags, 0, &max(Core.policy_scratch(&1), &2))

  @doc "The most that the reading of one tag of a document can take."
  def read_scratch(%__MODULE__{facts: %{tags: %Tags{read: bytes}}}), do: bytes
  def read_scratch(%__MODULE__{}), do: 0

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

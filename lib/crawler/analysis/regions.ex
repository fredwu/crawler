defmodule Crawler.Analysis.Regions do
  @moduledoc false

  # The regions of an analysis. A plain attribute of a page has no region of its
  # own: `places` has the number of the region with the document, the tag, and the
  # attribute that it is built from, and the size of its source.

  alias Crawler.Analysis.SourceRegion
  alias Crawler.HTMLRefresh
  alias Crawler.HTMLSpans
  alias Crawler.HTMLSpans.Tags
  alias Crawler.Parser.Srcset

  @record 20

  @doc "The bytes that a place takes while the places grow, and at their end."
  def place_bytes, do: 3 * @record

  def put_place(places, id, parent, tag, attribute, size),
    do: <<places::binary, id::32, parent::32, tag::32, attribute::32, size::32>>

  @doc "The region, or nil. To build one reads its tag and all facts of its attribute."
  def fetch(%{regions: regions} = analysis, id) do
    with nil <- regions[id],
         {parent, tag, attribute} <- place(analysis, id) do
      document = regions[parent]
      build(document, id, Tags.at(document.facts.tags, document.source, tag), attribute)
    end
  end

  @doc "The size of the source of a region, or nil. No tag is read."
  def size(%{regions: regions} = analysis, id) do
    case regions[id] do
      nil -> with {_parent, _tag, _attribute, size} <- record(analysis, id), do: size
      region -> byte_size(region.source)
    end
  end

  @doc "The document, the tag, and the attribute of a region that is built, or nil."
  def place(analysis, id) do
    with {parent, tag, attribute, _size} <- record(analysis, id), do: {parent, tag, attribute}
  end

  defp record(%{places: places}, id) when is_integer(id) and id >= 0 do
    at = first(places, id)

    case places do
      <<_::binary-size(at * @record), ^id::32, parent::32, tag::32, attribute::32, size::32,
        _::binary>> ->
        {parent, tag, attribute, size}

      _other ->
        nil
    end
  end

  defp record(_analysis, _id), do: nil

  # The number of the first place that is not before `id`.
  defp first(places, id), do: first(places, id, 0, div(byte_size(places), @record))

  defp first(_places, _id, low, high) when low >= high, do: low

  defp first(places, id, low, high) do
    middle = div(low + high, 2)
    <<_::binary-size(middle * @record), found::32, _::binary>> = places

    if found < id, do: first(places, id, middle + 1, high), else: first(places, id, low, middle)
  end

  @doc "The most that the reading of one tag in each nested document can take."
  def read_scratch(analysis, documents) do
    reads = Enum.map(documents, &SourceRegion.read_scratch/1)
    min(Enum.sum(reads), (analysis.limits.max_depth + 1) * Enum.max(reads, fn -> 0 end))
  end

  defp build(document, id, tag, number) do
    attribute = tag |> HTMLSpans.active_attributes(:html) |> Enum.at(number)

    %SourceRegion{
      id: id,
      source: attribute.decoded,
      kind: :attribute,
      parent: document.id,
      span: attribute.value_span,
      mapping: :attribute,
      metadata: %{tag: tag, name: attribute.name, attribute: attribute},
      facts: facts(attribute.name, attribute.decoded)
    }
  end

  defp facts(name, source) when name in ["srcset", "imagesrcset"] do
    {:ok, spans, _budget} =
      Srcset.spans_result(source, Crawler.Analysis.Budget.unlimited())

    spans
  end

  defp facts("content", source) do
    case HTMLRefresh.target(source) do
      nil -> []
      %{url: url, span: {at, size}} -> [{at, size, url}]
    end
  end

  defp facts(_name, _source), do: :value

  @doc "The parent of a region, and its kind."
  def owner(analysis, id) do
    case analysis.regions[id] do
      nil -> with {parent, _tag, _attribute} <- place(analysis, id), do: {parent, :attribute}
      region -> {region.parent, region.kind}
    end
  end

  @doc """
  Reduces the open tags of a document outside templates, with the regions of each.
  Both are in source order. `fun` returns `{:cont, acc}` or `{:halt, acc}`.
  """
  def walk(analysis, %SourceRegion{facts: %{tags: %Tags{} = tags}} = document, acc, fun) do
    places = document_places(analysis, document)
    children = Enum.map(document.children, &analysis.regions[&1])

    tags
    |> Tags.stream(document.source)
    |> Enum.reduce_while({acc, places, children, -length(tags.headers)}, fn
      tag, {acc, places, children, number} ->
        {built, places} = take_places(places, document, tag, number, [])
        {own, children} = take_children(children, tag.span, [])
        {step, acc} = fun.(tag, merge(built, own), acc)
        {step, {acc, places, children, number + 1}}
    end)
    |> elem(0)
  end

  def walk(analysis, %SourceRegion{facts: %{tags: tags}} = document, acc, fun) do
    children = Enum.map(document.children, &analysis.regions[&1])

    tags
    |> Enum.reduce_while({acc, children}, fn
      %{closing?: true}, state ->
        {:cont, state}

      %{in_template?: true}, state ->
        {:cont, state}

      tag, {acc, children} ->
        {own, children} = take_children(children, tag.span, [])
        {step, acc} = fun.(tag, own, acc)
        {step, {acc, children}}
    end)
    |> elem(0)
  end

  # A document and what is in it have numbers that follow each other, up to `last`.
  defp document_places(%{places: places}, %{id: id, facts: %{tags: %Tags{last: last}}}) do
    from = first(places, id)
    binary_part(places, from * @record, (first(places, last + 1) - from) * @record)
  end

  # The places of the documents in this one are between its own.
  defp take_places(
         <<id::32, parent::32, tag::32, attribute::32, _size::32, rest::binary>> = places,
         %{id: parent} = document,
         found,
         number,
         taken
       ) do
    if tag == number do
      taken = [build(document, id, found, attribute) | taken]
      take_places(rest, document, found, number, taken)
    else
      {Enum.reverse(taken), places}
    end
  end

  defp take_places(<<_place::binary-size(@record), rest::binary>>, document, tag, number, taken),
    do: take_places(rest, document, tag, number, taken)

  defp take_places(<<>>, _document, _tag, _number, taken), do: {Enum.reverse(taken), <<>>}

  defp take_children([%{metadata: %{tag: %{span: span}}} = child | rest], span, taken),
    do: take_children(rest, span, [child | taken])

  defp take_children(children, _span, taken), do: {Enum.reverse(taken), children}

  defp merge(built, []), do: built
  defp merge([], own), do: own
  defp merge(built, own), do: Enum.sort_by(built ++ own, & &1.id)

  @doc "The children of a document that have a region, with their number among all children."
  def numbered_children(analysis, %SourceRegion{} = document) do
    places =
      case document.facts do
        %{tags: %Tags{}} -> document_places(analysis, document)
        _facts -> <<>>
      end

    numbered(document.children, places, document.id, 0, [])
  end

  defp numbered([], _places, _parent, _number, found), do: Enum.reverse(found)

  defp numbered([child | _rest] = children, places, parent, number, found) do
    case places do
      <<id::32, ^parent::32, _::96, rest::binary>> when id < child ->
        numbered(children, rest, parent, number + 1, found)

      <<id::32, _other::32, _::96, rest::binary>> when id < child ->
        numbered(children, rest, parent, number, found)

      _places ->
        numbered(tl(children), places, parent, number + 1, [{child, number} | found])
    end
  end
end

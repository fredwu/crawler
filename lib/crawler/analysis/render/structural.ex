defmodule Crawler.Analysis.Render.Structural do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Regions
  alias Crawler.Analysis.Render.Edits
  alias Crawler.Analysis.SourceRegion
  alias Crawler.HTMLSpans
  alias Crawler.MediaType
  alias Crawler.Parser.SourceMap
  alias Crawler.URL

  @max_cached_base_tags 1

  def structural_edits(occurrences, state) do
    with {:ok, attrs, base_cache, cache_hold, budget} <-
           collect_base_cache(state.analysis.regions, state.budget) do
      case run_structural_edits(occurrences, attrs, base_cache, cache_hold, %{
             state
             | budget: budget
           }) do
        {:error, {:limit, :analysis_bytes}} when cache_hold > 0 ->
          run_structural_edits(occurrences, attrs, %{}, 0, state)

        result ->
          result
      end
    end
  end

  defp run_structural_edits(occurrences, attrs, base_cache, cache_hold, state) do
    entries =
      Enum.reduce(
        occurrences,
        attrs + length(occurrences),
        &(length(List.wrap(&1.integrity)) + &2)
      )

    hold = Budget.cost(:edit, entries) * 3

    with {:ok, budget} <- Budget.reserve(state.budget, hold),
         {:ok, state} <-
           structural_edits_reserved(occurrences, base_cache, %{state | budget: budget}),
         {:ok, budget} <- Budget.release(state.budget, hold + cache_hold),
         do: {:ok, %{state | budget: budget}}
  end

  defp collect_base_cache(regions, budget) do
    Enum.reduce_while(regions, {:ok, 0, %{}, 0, budget}, fn
      {id, %{kind: :html} = region}, {:ok, count, cache, held, budget} ->
        case cache_html_base_tags(region, budget) do
          {:ok, added, :stream, region_held, budget} ->
            {:cont, {:ok, count + added, cache, held + region_held, budget}}

          {:ok, added, entry, region_held, budget} ->
            next = {:ok, count + added, Map.put(cache, id, entry), held + region_held, budget}
            {:cont, next}

          error ->
            {:halt, error}
        end

      {_id, %{kind: :xml} = region}, {:ok, count, cache, held, budget} ->
        added = Enum.reduce(SourceRegion.tags(region), 0, &(base_attributes(&1) + &2))
        {:cont, {:ok, count + added, cache, held, budget}}

      _region, acc ->
        {:cont, acc}
    end)
  end

  defp cache_html_base_tags(region, budget) do
    entry_cost = Budget.cost(:map_entry)
    tag_cost = SourceRegion.read_scratch(region)

    case Budget.reserve(budget, entry_cost) do
      {:ok, budget} ->
        region
        |> SourceRegion.tags("base")
        |> Enum.reduce_while(
          {:ok, 0, 0, [], entry_cost, budget},
          &accumulate_base_tag(&1, &2, tag_cost)
        )
        |> finish_html_base_cache(entry_cost)

      {:error, {:limit, :analysis_bytes}} ->
        added = Enum.reduce(SourceRegion.tags(region, "base"), 0, &(base_attributes(&1) + &2))
        {:ok, added, :stream, 0, budget}

      error ->
        error
    end
  end

  defp accumulate_base_tag(tag, {:ok, attrs, count, kept, held, budget}, tag_cost)
       when is_list(kept) and count < @max_cached_base_tags do
    case Budget.reserve(budget, tag_cost) do
      {:ok, budget} ->
        next =
          {:ok, attrs + base_attributes(tag), count + 1, [tag | kept], held + tag_cost, budget}

        {:cont, next}

      {:error, {:limit, :analysis_bytes}} ->
        release_base_cache(tag, attrs, count, held, budget, tag_cost)

      error ->
        {:halt, error}
    end
  end

  defp accumulate_base_tag(tag, {:ok, attrs, count, kept, held, budget}, tag_cost)
       when is_list(kept) do
    release_base_cache(tag, attrs, count, held, budget, tag_cost)
  end

  defp accumulate_base_tag(tag, {:ok, attrs, count, nil, held, budget}, _tag_cost) do
    {:cont, {:ok, attrs + base_attributes(tag), count + 1, nil, held, budget}}
  end

  defp release_base_cache(tag, attrs, count, held, budget, tag_cost) do
    release = count * tag_cost

    case Budget.release(budget, release) do
      {:ok, budget} ->
        {:cont, {:ok, attrs + base_attributes(tag), count + 1, nil, held - release, budget}}

      error ->
        {:halt, error}
    end
  end

  defp finish_html_base_cache({:ok, attrs, _count, kept, held, budget}, _entry_cost)
       when is_list(kept) do
    {:ok, attrs, {:cached, Enum.reverse(kept)}, held, budget}
  end

  defp finish_html_base_cache({:ok, attrs, _count, nil, held, budget}, entry_cost) do
    with {:ok, budget} <- Budget.release(budget, entry_cost) do
      {:ok, attrs, :stream, held - entry_cost, budget}
    end
  end

  defp finish_html_base_cache(error, _entry_cost), do: error

  defp cached_base_tags(region, base_cache) do
    case Map.get(base_cache, region.id) do
      {:cached, tags} -> tags
      _other -> base_tags(region)
    end
  end

  defp structural_edits_reserved(_occurrences, base_cache, state) do
    integrity =
      for raw <- Enum.reverse(state.local_integrity),
          entry <- List.wrap(raw),
          do: entry

    xhtml? = MediaType.xhtml?(state.analysis.source_options[:content_type])

    with {:ok, state} <-
           Edits.add_all(
             Enum.map(Enum.uniq(integrity), fn {region, span} -> {region, {span, ""}} end),
             state
           ),
         {:ok, ownership, graph, state} <- document_graph(state),
         {:ok, documents, state} <-
           selected_documents(ownership, graph, xhtml?, base_cache, state),
         {:ok, dependencies, state} <- affected_documents(graph, documents, base_cache, state),
         {:ok, owners, affected, state} <- selected_source_roots(state),
         {:ok, state} <-
           preserve_kept_destinations(ownership, dependencies, affected, state),
         {:ok, state} <- Edits.add_all(Enum.uniq(owners), state) do
      bases = neutralized_base_edits(state.analysis.regions, documents, base_cache, xhtml?)
      Edits.add_all(bases, state)
    end
  end

  defp neutralized_base_edits(regions, documents, base_cache, xhtml?) do
    regions
    |> Map.values()
    |> Enum.flat_map(&region_base_edits(&1, documents, base_cache, xhtml?))
  end

  defp region_base_edits(region, documents, base_cache, xhtml?) do
    if Map.get(documents, region.id, false) do
      for tag <- cached_base_tags(region, base_cache),
          not tag.closing?,
          not tag.in_template?,
          attr <- tag.attributes,
          neutralized_base?(region, tag, attr, xhtml?),
          do: {region.id, {attr.span, ""}}
    else
      []
    end
  end

  defp document_graph(state) do
    with {:ok, ownership, graph, state} <-
           document_graph(state.analysis.root, nil, %{}, [], state),
         {:ok, budget} <- Budget.charge(state.budget, Budget.cost(:list_cell, length(graph))) do
      {:ok, ownership, Enum.reverse(graph), %{state | budget: budget}}
    end
  end

  defp document_graph(id, parent, ownership, graph, state) do
    region = state.analysis.regions[id]
    document? = region.kind in [:html, :xml]

    bytes =
      Budget.cost(:map_entry) +
        if(document?, do: Budget.cost(:context) + Budget.cost(:list_cell), else: 0)

    with {:ok, budget} <- Budget.charge(state.budget, bytes) do
      graph = if document?, do: [{id, parent} | graph], else: graph
      owner = if document?, do: id, else: parent
      ownership = Map.put(ownership, id, owner)
      reduce_graph_children(region.children, owner, ownership, graph, %{state | budget: budget})
    end
  end

  defp reduce_graph_children(children, owner, ownership, graph, state) do
    Enum.reduce_while(
      children,
      {:ok, ownership, graph, state},
      fn child, {:ok, ownership, graph, state} ->
        case document_graph(child, owner, ownership, graph, state) do
          {:ok, ownership, graph, state} -> {:cont, {:ok, ownership, graph, state}}
          error -> {:halt, error}
        end
      end
    )
  end

  # A region that is built belongs to the document that it is a part of.
  defp document_owner(id, ownership, state) do
    case ownership do
      %{^id => owner} -> owner
      _regions -> state.analysis |> Regions.place(id) |> elem(0)
    end
  end

  defp selected_documents(ownership, graph, xhtml?, base_cache, state) do
    if Map.get(state.options, :neutralize_base, true) do
      with {:ok, local, changed, state} <- selected_document_ids(ownership, state),
           {:ok, local, state} <- local_document_ancestors(graph, local, state) do
        select_document_bases(graph, local, changed, xhtml?, base_cache, state)
      end
    else
      {:ok, %{}, state}
    end
  end

  defp select_document_bases(graph, local, changed, xhtml?, base_cache, state) do
    Enum.reduce_while(graph, {:ok, %{}, state}, fn {id, _parent}, {:ok, documents, state} ->
      select_document_base(id, local, changed, xhtml?, base_cache, documents, state)
    end)
  end

  defp select_document_base(id, local, changed, xhtml?, base_cache, documents, state) do
    if MapSet.member?(local, id) or MapSet.member?(changed, id) do
      case Budget.charge(state.budget, Budget.cost(:map_entry)) do
        {:ok, budget} ->
          base? = document_base?(state.analysis.regions[id], base_cache, xhtml?)
          {:cont, {:ok, Map.put(documents, id, base?), %{state | budget: budget}}}

        error ->
          {:halt, error}
      end
    else
      {:cont, {:ok, documents, state}}
    end
  end

  defp selected_document_ids(ownership, state) do
    with {:ok, local, state} <- region_document_ids(state.local_regions, ownership, state),
         {:ok, changed, state} <- region_document_ids(state.changed_regions, ownership, state),
         do: {:ok, local, changed, state}
  end

  defp region_document_ids(regions, ownership, state) do
    Enum.reduce_while(regions, {:ok, MapSet.new(), state}, fn region_id, {:ok, set, state} ->
      id = document_owner(region_id, ownership, state)

      case document_member(set, id, true, state) do
        {:ok, set, state} -> {:cont, {:ok, set, state}}
        error -> {:halt, error}
      end
    end)
  end

  defp document_member(set, id, selected?, state) do
    if selected? and id != nil and not MapSet.member?(set, id) do
      with {:ok, budget} <- Budget.charge(state.budget, Budget.cost(:map_entry)),
           do: {:ok, MapSet.put(set, id), %{state | budget: budget}}
    else
      {:ok, set, state}
    end
  end

  defp local_document_ancestors(graph, local, state) do
    with {:ok, budget} <- Budget.charge(state.budget, Budget.cost(:list_cell, length(graph))) do
      graph
      |> Enum.reverse()
      |> Enum.reduce_while(
        {:ok, local, %{state | budget: budget}},
        fn {id, parent}, {:ok, local, state} ->
          case document_member(local, parent, MapSet.member?(local, id), state) do
            {:ok, local, state} -> {:cont, {:ok, local, state}}
            error -> {:halt, error}
          end
        end
      )
    end
  end

  defp affected_documents(graph, documents, base_cache, state) do
    Enum.reduce_while(graph, {:ok, %{}, state}, fn {id, parent}, {:ok, affected, state} ->
      with {:ok, budget} <- Budget.charge(state.budget, Budget.cost(:map_entry)),
           {:ok, affected?, budget} <-
             document_dependency(
               id,
               parent,
               documents,
               affected,
               base_cache,
               %{state | budget: budget}
             ) do
        {:cont, {:ok, Map.put(affected, id, affected?), %{state | budget: budget}}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp document_dependency(id, parent, documents, affected, base_cache, state) do
    cond do
      Map.get(documents, id, false) -> {:ok, true, state.budget}
      not Map.get(affected, parent, false) -> {:ok, false, state.budget}
      Map.has_key?(documents, id) -> {:ok, true, state.budget}
      true -> inherited_document(state.analysis.regions[id], base_cache, state.budget)
    end
  end

  defp inherited_document(region, base_cache, budget) do
    attribute =
      region
      |> cached_base_tags(base_cache)
      |> Enum.find_value(&active_html_base_attribute(&1, region.kind))

    case independent_base(attribute, budget) do
      {:ok, independent?, latest} ->
        with {:ok, latest} <- Budget.refund(latest, latest.retained - budget.retained),
             do: {:ok, not independent?, latest}

      error ->
        error
    end
  end

  defp active_html_base_attribute(tag, kind) do
    if tag.name == "base" and not tag.closing? and not tag.in_template?,
      do: Enum.find(tag.attributes, &html_base_attribute?(tag, &1, kind))
  end

  defp independent_base(nil, budget), do: {:ok, false, budget}

  defp independent_base(attribute, budget) do
    case URL.resolve_result(attribute.decoded, nil, budget) do
      {:ok, _url, budget} -> {:ok, true, budget}
      {:skip, budget} -> {:ok, false, budget}
      error -> error
    end
  end

  defp document_base?(region, base_cache, xhtml?) do
    Enum.any?(cached_base_tags(region, base_cache), fn tag ->
      not tag.closing? and not tag.in_template? and
        Enum.any?(tag.attributes, &neutralized_base?(region, tag, &1, xhtml?))
    end)
  end

  defp preserve_kept_destinations(_ownership, _documents, _affected, %{kept: []} = state),
    do: {:ok, state}

  defp preserve_kept_destinations(ownership, documents, affected, state) do
    state.kept
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, state}, fn occurrence, {:ok, state} ->
      document = document_owner(occurrence.region, ownership, state)

      affected? =
        Map.get(documents, document, false) or
          MapSet.member?(affected, {occurrence.region, occurrence.span})

      if affected?,
        do: preserve_destination(occurrence, state),
        else: {:cont, {:ok, state}}
    end)
  end

  defp preserve_destination(occurrence, state) do
    case Edits.resolved_target(occurrence, occurrence.url, false, state) do
      {:ok, state} -> {:cont, {:ok, state}}
      error -> {:halt, error}
    end
  end

  defp selected_source_roots(%{source_map_locals: []} = state),
    do: {:ok, [], MapSet.new(), state}

  defp selected_source_roots(state) do
    state.source_map_locals
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce_while({:ok, [], MapSet.new(), state}, &region_source_roots/2)
  end

  defp region_source_roots({id, spans}, {:ok, owners, affected, state}) do
    case local_source_spans(spans, state) do
      {:ok, locals, state} ->
        resolve_region_roots(id, locals, owners, affected, state)

      error ->
        {:halt, error}
    end
  end

  defp resolve_region_roots(id, locals, owners, affected, state) do
    if MapSet.size(locals) > 0 do
      with {:ok, candidates, budget} <-
             SourceMap.root_owners_result(state.analysis.regions[id].facts, state.budget),
           {:ok, owners, affected, state} <-
             select_root_owners(candidates, id, locals, owners, affected, %{
               state
               | budget: budget
             }) do
        {:cont, {:ok, owners, affected, state}}
      else
        error -> {:halt, error}
      end
    else
      {:cont, {:ok, owners, affected, state}}
    end
  end

  defp local_source_spans(spans, state) do
    Enum.reduce_while(spans, {:ok, MapSet.new(), state}, fn span, {:ok, set, state} ->
      case Budget.charge(state.budget, Budget.cost(:map_entry)) do
        {:ok, budget} ->
          {:cont, {:ok, MapSet.put(set, span), %{state | budget: budget}}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp select_root_owners(candidates, id, locals, owners, affected, state) do
    Enum.reduce_while(candidates, {:ok, owners, affected, state}, fn {span, parents, sources},
                                                                     {:ok, owners, affected,
                                                                      state} ->
      if Enum.any?(sources, &local_source?(&1, locals)) do
        selected_root_owner(span, parents, sources, id, owners, affected, state)
      else
        {:cont, {:ok, owners, affected, state}}
      end
    end)
  end

  defp selected_root_owner(span, parents, sources, id, owners, affected, state) do
    count = length(parents) + if(span, do: 1, else: 0)
    bytes = count * (Budget.cost(:context) + Budget.cost(:list_cell))

    with {:ok, budget} <- Budget.charge(state.budget, bytes),
         {:ok, affected, state} <-
           affected_sources(sources, id, affected, %{state | budget: budget}) do
      owners = if span, do: [{id, {span, ~s("")}} | owners], else: owners

      owners =
        Enum.reduce(parents, owners, fn parent, acc -> [{id, {parent, ~s("")}} | acc] end)

      {:cont, {:ok, owners, affected, state}}
    else
      error -> {:halt, error}
    end
  end

  defp local_source?({:str, _value, at, len}, locals), do: MapSet.member?(locals, {at, len})
  defp local_source?(_value, _locals), do: false

  defp affected_sources(sources, id, affected, state) do
    Enum.reduce_while(sources, {:ok, affected, state}, fn
      {:str, _value, at, len}, {:ok, affected, state} ->
        case Budget.charge(state.budget, Budget.cost(:map_entry)) do
          {:ok, budget} ->
            {:cont, {:ok, MapSet.put(affected, {id, {at, len}}), %{state | budget: budget}}}

          error ->
            {:halt, error}
        end

      _source, result ->
        {:cont, result}
    end)
  end

  defp neutralized_base?(%{kind: :html}, tag, attr, _xhtml?),
    do: html_base_attribute?(tag, attr, :html)

  defp neutralized_base?(%{kind: :xml}, tag, attr, xhtml?),
    do:
      (attr.namespace_uri == "http://www.w3.org/XML/1998/namespace" and attr.name == "base") or
        (xhtml? and html_base_attribute?(tag, attr, :xml))

  defp base_attributes(%{name: "base", attributes: attributes}), do: length(attributes)
  defp base_attributes(tag), do: Enum.count(tag.attributes, &(&1.name == "base"))

  # Each element of XML can have a base.
  defp base_tags(%{kind: :html} = region), do: SourceRegion.tags(region, "base")
  defp base_tags(region), do: SourceRegion.tags(region)

  defp html_base_attribute?(tag, attr, kind),
    do:
      tag.name == "base" and tag.namespace == :html and not tag.in_shadow_root? and
        HTMLSpans.active_attribute_name(attr, kind) == "href"
end

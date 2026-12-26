defmodule Crawler.Analysis.Lexical do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Core
  alias Crawler.Analysis.DocumentHeaders
  alias Crawler.Analysis.Limits
  alias Crawler.Analysis.Regions
  alias Crawler.Analysis.SourceRegion
  alias Crawler.HTMLReferences
  alias Crawler.HTMLRefresh
  alias Crawler.HTMLSpans
  alias Crawler.HTMLSpans.Tags
  alias Crawler.ImportMap.JSON
  alias Crawler.MediaType
  alias Crawler.Parser.CssParser
  alias Crawler.Parser.JsParser
  alias Crawler.Parser.SourceMap
  alias Crawler.Parser.SpeculationRules
  alias Crawler.Parser.Srcset
  alias Crawler.Sitemap.Document
  alias Crawler.XMLSpans

  # A region with its metadata, its spans, its place in the map of the regions, and
  # its cell in the children of its parent.
  @region_words 26
  # The tags of a page, with the handle of their index.
  @tags_words 16
  # The decoded URL of a fact, its span, and its cell.
  @fact_words 12

  # `page?` tells that the source is a page of a crawl. Only such a source can be a
  # sitemap or a feed, which need not be well formed.
  def run(source, opts, limits, budget, page?) do
    state = %{
      regions: %{},
      places: <<>>,
      read: 0,
      next: 0,
      bytes: 0,
      scans: %{},
      limits: limits,
      opts: opts,
      page?: page?,
      budget: budget
    }

    with {:ok, budget} <- metadata_budget(opts, limits, state.budget),
         {:ok, budget} <- Budget.begin_work(budget, 0),
         {:ok, root, state} <-
           region(source, kind(opts), nil, nil, nil, %{}, 0, %{state | budget: budget}) do
      stats = %{scans: state.scans, regions: state.next, bytes: state.bytes}
      {:ok, root, state.regions, :binary.copy(state.places), stats, state.budget}
    else
      {:error, reason, _budget} -> {:error, reason}
      error -> error
    end
  end

  defp metadata_budget(opts, limits, budget) do
    headers = opts[:headers] || []

    bytes =
      Enum.reduce(headers, 0, fn
        {name, value}, acc when is_binary(value) ->
          acc + byte_size(value) + if(is_binary(name), do: byte_size(name), else: 0)

        _header, acc ->
          acc
      end)

    with :ok <- Limits.check(length(headers), limits.max_facts, :headers),
         :ok <- Limits.check(bytes, limits.max_total_bytes, :header_bytes),
         do: Core.adopt(budget, headers)
  end

  def kind(opts) do
    cond do
      opts[:fetch_kind] in [:manifest, :speculation_rules, :source_map] ->
        :json

      MediaType.css?(opts[:content_type]) ->
        :css

      MediaType.javascript?(opts[:content_type]) ->
        {:javascript, opts[:javascript_goal] || :module}

      true ->
        MediaType.document_mode(opts[:content_type]) || :html
    end
  end

  defp region(source, :html, parent, span, mapping, metadata, depth, state) do
    with :ok <- Limits.check(byte_size(source), state.limits.max_bytes, :source_bytes),
         {:ok, budget} <- Budget.grow(state.budget, @region_words, 0, regions: 1),
         :ok <- Limits.check(state.next + 1, state.limits.max_regions, :source_regions),
         :ok <- Limits.check(depth, state.limits.max_depth, :source_depth) do
      html_region(source, parent, span, mapping, metadata, depth, %{state | budget: budget})
    end
  end

  defp region(source, kind, parent, span, mapping, metadata, depth, state) do
    with :ok <- Limits.check(byte_size(source), state.limits.max_bytes, :source_bytes),
         {:ok, budget} <- Budget.grow(state.budget, @region_words, 0, regions: 1),
         :ok <- Limits.check(state.next + 1, state.limits.max_regions, :source_regions),
         :ok <- Limits.check(depth, state.limits.max_depth, :source_depth),
         {:ok, facts, budget} <-
           scan(source, kind, Map.put(metadata, :root?, parent == nil), %{
             state
             | budget: budget
           }) do
      finish_region(source, kind, parent, span, mapping, metadata, facts, depth, %{
        state
        | budget: budget
      })
    else
      {:error, :invalid_json, budget} ->
        with {:ok, budget} <- Budget.shrink(budget, Budget.growth(budget, state.budget)),
             do: {:error, :invalid_json, budget}

      error ->
        error
    end
  end

  defp finish_region(source, kind, parent, span, mapping, metadata, facts, depth, state) do
    id = state.next

    item = %SourceRegion{
      id: id,
      source: source,
      kind: kind,
      parent: parent,
      span: span,
      mapping: mapping,
      metadata: metadata,
      facts: facts
    }

    scans = Map.update(state.scans, kind, 1, &(&1 + 1))

    state = %{
      state
      | next: id + 1,
        bytes: state.bytes + byte_size(source),
        scans: scans,
        regions: Map.put(state.regions, id, item)
    }

    with {:ok, item, state} <- children(item, depth, state) do
      {:ok, id, %{state | regions: Map.put(state.regions, id, item)}}
    end
  end

  # Scans an HTML document and creates its places and child regions in a single tag pass.
  defp html_region(source, parent, span, mapping, metadata, depth, state) do
    id = state.next

    item = %SourceRegion{
      id: id,
      source: source,
      kind: :html,
      parent: parent,
      span: span,
      mapping: mapping,
      metadata: metadata,
      facts: nil
    }

    state = %{
      state
      | next: id + 1,
        bytes: state.bytes + byte_size(source),
        scans: Map.update(state.scans, :html, 1, &(&1 + 1)),
        regions: Map.put(state.regions, id, item)
    }

    with {:ok, headers, budget} <- header_tags(Map.put(metadata, :root?, parent == nil), state),
         {:ok, budget} <- Budget.grow(budget, @tags_words),
         {:ok, children, state, _number, most} <-
           reduce_header_tags(headers, item, depth, %{state | budget: budget}),
         tags = initial_html_tags(headers),
         {:ok, {tags, children, state, _number, most}, budget} <-
           HTMLSpans.reduce_tags_result(
             source,
             [],
             state.budget,
             {tags, children, state, 0, most},
             &html_tag(&1, &2, &3, item, depth)
           ) do
      tags = %{
        tags
        | index: :binary.copy(tags.index),
          read: tags.read + most,
          last: state.next - 1
      }

      item = %{item | facts: %{tags: tags, instructions: []}, children: Enum.reverse(children)}
      {:ok, id, %{state | budget: budget, regions: Map.put(state.regions, id, item)}}
    end
  end

  defp initial_html_tags(headers) do
    %Tags{
      headers: headers,
      policy: Enum.reduce(headers, 0, &max(Core.policy_scratch(&1), &2))
    }
  end

  defp reduce_header_tags(headers, item, depth, state) do
    start = {:ok, [], state, -length(headers), 0}
    Enum.reduce_while(headers, start, &numbered_tag(&1, &2, item, depth))
  end

  defp html_tag(tag, {tags, children, state, number, most}, budget, item, depth) do
    case HTMLSpans.reference_attributes(tag) do
      nil ->
        {:cont, {tags, children, %{state | budget: budget}, number, most}, budget}

      attributes ->
        html_reference_tag(
          tag,
          attributes,
          tags,
          children,
          state,
          number,
          most,
          budget,
          item,
          depth
        )
    end
  end

  defp html_reference_tag(
         tag,
         attributes,
         tags,
         children,
         state,
         number,
         most,
         budget,
         item,
         depth
       ) do
    with {:ok, budget} <- Budget.grow(budget, 0, Tags.record_bytes()) do
      tags = %{
        tags
        | index: Tags.put(tags.index, tag),
          policy: max(tags.policy, HTMLSpans.policy_scratch(attributes)),
          read: max(tags.read, HTMLSpans.read_scratch(tag, attributes))
      }

      kept = HTMLSpans.kept_tag(tag, attributes)

      case tag_children(item, kept, number, depth, %{state | budget: budget, read: 0}) do
        {:ok, ids, state} ->
          acc = {tags, Enum.reverse(ids, children), state, number + 1, max(most, state.read)}
          {:cont, acc, state.budget}

        error ->
          error
      end
    end
  end

  defp scan(source, :xml, metadata, state) do
    case document_kind(source, metadata, state) do
      :xml ->
        scan_xml(source, metadata, state)

      kind ->
        url = state.opts[:referrer_url] || state.opts[:url] || ""
        Document.read(source, kind, url, state.opts, state.budget)
    end
  end

  defp scan(source, {:javascript, goal}, _metadata, state) when goal in [:module, :script] do
    with {:ok, scan, budget} <- JsParser.Scanner.scan_result(source, goal, state.budget),
         {:ok, notes, budget} <- SourceMap.lexical_notes_result(source, scan, budget),
         do: {:ok, %{scan: scan, source_map_notes: notes}, budget}
  end

  defp scan(_source, {:javascript, _goal}, _metadata, _state), do: {:error, :invalid_script_goal}

  defp scan(source, :css, metadata, state) do
    with {:ok, facts, budget} <-
           CssParser.Scanner.analyze_result(
             source,
             [mode: Map.get(metadata, :css_mode, :stylesheet)],
             state.budget
           ),
         {:ok, notes, budget} <- SourceMap.lexical_notes_result(source, facts, budget),
         do: {:ok, Map.put(facts, :source_map_notes, notes), budget}
  end

  defp scan(source, kind, _metadata, state)
       when kind in [:json, :import_map, :speculation_rules, :source_map] do
    keep = if kind == :import_map, do: :all, else: :read

    case JSON.decode_located_result(source, state.budget, keep) do
      {:ok, decoded, budget} ->
        {:ok, decoded, budget}

      {:error, :invalid_json, budget} ->
        {:error, :invalid_json, budget}

      {:error, {:limit, key}, _budget}
      when key in [
             :max_input_bytes,
             :max_depth,
             :max_tokens,
             :max_string_bytes,
             :max_number_bytes
           ] ->
        {:error, {:limit, {:json, key}}}

      {:error, reason, _budget} ->
        {:error, reason}
    end
  end

  defp scan(source, :attribute, metadata, state) do
    case metadata.name do
      name when name in ["srcset", "imagesrcset"] ->
        Srcset.spans_result(source, state.budget)

      "content" ->
        scan_refresh_attribute(source, state.budget)

      _name ->
        with {:ok, budget} <- Budget.count(state.budget, :facts), do: {:ok, :value, budget}
    end
  end

  defp document_kind(source, %{root?: true}, %{page?: true} = state) do
    kind = if MediaType.control?(state.opts[:content_type]), do: Document.kind(source)
    if kind in [nil, :text], do: :xml, else: kind
  end

  defp document_kind(_source, _metadata, _state), do: :xml

  defp scan_xml(source, metadata, state) do
    with {:ok, facts, budget} <-
           XMLSpans.analyze_result(
             source,
             [
               content_type: state.opts[:content_type],
               max_bytes: state.limits.max_bytes,
               max_depth: state.limits.max_xml_depth,
               max_attributes: state.limits.max_xml_attributes,
               max_tokens: state.limits.max_xml_tokens
             ],
             state.budget
           ) do
      if MediaType.xhtml?(state.opts[:content_type]) do
        prepend_xhtml_headers(facts, metadata, %{state | budget: budget})
      else
        {:ok, facts, budget}
      end
    end
  end

  defp prepend_xhtml_headers(facts, metadata, state) do
    with {:ok, headers, budget} <- header_tags(metadata, state),
         {:ok, budget} <- Budget.charge(budget, Budget.cost(:list_cell, length(headers))),
         do: {:ok, %{facts | tags: headers ++ facts.tags}, budget}
  end

  defp scan_refresh_attribute(source, budget) do
    scratch = byte_size(source) + Budget.cost(:token)

    with {:ok, budget} <- Budget.reserve(budget, scratch) do
      facts =
        case HTMLRefresh.target(source) do
          nil -> []
          %{url: url, span: {at, len}} -> [{at, len, url}]
        end

      with {:ok, budget} <-
             Budget.grow(budget, @fact_words * length(facts), 0, facts: length(facts)),
           {:ok, budget} <- Budget.release(budget, scratch),
           do: {:ok, facts, budget}
    end
  end

  defp header_tags(%{root?: true}, state) do
    headers = state.opts[:headers] || []

    bytes =
      Enum.reduce(headers, 0, fn
        {name, value}, acc when is_binary(value) ->
          acc + byte_size(value) + if(is_binary(name), do: byte_size(name), else: 0)

        _header, acc ->
          acc
      end)

    with :ok <- Limits.check(length(headers), state.limits.max_facts, :headers),
         :ok <- Limits.check(bytes, state.limits.max_total_bytes, :header_bytes),
         {:ok, elements, budget} <- DocumentHeaders.elements_result(headers, state.budget),
         {:ok, rules, budget} <- SpeculationRules.header_urls_result(headers, budget),
         {:ok, budget} <- Budget.charge(budget, Budget.cost(:token, length(rules))) do
      elements =
        elements ++
          Enum.map(rules, &{"link", [{"href", &1}, {"crawler-speculation-rules", "true"}], []})

      build_header_tags(elements, budget)
    end
  end

  defp header_tags(_metadata, state), do: {:ok, [], state.budget}

  defp build_header_tags(elements, budget) do
    elements
    |> Enum.reduce_while({:ok, [], budget, 0}, &build_header_tag/2)
    |> case do
      {:ok, tags, budget, _index} -> {:ok, Enum.reverse(tags), budget}
      error -> error
    end
  end

  defp build_header_tag({name, attrs, _children}, {:ok, tags, budget, index}) do
    count = length(attrs) + 1

    bytes =
      Budget.cost(:tag) + Budget.cost(:attribute, count) + Budget.cost(:list_cell, 3 * count)

    case Budget.charge(budget, bytes, facts: count + 1) do
      {:ok, budget} ->
        attrs =
          Enum.map(attrs ++ [{"crawler-from-header", "true"}], fn {attr_name, value} ->
            %{
              name: attr_name,
              decoded: value,
              segments: nil,
              span: nil,
              value_span: nil,
              value: value,
              namespace_uri: nil
            }
          end)

        tag = %{
          name: name,
          attributes: attrs,
          active_attributes: HTMLSpans.attribute_projection(attrs, :html),
          span: {-index - 1, 0},
          namespace: :html,
          closing?: false,
          in_template?: false,
          in_shadow_root?: false,
          self_closing?: true,
          content_span: nil,
          xml_base: nil,
          header?: true
        }

        {:cont, {:ok, [tag | tags], budget, index + 1}}

      error ->
        {:halt, error}
    end
  end

  defp children(%{kind: :xml} = item, depth, state) do
    result =
      Enum.reduce_while(item.facts.tags, {:ok, [], state}, fn
        %{in_template?: true}, result ->
          {:cont, result}

        tag, {:ok, children, state} ->
          case tag_children(item, tag, nil, depth, state) do
            {:ok, ids, state} -> {:cont, {:ok, Enum.reverse(ids, children), state}}
            {:error, _reason} = error -> {:halt, error}
          end
      end)

    case result do
      {:ok, children, state} -> {:ok, %{item | children: Enum.reverse(children)}, state}
      error -> error
    end
  end

  defp children(%{kind: kind} = item, depth, state)
       when kind == :css or elem(kind, 0) == :javascript do
    notes = Enum.filter(item.facts.source_map_notes, &(&1.kind == :mapping))

    result =
      if item.parent == nil,
        do: SourceMap.header_reference_result(state.opts, state.budget),
        else: {:ok, nil, state.budget}

    with {:ok, header, budget} <- result do
      source_map_children(item, depth, %{state | budget: budget}, notes, header)
    end
  end

  defp children(item, _depth, state), do: {:ok, item, state}

  defp source_map_children(item, depth, state, notes, header) do
    notes = source_map_notes(item, notes, header)
    item = %{item | facts: Map.put(item.facts, :source_map_urls, Enum.map(notes, & &1.raw))}

    Enum.reduce_while(notes, {:ok, item, state}, fn note, {:ok, item, state} ->
      add_source_map_child(note, item, depth, state)
    end)
  end

  defp source_map_notes(item, notes, header) when is_binary(header) do
    note = List.last(notes)

    [
      %{
        raw: header,
        at: if(note, do: note.at, else: byte_size(item.source)),
        len: if(note, do: note.len, else: 0),
        header?: note == nil
      }
    ]
  end

  defp source_map_notes(_item, notes, _header),
    do: Enum.map(notes, &Map.put(&1, :header?, false))

  defp add_source_map_child(note, item, depth, state) do
    case source_map_child(note, item, depth, state) do
      {:ok, id, state} ->
        {:cont, {:ok, %{item | children: item.children ++ [id]}, state}}

      {:error, :invalid_json, budget} ->
        recover_invalid_json(item, state, budget)

      {:skip, budget} ->
        {:cont, {:ok, item, %{state | budget: budget}}}

      error ->
        {:halt, error}
    end
  end

  defp recover_invalid_json(item, state, budget) do
    case Budget.shrink(budget, Budget.growth(budget, state.budget)) do
      {:ok, budget} -> {:cont, {:ok, item, %{state | budget: budget}}}
      error -> {:halt, error}
    end
  end

  defp source_map_child(note, item, depth, state) do
    case SourceMap.decode_data_result(note.raw, state.budget) do
      {:ok, payload, meta, encoding, budget} ->
        metadata = %{
          data_url: note.raw,
          header?: note.header?,
          directive_kind: if(item.kind == :css, do: :css, else: :javascript)
        }

        region(
          payload,
          :source_map,
          item.id,
          {note.at, note.len},
          {:data, meta, encoding},
          metadata,
          depth + 1,
          %{state | budget: budget}
        )

      result ->
        result
    end
  end

  # The facts of the attributes of one tag are read again together.
  defp numbered_tag(tag, {:ok, children, state, number, most}, item, depth) do
    case tag_children(item, tag, number, depth, %{state | read: 0}) do
      {:ok, ids, state} ->
        {:cont, {:ok, Enum.reverse(ids, children), state, number + 1, max(most, state.read)}}

      error ->
        {:halt, error}
    end
  end

  # A tag of a page has a number. Its regions share it, when they keep it.
  defp tag_children(item, tag, number, depth, state) do
    hold = Core.policy_scratch(tag)

    with {:ok, budget} <- Budget.reserve(state.budget, hold) do
      attrs = HTMLSpans.active_attributes(tag, item.kind)

      with {:ok, attr_ids, state} <-
             attr_children(item, tag, number, attrs, depth, %{state | budget: budget}),
           {:ok, text_ids, state} <- text_child(item, tag, depth, state),
           {:ok, budget} <- Budget.release(state.budget, hold),
           ids = attr_ids ++ text_ids,
           {:ok, budget} <- keep_tag(budget, tag, number, ids) do
        {:ok, ids, %{state | budget: budget}}
      end
    end
  end

  defp keep_tag(budget, _tag, _number, []), do: {:ok, budget}
  defp keep_tag(budget, _tag, number, _ids) when number == nil or number < 0, do: {:ok, budget}

  defp keep_tag(budget, tag, _number, _ids) do
    {words, bytes} = HTMLSpans.reference_tag_size(tag)
    Budget.grow(budget, words, bytes)
  end

  defp attr_children(item, tag, number, attrs, depth, state) do
    result =
      Enum.reduce_while(attrs, {:ok, [], state, 0}, fn attr, {:ok, ids, state, place} ->
        case attr_child(item, tag, number, attr, place, depth, state) do
          {:ok, id, state} -> {:cont, {:ok, [id | ids], state, place + 1}}
          {:ok, state} -> {:cont, {:ok, ids, state, place + 1}}
          error -> {:halt, error}
        end
      end)

    case result do
      {:ok, ids, state, _place} -> {:ok, Enum.reverse(ids), state}
      error -> error
    end
  end

  defp attr_child(item, tag, number, attr, place, depth, state) do
    kind = attribute_kind(tag, attr)

    cond do
      kind == nil or (not is_tuple(attr.value_span) and tag[:header?] != true) ->
        {:ok, state}

      kind == :attribute and number != nil and number >= 0 ->
        attribute_place(item, number, attr, place, depth, state)

      true ->
        attribute_region(item, tag, attr, kind, depth, state)
    end
  end

  # The facts of the attribute are read again with it.
  defp attribute_place(item, number, attr, place, depth, state) do
    with {:ok, _check} <- Budget.count(state.budget, :regions),
         {:ok, _source, _mapping, budget} <- attribute_source(item, attr, state.budget),
         size = byte_size(attr.decoded),
         :ok <- Limits.check(size, state.limits.max_bytes, :source_bytes),
         {:ok, budget} <- Budget.grow(budget, 0, Regions.place_bytes(), regions: 1),
         :ok <- Limits.check(state.next + 1, state.limits.max_regions, :source_regions),
         :ok <- Limits.check(depth + 1, state.limits.max_depth, :source_depth),
         {:ok, _facts, scanned} <-
           scan(attr.decoded, :attribute, %{name: attr.name}, %{state | budget: budget}),
         {bytes, _words} = growth = Budget.growth(scanned, budget),
         {:ok, budget} <- Budget.shrink(scanned, growth) do
      {:ok,
       %{
         state
         | budget: budget,
           next: state.next + 1,
           bytes: state.bytes + size,
           read: state.read + bytes,
           scans: Map.update(state.scans, :attribute, 1, &(&1 + 1)),
           places: Regions.put_place(state.places, state.next, item.id, number, place, size)
       }}
    end
  end

  defp attribute_region(item, tag, attr, kind, depth, state) do
    with {:ok, _check} <- Budget.count(state.budget, :regions),
         {:ok, source, mapping, budget} <- attribute_source(item, attr, state.budget) do
      state = %{state | budget: budget}
      metadata = attribute_metadata(kind, tag, attr)
      region(source, kind, item.id, attr.value_span, mapping, metadata, depth + 1, state)
    end
  end

  defp attribute_metadata(:css, tag, attr),
    do: %{tag: tag, name: attr.name, attribute: attr, css_mode: :declarations}

  defp attribute_metadata(_kind, tag, attr), do: %{tag: tag, name: attr.name, attribute: attr}

  defp attribute_kind(tag, %{name: "srcdoc"}) do
    if tag.name == "iframe" and tag.namespace == :html, do: :html, else: :attribute
  end

  defp attribute_kind(_tag, %{name: name}) do
    cond do
      name == "style" or HTMLReferences.presentation_attribute?(name) ->
        :css

      name in ~w(href xlink:href src srcset imagesrcset content data poster background) ->
        :attribute

      true ->
        nil
    end
  end

  defp attribute_source(_item, %{value_span: nil} = attr, budget),
    do: {:ok, attr.decoded, nil, budget}

  defp attribute_source(%{kind: :html}, attr, budget) do
    count = length(attr.segments || [nil])

    with {:ok, budget} <- Budget.count(budget, :facts, count),
         do: {:ok, attr.decoded, :attribute, budget}
  end

  # The scanner counted the segments of an XML value.
  defp attribute_source(%{kind: :xml}, attr, budget), do: {:ok, attr.decoded, :attribute, budget}

  defp text_child(item, tag, depth, state) do
    kind = text_kind(tag)

    if kind == nil or tag.content_span == nil do
      {:ok, [], state}
    else
      {source, mapping} = text_source(item, tag)
      metadata = %{tag: tag, inline_source: true, css_mode: :stylesheet}

      case region(source, kind, item.id, tag.content_span, mapping, metadata, depth + 1, state) do
        {:ok, id, state} ->
          {:ok, [id], state}

        {:error, :invalid_json, budget} when kind in [:import_map, :speculation_rules] ->
          {:ok, [], %{state | budget: budget}}

        error ->
          error
      end
    end
  end

  defp text_kind(%{namespace: namespace} = tag) when namespace in [:html, :svg] do
    attrs = HTMLSpans.policy_attributes(tag)

    cond do
      tag.name == "style" and HTMLReferences.css_style_element?(attrs) ->
        :css

      tag.name == "script" and namespace == :html and HTMLReferences.import_map?(attrs) ->
        :import_map

      tag.name == "script" and namespace == :html and HTMLReferences.speculation_rules?(attrs) and
          HTMLReferences.attribute(attrs, "src") == nil ->
        :speculation_rules

      tag.name == "script" and inline_script?(tag, attrs) ->
        {:javascript, HTMLReferences.script_goal(attrs)}

      true ->
        nil
    end
  end

  defp text_kind(_tag), do: nil

  defp inline_script?(%{namespace: :html}, attrs),
    do: HTMLReferences.script_source(attrs) == :inline

  defp inline_script?(%{namespace: :svg}, attrs),
    do: HTMLReferences.svg_script_source(attrs) == :inline

  defp text_source(%{kind: :html, source: source}, tag),
    do: {HTMLSpans.slice(source, tag.content_span), :identity}

  defp text_source(%{kind: :xml}, tag), do: {tag.content, tag.content_segments}
end

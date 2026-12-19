defmodule Crawler.XMLSpans do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans
  alias Crawler.MediaType

  @html "http://www.w3.org/1999/xhtml"
  @svg "http://www.w3.org/2000/svg"
  @math "http://www.w3.org/1998/Math/MathML"
  @xml "http://www.w3.org/XML/1998/namespace"
  @xmlns "http://www.w3.org/2000/xmlns/"
  @document_text_elements ~w(loc link thumbnail_loc content_loc guid)
  @document_prose_elements ~w(title description summary subtitle caption keywords)
  @empty_document_summary %{
    tokens: 0,
    max_token_bytes: 0,
    max_scalar_bytes: 0,
    max_depth: 0,
    max_attributes: 0,
    attributes: 0
  }
  @space ~c" \t\n\r"
  @name_stop @space ++ ~c"/=>?"
  @entities %{"amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'"}
  # XML 1.0 Fifth Edition, productions 4 and 4a; QName parts exclude colons.
  @name_start ~S|A-Z_a-z\x{C0}-\x{D6}\x{D8}-\x{F6}\x{F8}-\x{2FF}\x{370}-\x{37D}\x{37F}-\x{1FFF}\x{200C}-\x{200D}\x{2070}-\x{218F}\x{2C00}-\x{2FEF}\x{3001}-\x{D7FF}\x{F900}-\x{FDCF}\x{FDF0}-\x{FFFD}\x{10000}-\x{EFFFF}|
  @name_char @name_start <> ~S|\-.0-9\x{B7}\x{300}-\x{36F}\x{203F}-\x{2040}|
  @ncname_pattern "[#{@name_start}][#{@name_char}]*"
  @ncname Regex.compile!("\\A#{@ncname_pattern}\\z", "u")
  @name Regex.compile!("\\A(?:#{@ncname_pattern}:)?#{@ncname_pattern}\\z", "u")

  # A read tag with its span and its cells, its closing tag, and its frame.
  @tag_words 50
  @closing_words 30
  @frame_words 30
  # A read attribute with its spans, its parts of the source, its place in two
  # sets of names, and its cells.
  @attribute_words 80
  # A decoded part of a value, with its cells. A part of a captured text also has
  # a span of the source and one of the text.
  @segment_words 9
  @text_segment_words 16
  # A captured text with its place in the map of the texts, and its tag again.
  @content_words 45
  # A kept tag with its span and its cell, and a kept attribute with its spans, its
  # parts of the source, and its cells.
  @reference_words 22
  @kept_attribute_words 24
  # A base with its place in the map of the bases.
  @base_words 14
  # What a name space declaration adds to the map of the frame, besides a copy.
  @namespace_words 40

  # The value of a declaration, which the frames keep and later tags share.
  @declaration_words 12

  # The attributes that control documents read, besides those of reference policy.
  @control_attributes ~w(href rel url src ispermalink xml:base)
  # Nothing reads more than this of a closing tag.
  @closing_tag %{name: "", closing?: true, namespace: :xml, attributes: []}

  def analyze_result(body, opts, budget) when is_binary(body) do
    opts = Map.new(opts)
    document_text? = opts[:document_text] == true

    limits = %{
      bytes: Map.get(opts, :max_bytes, 20_000_000),
      depth: Map.get(opts, :max_depth, 256),
      tokens: Map.get(opts, :max_tokens, 100_000),
      attributes: Map.get(opts, :max_attributes, 1_024)
    }

    cond do
      not valid_limits?(limits) ->
        {:error, :invalid_limits}

      byte_size(body) > limits.bytes ->
        {:error, {:limit, :xml_bytes}}

      body == "" ->
        if document_text? do
          budget = charge!(budget, Budget.cost(:frame))
          {:ok, %{tags: [], instructions: [], document_summary: @empty_document_summary}, budget}
        else
          {:ok, %{tags: [], instructions: []}, budget}
        end

      true ->
        scratch = Budget.heap(@frame_words)
        budget = if document_text?, do: charge!(budget, Budget.cost(:frame)), else: budget

        type_scratch =
          512 +
            if(is_binary(opts[:content_type]), do: byte_size(opts[:content_type]) * 8, else: 0)

        budget = reserve!(budget, scratch + type_scratch)
        namespace = default_namespace(opts[:content_type])
        budget = release!(budget, type_scratch)

        state = %{
          keep: Map.get(opts, :keep, :control),
          stack: [],
          depth: 0,
          tags: [],
          contents: %{},
          instructions: [],
          tokens: 0,
          tag_count: 0,
          instruction_count: 0,
          base_count: 0,
          budget: budget,
          parser_scratch: scratch,
          document_text?: document_text?,
          document_summary: if(document_text?, do: @empty_document_summary),
          default_namespace: namespace
        }

        walk(body, 0, state, %{"xml" => @xml, "" => nil}, limits)
    end
  catch
    {:xml_budget_error, reason} -> {:error, reason}
  end

  @doc """
  Returns the effective base of each `xml:base` of the tags by its number. A tag
  without one around it has the base of the document.
  """
  def resolve_bases_result(tags, base, budget) do
    tags
    |> Enum.reduce({%{}, budget}, fn
      %{xml_base: {_number, _value, _parent} = chain}, {bases, budget} ->
        resolve_chain(chain, base, bases, budget)

      _tag, result ->
        result
    end)
    |> then(fn {bases, budget} -> {:ok, bases, budget} end)
  catch
    {:xml_budget_error, reason} -> {:error, reason}
  end

  @doc "The effective base of a tag, from the bases that `resolve_bases_result/3` returns."
  def effective_base(%{xml_base: {number, _value, _parent}}, _base, bases),
    do: Map.fetch!(bases, number)

  def effective_base(_tag, base, _bases), do: base

  defp resolve_chain({number, _value, _parent}, _base, bases, budget)
       when is_map_key(bases, number),
       do: {bases, budget}

  defp resolve_chain({number, value, parent}, base, bases, budget) do
    {bases, budget} =
      if parent, do: resolve_chain(parent, base, bases, budget), else: {bases, budget}

    inherited = if parent, do: Map.fetch!(bases, elem(parent, 0)), else: base
    budget = grow!(budget, @base_words)
    {effective, budget} = merge_base(value, inherited, budget)
    {Map.put(bases, number, effective), budget}
  end

  def decode_with_spans_result(value, offset, context, budget) do
    decode(value, offset, context, budget)
  catch
    {:xml_budget_error, reason} -> {:error, reason}
  end

  defp summarize_token(state, bytes) do
    count = state.tokens + 1

    summary =
      if state.document_text? do
        %{
          state.document_summary
          | tokens: count,
            max_token_bytes: max(state.document_summary.max_token_bytes, bytes)
        }
      end

    %{state | tokens: count, document_summary: summary}
  end

  defp summarize_scalar(%{document_text?: false} = state, _bytes), do: state

  defp summarize_scalar(state, bytes) do
    %{
      state
      | document_summary: %{
          state.document_summary
          | max_scalar_bytes: max(state.document_summary.max_scalar_bytes, bytes)
        }
    }
  end

  defp summarize_attributes(%{document_text?: false} = state, _attrs), do: state

  defp summarize_attributes(state, attrs) do
    count = length(attrs)

    summary = %{
      state.document_summary
      | attributes: state.document_summary.attributes + count,
        max_attributes: max(state.document_summary.max_attributes, count)
    }

    Enum.reduce(attrs, %{state | document_summary: summary}, fn attr, state ->
      summarize_scalar(state, elem(attr.value_span, 1))
    end)
  end

  defp summarize_opening(state, attrs) do
    state = summarize_attributes(state, attrs)

    if state.document_text? do
      %{
        state
        | document_summary: %{
            state.document_summary
            | max_depth: max(state.document_summary.max_depth, state.depth + 1)
          }
      }
    else
      state
    end
  end

  defp document_frame(_local, _attrs, false, budget), do: {nil, budget}

  defp document_frame(local, attrs, true, budget) do
    folded = if byte_size(local) <= 13, do: String.downcase(local, :ascii)
    capture? = folded in @document_text_elements

    {bounded?, budget} =
      cond do
        capture? or folded in @document_prose_elements -> {true, budget}
        folded == "content" -> content_prose(attrs, budget)
        true -> {false, budget}
      end

    {%{capture?: capture?, bounded?: bounded?, scalar?: true}, budget}
  end

  defp content_prose(attrs, budget) do
    attr =
      Enum.find(attrs, fn attr ->
        byte_size(attr.qualified_name) == 3 and
          String.downcase(attr.qualified_name, :ascii) == "url"
      end)

    if attr do
      scratch = Budget.cost(:frame, 2) + byte_size(attr.decoded) * 2
      budget = reserve!(budget, scratch)
      prose? = String.trim(attr.decoded) == ""
      {prose?, release!(budget, scratch)}
    else
      {true, budget}
    end
  end

  defp nested_scalar(
         %{stack: [%{document: %{capture?: true, scalar?: true} = document} = frame | rest]} =
           state
       ) do
    frame = %{frame | document: %{document | scalar?: false}}
    %{state | stack: [frame | rest]}
  end

  defp nested_scalar(state), do: state

  defp valid_limits?(limits) do
    Enum.all?(limits, fn
      {:bytes, value} -> is_integer(value) and value >= 0
      {_key, value} -> is_integer(value) and value > 0
    end)
  end

  defp default_namespace(type) do
    cond do
      MediaType.xhtml?(type) -> @html
      MediaType.svg?(type) -> @svg
      true -> nil
    end
  end

  defp walk(body, offset, state, _namespaces, _limits) when offset == byte_size(body) do
    if state.stack == [] do
      scratch = Budget.heap(2, state.tag_count + state.instruction_count)
      budget = reserve!(state.budget, scratch)
      tags = with_contents(state.tags, state.contents, [])
      facts = %{tags: tags, instructions: Enum.reverse(state.instructions)}
      budget = release!(budget, scratch + state.parser_scratch)

      if state.document_text?,
        do: {:ok, Map.put(facts, :document_summary, state.document_summary), budget},
        else: {:ok, facts, budget}
    else
      {:error, :invalid_xml}
    end
  end

  defp walk(body, offset, state, namespaces, limits) do
    with :ok <- token_limit(state, limits),
         {:ok, next, state} <- token(body, offset, state, namespaces, limits) do
      walk(body, next, summarize_token(state, next - offset), namespaces, limits)
    end
  end

  # Reverses the tags. Only a tag with a captured text is built again.
  defp with_contents([], _contents, tags), do: tags

  defp with_contents([%{closing?: false, span: {start, _length}} = tag | rest], contents, tags)
       when is_map_key(contents, start) do
    {span, content, segments, scalar?} = Map.fetch!(contents, start)
    tag = %{tag | content_span: span, content: content, content_segments: segments}
    tag = if scalar? == nil, do: tag, else: %{tag | content_scalar?: scalar?}
    with_contents(rest, contents, [tag | tags])
  end

  defp with_contents([tag | rest], contents, tags),
    do: with_contents(rest, contents, [tag | tags])

  defp token_limit(%{tokens: count}, %{tokens: limit}) when count >= limit,
    do: {:error, {:limit, :xml_tokens}}

  defp token_limit(_state, _limits), do: :ok

  defp token(body, offset, state, namespaces, limits) do
    cond do
      starts?(body, offset, "<!--") -> terminated(body, offset + 4, "-->", state)
      starts?(body, offset, "<![CDATA[") -> cdata(body, offset + 9, state)
      starts?(body, offset, "<?") -> instruction(body, offset, state, limits)
      starts?(body, offset, "<!") -> declaration(body, offset + 2, state, nil, 0)
      starts?(body, offset, "</") -> closing(body, offset, state)
      starts?(body, offset, "<") -> opening(body, offset, state, namespaces, limits)
      true -> text(body, offset, state)
    end
  end

  defp terminated(body, offset, ending, state) do
    case match(body, offset, ending) do
      {finish, length} -> {:ok, finish + length, state}
      :nomatch -> {:error, :invalid_xml}
    end
  end

  defp text(body, offset, state) do
    finish =
      case match(body, offset, "<") do
        {at, _length} -> at
        :nomatch -> byte_size(body)
      end

    with {:ok, state} <- add_text(state, body, offset, finish, :text),
         do: {:ok, finish, state}
  end

  defp cdata(body, offset, %{stack: [_frame | _rest]} = state) do
    case match(body, offset, "]]>") do
      {finish, 3} ->
        with {:ok, state} <- add_text(state, body, offset, finish, :cdata),
             do: {:ok, finish + 3, state}

      :nomatch ->
        {:error, :invalid_xml}
    end
  end

  defp cdata(_body, _offset, _state), do: {:error, :invalid_xml}

  defp add_text(%{stack: [%{capture?: true} = frame | rest]} = state, body, offset, finish, kind) do
    value = binary_part(body, offset, finish - offset)

    with {:ok, text, segments, budget} <- decode(value, offset, kind, state.budget) do
      budget = grow!(budget, @text_segment_words * (length(segments) + 1))
      pieces = add_growth(frame.pieces, Budget.growth(budget, state.budget))

      frame = %{
        frame
        | text: [text | frame.text],
          text_size: frame.text_size + byte_size(text),
          pieces: pieces,
          segments: text_segments(segments, frame, kind)
      }

      {:ok, summarize_scalar(%{state | stack: [frame | rest], budget: budget}, finish - offset)}
    end
  end

  # Another text is only checked, and its parts are counted.
  defp add_text(state, body, offset, finish, kind) do
    value = binary_part(body, offset, finish - offset)

    with {:ok, :counted, [], budget} <- decode(value, offset, kind, state.budget, :counted),
         do: {:ok, summarize_scalar(%{state | budget: budget}, finish - offset)}
  end

  defp text_segments(_segments, %{segments: nil}, _kind), do: nil

  defp text_segments(segments, frame, kind) do
    kind = if kind == :text, do: :xml_text, else: :xml_cdata

    Enum.reduce(segments, frame.segments, fn {at, length, source_at, source_length}, all ->
      [
        %{
          span: {source_at, source_length},
          decoded_span: {frame.text_size + at, length},
          kind: kind
        }
        | all
      ]
    end)
  end

  defp add_growth({bytes, words}, {more_bytes, more_words}),
    do: {bytes + more_bytes, words + more_words}

  defp opening(body, offset, state, namespaces, limits) do
    state = nested_scalar(state)

    with :ok <- depth_limit(state, limits),
         budget <- grow!(state.budget, @tag_words, 0, facts: 1),
         {:ok, qualified, after_name, budget} <- name(body, offset + 1, budget),
         {:ok, attrs, finish, self_closing?, budget} <-
           attributes(body, after_name, limits.attributes, budget),
         words <- @frame_words + namespace_words(state, namespaces, attrs),
         budget <- grow!(budget, words),
         inherited <- inherited_namespaces(state, namespaces, attrs),
         {:ok, namespaces} <- bindings(attrs, inherited),
         {:ok, namespace, local} <- expanded_name(qualified, namespaces, true),
         {:ok, attrs} <- expand_attributes(attrs, namespaces) do
      read = Budget.growth(budget, state.budget)
      {document, budget} = document_frame(local, attrs, state.document_text?, budget)
      state = summarize_opening(state, attrs)
      {bases, state} = bases(attrs, state)

      capture? =
        (local in ["script", "style"] and namespace in [@html, @svg]) or
          (document != nil and document.capture?)

      tag = %{
        name: HTMLSpans.intern(local),
        namespace: vocabulary(namespace),
        namespace_uri: namespace,
        closing?: false,
        self_closing?: self_closing?,
        span: {offset, finish - offset},
        attributes: attrs,
        xml_base: bases,
        in_template?: in_template?(state.stack)
      }

      {kept, budget} = keep(tag, document, state.keep, budget)
      kept_before = state.tag_count
      state = add_tag(state, kept)

      # What the read charged is paid on for what stays.
      budget = shrink!(budget, read)

      if self_closing? do
        {_declared, budget} =
          if kept, do: declare(tag, kept, state.keep, budget), else: {nil, budget}

        {:ok, finish, %{state | budget: budget}}
      else
        {declared, budget} = declare(tag, kept, state.keep, budget)

        frame = %{
          qualified_name: qualified,
          namespaces: namespaces,
          start: offset,
          content_start: finish,
          template?: tag.in_template? or (local == "template" and namespace == @html),
          bases: bases,
          # A tag that was left out has no text to keep.
          capture?: capture? and kept != nil,
          document: document,
          text: [],
          text_size: 0,
          pieces: {0, 0},
          segments: if(document == nil or not document.capture?, do: []),
          words: words,
          declared: declared,
          kept_before: kept_before
        }

        # The name and the spaces of names live until the closing tag.
        budget = grow!(budget, words)

        {:ok, finish,
         %{state | stack: [frame | state.stack], depth: state.depth + 1, budget: budget}}
      end
    end
  end

  defp add_tag(state, nil), do: state

  defp add_tag(state, tag),
    do: %{state | tags: [tag | state.tags], tag_count: state.tag_count + 1}

  # Each base has a number, and the bases around it.
  defp bases(attrs, state) do
    parent =
      case state.stack do
        [frame | _rest] -> frame.bases
        [] -> nil
      end

    case Enum.find(attrs, &xml_base?/1) do
      nil ->
        {parent, state}

      attr ->
        {{state.base_count, attr.decoded, parent}, %{state | base_count: state.base_count + 1}}
    end
  end

  defp xml_base?(attr), do: attr.namespace_uri == @xml and attr.name == "base"

  # The tags and the attributes that the caller reads. `:references` keeps those of
  # reference policy, and `:control` each opening tag, with the attributes that a
  # control document reads too.
  defp keep(%{in_template?: true}, _document, :references, budget), do: {nil, budget}

  defp keep(tag, document, mode, budget) do
    kept = Enum.filter(tag.attributes, &keep_attribute?(&1, tag, mode))

    if mode == :control or HTMLSpans.reference_tag?(tag.name, tag.attributes) or
         Enum.any?(kept, &xml_base?/1) do
      budget = keep!(budget, @reference_words + kept_words(kept), kept)
      attributes = Enum.map(kept, &kept_attribute(&1, tag, mode))
      {kept_tag(tag, attributes, document), budget}
    else
      {nil, budget}
    end
  end

  # The decoded values stay when the read attributes are released.
  defp keep!(budget, words, attributes) do
    {words, bytes} =
      Enum.reduce(attributes, {words, 0}, fn attr, {words, bytes} ->
        if attr.decoded == attr.value do
          {words, bytes}
        else
          size = byte_size(attr.decoded)
          {words + Budget.binary_words(size), bytes + Budget.binary_bytes(size)}
        end
      end)

    grow!(budget, words, bytes)
  end

  defp kept_words(attributes) do
    Enum.reduce(attributes, 0, fn attr, words ->
      words + @kept_attribute_words + @segment_words * length(attr.segments)
    end)
  end

  defp keep_attribute?(_attr, %{name: "base"}, _mode), do: true

  defp keep_attribute?(attr, _tag, mode) do
    HTMLSpans.policy_attribute?(attr.name) or xml_base?(attr) or
      (mode == :control and byte_size(attr.qualified_name) <= 11 and
         String.downcase(attr.qualified_name, :ascii) in @control_attributes)
  end

  defp kept_attribute(attr, tag, mode) do
    {start, _length} = attr.value_span

    %{
      name: HTMLSpans.intern(attr.name),
      qualified_name: if(mode == :control, do: HTMLSpans.intern(attr.qualified_name)),
      namespace_uri: attr.namespace_uri,
      decoded: attr.decoded,
      segments: kept_segments(attr.segments, start, byte_size(attr.value)),
      span: if(tag.name == "base" or attr.name == "integrity" or xml_base?(attr), do: attr.span),
      value_span: attr.value_span
    }
  end

  # As in HTML, no segments are the whole value, and others are relative to it.
  defp kept_segments([{0, size, start, size}], start, size), do: nil

  defp kept_segments(segments, start, _size) do
    for {at, length, source_at, source_length} <- segments,
        do: {at, length, source_at - start, source_length}
  end

  defp kept_tag(tag, attributes, %{capture?: true}) do
    %{
      name: tag.name,
      namespace: tag.namespace,
      namespace_uri: tag.namespace_uri,
      closing?: false,
      self_closing?: tag.self_closing?,
      span: tag.span,
      attributes: attributes,
      content_span: nil,
      content: "",
      content_segments: [],
      content_scalar?: true,
      xml_base: tag.xml_base,
      in_template?: tag.in_template?,
      in_shadow_root?: false
    }
  end

  defp kept_tag(tag, attributes, _document) do
    %{
      name: tag.name,
      namespace: tag.namespace,
      namespace_uri: tag.namespace_uri,
      closing?: false,
      self_closing?: tag.self_closing?,
      span: tag.span,
      attributes: attributes,
      content_span: nil,
      content: "",
      content_segments: [],
      xml_base: tag.xml_base,
      in_template?: tag.in_template?,
      in_shadow_root?: false
    }
  end

  defp depth_limit(%{depth: depth}, %{depth: limit}) when depth >= limit,
    do: {:error, {:limit, :xml_depth}}

  defp depth_limit(_state, _limits), do: :ok

  # A declaration makes another map of the spaces of names. A large map shares the
  # parts that did not change.
  defp namespace_words(state, namespaces, attrs) do
    size =
      case state.stack do
        [frame | _rest] -> map_size(frame.namespaces)
        [] -> map_size(namespaces)
      end

    case Enum.count(attrs, &declaration?/1) do
      0 when state.stack == [] -> 2 * size + 8
      0 -> 0
      count -> count * @namespace_words + 2 * min(size, 64) + 8
    end
  end

  defp declaration?(%{qualified_name: "xmlns"}), do: true
  defp declaration?(%{qualified_name: "xmlns:" <> _prefix}), do: true
  defp declaration?(_attr), do: false

  # The frame has the values of its declarations and its base, and so do the tags
  # that are kept from it on. A kept tag pays for those of its attributes.
  defp declare(tag, kept, mode, budget) do
    declared =
      Enum.filter(tag.attributes, fn attr ->
        (declaration?(attr) or xml_base?(attr)) and
          (kept == nil or not keep_attribute?(attr, tag, mode))
      end)

    charged = keep!(budget, @declaration_words * length(declared), declared)
    {Budget.growth(charged, budget), charged}
  end

  defp release_declared(declared, count, count, budget), do: shrink!(budget, declared)
  defp release_declared(_declared, _before, _count, budget), do: budget

  defp inherited_namespaces(%{stack: [frame | _rest]}, _namespaces, _attrs),
    do: frame.namespaces

  defp inherited_namespaces(state, namespaces, attrs) do
    if Enum.any?(attrs, &declaration?/1),
      do: namespaces,
      else: Map.put(namespaces, "", state.default_namespace)
  end

  defp in_template?([frame | _rest]), do: frame.template?
  defp in_template?([]), do: false

  defp closing(body, offset, %{stack: [frame | rest]} = state) do
    with budget <- grow!(state.budget, @closing_words, 0, facts: 1),
         {:ok, qualified, after_name, budget} <- name(body, offset + 2, budget),
         true <- qualified == frame.qualified_name,
         finish <- skip_space(body, after_name),
         true <- starts?(body, finish, ">") do
      state =
        if frame.document != nil and frame.document.bounded?,
          do: summarize_scalar(state, offset - frame.content_start),
          else: state

      budget = release_declared(frame.declared, frame.kept_before, state.tag_count, budget)
      {tag, budget} = closing_tag(state.keep, budget)
      state = %{add_tag(state, tag) | stack: rest, depth: state.depth - 1, budget: budget}
      state = if frame.capture?, do: add_content(state, frame, offset), else: state

      {:ok, finish + 1, %{state | budget: shrink_heap!(state.budget, frame.words)}}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_xml}
    end
  end

  defp closing(_body, _offset, _state), do: {:error, :invalid_xml}

  defp closing_tag(:references, budget),
    do: {nil, shrink_heap!(budget, @closing_words)}

  defp closing_tag(:control, budget),
    do: {@closing_tag, shrink_heap!(budget, @closing_words - 4)}

  defp add_content(state, frame, finish) do
    budget = grow!(state.budget, @content_words)
    {content, budget} = content(frame, budget)

    content = {
      {frame.content_start, finish - frame.content_start},
      content,
      Enum.reverse(frame.segments || []),
      if(frame.document != nil and frame.document.capture?, do: frame.document.scalar?)
    }

    %{state | budget: budget, contents: Map.put(state.contents, frame.start, content)}
  end

  # One piece is the text. Others become a new one.
  defp content(%{text: []}, budget), do: {"", budget}
  defp content(%{text: [text]}, budget), do: {text, budget}

  defp content(frame, budget) do
    words = Budget.binary_words(frame.text_size)
    budget = grow!(budget, words, Budget.binary_bytes(frame.text_size))
    {frame.text |> Enum.reverse() |> IO.iodata_to_binary(), release_pieces(frame, budget)}
  end

  # The segments of the source stay.
  defp release_pieces(%{segments: nil, pieces: pieces}, budget), do: shrink!(budget, pieces)

  defp release_pieces(%{segments: segments, pieces: {bytes, words}}, budget) do
    kept = @text_segment_words * length(segments)
    shrink!(budget, {bytes - Budget.heap(kept), words - kept})
  end

  defp instruction(body, offset, state, limits) do
    with {:ok, target, after_name, budget} <- name(body, offset + 2, state.budget, @ncname),
         {finish, 2} <- match(body, after_name, "?>") do
      if target == "xml-stylesheet" do
        budget = grow!(budget, @reference_words, 0, facts: 1)

        case pseudo_attributes(body, after_name, finish, limits.attributes, budget) do
          {:ok, attrs, budget} ->
            state = summarize_attributes(state, attrs)
            {attrs, budget} = instruction_attributes(attrs, state, budget)

            instruction = %{
              target: target,
              attributes: attrs,
              span: {offset, finish + 2 - offset},
              in_template?: in_template?(state.stack)
            }

            {:ok, finish + 2,
             %{
               state
               | budget: budget,
                 instruction_count: state.instruction_count + 1,
                 instructions: [instruction | state.instructions]
             }}

          {:error, _reason} = error ->
            error
        end
      else
        {:ok, finish + 2, %{state | budget: budget}}
      end
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_xml}
    end
  end

  defp instruction_attributes(attrs, state, budget) do
    read = Budget.growth(budget, state.budget)
    kept = Enum.filter(attrs, &instruction_attribute?(&1.name))
    budget = keep!(budget, @reference_words + kept_words(kept), kept)

    attributes =
      for attr <- kept, do: %{name: attr.name, decoded: attr.decoded, value_span: attr.value_span}

    {attributes, shrink!(budget, read)}
  end

  defp instruction_attribute?("href"), do: true
  # Policy reads this one in each case.
  defp instruction_attribute?(<<name::binary-size(4)>>),
    do: String.downcase(name, :ascii) == "type"

  defp instruction_attribute?(_name), do: false

  defp declaration(body, offset, _state, _quote, _depth) when offset >= byte_size(body),
    do: {:error, :invalid_xml}

  defp declaration(body, offset, state, quote, depth) do
    byte = :binary.at(body, offset)

    cond do
      quote != nil ->
        declaration(body, offset + 1, state, if(byte == quote, do: nil, else: quote), depth)

      byte in [?', ?"] ->
        declaration(body, offset + 1, state, byte, depth)

      byte == ?[ ->
        declaration(body, offset + 1, state, nil, depth + 1)

      byte == ?] and depth > 0 ->
        declaration(body, offset + 1, state, nil, depth - 1)

      byte == ?> and depth == 0 ->
        {:ok, offset + 1, state}

      true ->
        declaration(body, offset + 1, state, nil, depth)
    end
  end

  defp name(body, offset, budget, pattern \\ @name) do
    finish = name_end(body, offset, byte_size(body))
    size = finish - offset
    scratch = 512 + size * 8
    budget = reserve!(budget, scratch)
    value = binary_part(body, offset, size)

    if valid_name?(value, pattern),
      do: {:ok, value, finish, release!(budget, scratch)},
      else: {:error, :invalid_xml}
  end

  defp valid_name?(value, pattern) do
    case ascii_name_start(value, pattern == @name) do
      :non_ascii -> String.valid?(value) and Regex.match?(pattern, value)
      valid? -> valid?
    end
  end

  defp ascii_name_start(<<byte, rest::binary>>, allow_colon?)
       when byte in ?A..?Z or byte in ?a..?z or byte == ?_,
       do: ascii_name_rest(rest, allow_colon?)

  defp ascii_name_start(<<byte, _rest::binary>>, _allow_colon?) when byte >= 0x80, do: :non_ascii
  defp ascii_name_start(_value, _allow_colon?), do: false

  defp ascii_name_rest(<<>>, _allow_colon?), do: true

  defp ascii_name_rest(<<byte, rest::binary>>, allow_colon?)
       when byte in ?A..?Z or byte in ?a..?z or byte in ?0..?9 or byte in [?_, ?-, ?.],
       do: ascii_name_rest(rest, allow_colon?)

  defp ascii_name_rest(<<?:, rest::binary>>, true), do: ascii_name_start(rest, false)
  defp ascii_name_rest(<<byte, _rest::binary>>, _allow_colon?) when byte >= 0x80, do: :non_ascii
  defp ascii_name_rest(_value, _allow_colon?), do: false

  defp name_end(_body, offset, size) when offset >= size, do: offset

  defp name_end(body, offset, size) do
    if :binary.at(body, offset) in @name_stop,
      do: offset,
      else: name_end(body, offset + 1, size)
  end

  defp attributes(body, offset, limit, budget),
    do: attributes(body, offset, limit, [], MapSet.new(), budget)

  defp attributes(body, offset, limit, attrs, seen, budget) do
    start = skip_space(body, offset)

    cond do
      starts?(body, start, "/>") ->
        {:ok, Enum.reverse(attrs), start + 2, true, budget}

      starts?(body, start, ">") ->
        {:ok, Enum.reverse(attrs), start + 1, false, budget}

      start == offset ->
        {:error, :invalid_xml}

      limit == 0 ->
        {:error, {:limit, :xml_attributes}}

      true ->
        with {:ok, attr, next, budget} <- attribute(body, start, offset, budget),
             false <- MapSet.member?(seen, attr.qualified_name) do
          seen = MapSet.put(seen, attr.qualified_name)
          attributes(body, next, limit - 1, [attr | attrs], seen, budget)
        else
          {:error, _reason} = error -> error
          _other -> {:error, :invalid_xml}
        end
    end
  end

  defp attribute(body, start, span_start, budget, boundary \\ nil) do
    boundary = boundary || byte_size(body)

    with budget <- grow!(budget, @attribute_words, 0, facts: 1),
         {:ok, qualified, after_name, budget} <- name(body, start, budget),
         equal <- skip_space(body, after_name),
         true <- starts?(body, equal, "="),
         quote_at <- skip_space(body, equal + 1),
         true <- quote_at < boundary,
         quote when quote in [?', ?"] <- :binary.at(body, quote_at),
         {finish, 1} <-
           :binary.match(body, <<quote>>, scope: {quote_at + 1, boundary - quote_at - 1}),
         value <- binary_part(body, quote_at + 1, finish - quote_at - 1),
         false <- String.contains?(value, "<"),
         {:ok, decoded, segments, budget} <-
           decode(value, quote_at + 1, :attribute, budget) do
      {:ok,
       %{
         name: qualified,
         qualified_name: qualified,
         namespace_uri: nil,
         value: value,
         decoded: decoded,
         span: {span_start, finish + 1 - span_start},
         value_span: {quote_at + 1, finish - quote_at - 1},
         segments: segments
       }, finish + 1, budget}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_xml}
    end
  end

  defp pseudo_attributes(body, offset, finish, limit, budget),
    do: pseudo_attributes(body, offset, finish, limit, [], budget)

  defp pseudo_attributes(body, offset, finish, limit, attrs, budget) do
    start = skip_space(body, offset)

    cond do
      start == finish ->
        {:ok, Enum.reverse(attrs), budget}

      start > finish or start == offset ->
        {:error, :invalid_xml}

      limit == 0 ->
        {:error, {:limit, :xml_attributes}}

      true ->
        with {:ok, attr, next, budget} when next <= finish <-
               attribute(body, start, offset, budget, finish) do
          pseudo_attributes(body, next, finish, limit - 1, [attr | attrs], budget)
        else
          {:error, _reason} = error -> error
          _other -> {:error, :invalid_xml}
        end
    end
  end

  defp bindings(attrs, namespaces) do
    Enum.reduce_while(attrs, {:ok, namespaces}, fn attr, {:ok, namespaces} ->
      case String.split(attr.qualified_name, ":", parts: 2) do
        ["xmlns"] -> put_binding(namespaces, "", attr.decoded)
        ["xmlns", prefix] -> put_binding(namespaces, prefix, attr.decoded)
        _other -> {:cont, {:ok, namespaces}}
      end
    end)
  end

  defp put_binding(namespaces, prefix, uri) do
    if (prefix == "xml" and uri != @xml) or prefix == "xmlns" or uri == @xmlns or
         (uri == @xml and prefix != "xml") or (prefix != "" and uri == "") do
      {:halt, {:error, :invalid_xml}}
    else
      {:cont, {:ok, Map.put(namespaces, prefix, if(uri == "", do: nil, else: uri))}}
    end
  end

  defp expanded_name(qualified, namespaces, element?) do
    case String.split(qualified, ":", parts: 2) do
      [local] ->
        {:ok, if(element?, do: namespaces[""], else: nil), local}

      [prefix, local] ->
        case namespaces[prefix] do
          nil -> {:error, :invalid_xml}
          uri -> {:ok, uri, local}
        end
    end
  end

  defp expand_attributes(attrs, namespaces) do
    result =
      Enum.reduce_while(attrs, {:ok, [], MapSet.new()}, fn attr, {:ok, acc, seen} ->
        expanded =
          if declaration?(attr),
            do: {:ok, @xmlns, attr.qualified_name |> String.split(":") |> List.last()},
            else: expanded_name(attr.qualified_name, namespaces, false)

        case expanded do
          {:ok, uri, local} ->
            key = {uri, local}

            if MapSet.member?(seen, key) do
              {:halt, {:error, :invalid_xml}}
            else
              attr = %{attr | name: local, namespace_uri: uri}
              {:cont, {:ok, [attr | acc], MapSet.put(seen, key)}}
            end

          {:error, _reason} = error ->
            {:halt, error}
        end
      end)

    case result do
      {:ok, attrs, _seen} -> {:ok, Enum.reverse(attrs)}
      {:error, _reason} = error -> error
    end
  end

  defp vocabulary(@html), do: :html
  defp vocabulary(@svg), do: :svg
  defp vocabulary(@math), do: :math
  defp vocabulary(_uri), do: :xml

  defp merge_base(value, base, budget) do
    size = byte_size(value) + if(is_binary(base), do: byte_size(base), else: 0)
    # URI.merge builds path segments while both inputs and the final URI overlap.
    scratch = 4_096 + size * 256
    budget = reserve!(budget, scratch)
    {result, copied?} = merge_base(value, base)

    budget = release!(budget, scratch)

    if copied? do
      size = byte_size(result)
      {result, grow!(budget, Budget.binary_words(size), Budget.binary_bytes(size))}
    else
      {result, budget}
    end
  end

  defp merge_base(value, base) do
    with %URI{} = reference <- URI.parse(value),
         false <- has_ctl_or_space?(value) do
      if is_binary(base),
        do: {base |> URI.parse() |> URI.merge(reference) |> URI.to_string(), true},
        else: {value, false}
    else
      _other -> {base, false}
    end
  rescue
    ArgumentError -> {base, false}
  end

  defp has_ctl_or_space?(<<byte, _rest::binary>>) when byte <= 0x20, do: true
  defp has_ctl_or_space?(<<_byte, rest::binary>>), do: has_ctl_or_space?(rest)
  defp has_ctl_or_space?(<<>>), do: false

  # Decodes a value to a new binary only when a reference or a line ending changes
  # it. With `:counted`, the value is checked, and no part of it is kept.
  defp decode(value, source_offset, context, budget, out \\ {<<>>, []}) do
    patterns = patterns(context)

    cond do
      value == "" ->
        {:ok, if(out == :counted, do: out, else: value), [], budget}

      :binary.match(value, patterns) == :nomatch ->
        plain(value, source_offset, out, budget)

      out == :counted ->
        with {:ok, :counted, budget} <-
               decode_parts(value, 0, source_offset, patterns, out, budget),
             do: {:ok, :counted, [], budget}

      true ->
        # The text grows by doubling, and the block that it leaves can still be there.
        scratch = 3 * byte_size(value) + 256
        budget = reserve!(budget, scratch)

        with {:ok, {text, segments}, budget} <-
               decode_parts(value, 0, source_offset, patterns, out, budget) do
          size = byte_size(text)
          budget = grow!(budget, Budget.binary_words(size), Budget.binary_bytes(size))
          text = :binary.copy(text)
          {:ok, text, Enum.reverse(segments), release!(budget, scratch)}
        end
    end
  end

  # A reference has no meaning in a literal, and a text keeps its line feeds.
  defp patterns(:attribute), do: ["&", "\r", "\n", "\t"]
  defp patterns(:text), do: ["&", "\r"]
  defp patterns(:cdata), do: ["\r"]

  defp plain(_value, _source_offset, :counted, budget),
    do: {:ok, :counted, [], count!(budget)}

  defp plain(value, source_offset, _out, budget) do
    size = byte_size(value)
    {:ok, value, [{0, size, source_offset, size}], grow!(budget, @segment_words, 0, facts: 1)}
  end

  defp decode_parts(value, offset, source_offset, patterns, out, budget) do
    size = byte_size(value)

    case :binary.match(value, patterns, scope: {offset, size - offset}) do
      :nomatch ->
        {out, budget} = part(out, value, offset, size - offset, source_offset, budget)
        {:ok, out, budget}

      {at, 1} ->
        {out, budget} = part(out, value, offset, at - offset, source_offset, budget)

        if :binary.at(value, at) == ?&,
          do: decode_entity(value, at, source_offset, patterns, out, budget),
          else: decode_space(value, at, source_offset, patterns, out, budget)
    end
  end

  defp decode_space(value, at, source_offset, patterns, out, budget) do
    length =
      if :binary.at(value, at) == ?\r and at + 1 < byte_size(value) and
           :binary.at(value, at + 1) == ?\n,
         do: 2,
         else: 1

    replacement = if "\n" in patterns, do: " ", else: "\n"
    budget = part!(out, budget)
    out = put(out, replacement, source_offset + at, length)
    decode_parts(value, at + length, source_offset, patterns, out, budget)
  end

  defp decode_entity(value, start, source_offset, patterns, out, budget) do
    case match(value, start + 1, ";") do
      {finish, 1} ->
        size = finish - start - 1
        scratch = 512 + size * 16
        budget = out |> part!(budget) |> reserve!(scratch)
        decoded = entity(binary_part(value, start + 1, size))

        if is_binary(decoded) do
          out = put(out, decoded, source_offset + start, finish + 1 - start)
          budget = release!(budget, scratch)
          decode_parts(value, finish + 1, source_offset, patterns, out, budget)
        else
          {:error, :invalid_xml}
        end

      :nomatch ->
        {:error, :invalid_xml}
    end
  end

  defp part(out, _value, _start, 0, _source_offset, budget), do: {out, budget}

  defp part(out, value, start, size, source_offset, budget) do
    budget = part!(out, budget)
    {put(out, binary_part(value, start, size), source_offset + start, size), budget}
  end

  defp part!(:counted, budget), do: count!(budget)
  defp part!(_out, budget), do: grow!(budget, @segment_words, 0, facts: 1)

  defp put(:counted, _part, _source_at, _source_size), do: :counted

  defp put({text, segments}, part, source_at, source_size) do
    segment = {byte_size(text), byte_size(part), source_at, source_size}
    {<<text::binary, part::binary>>, [segment | segments]}
  end

  defp charge!(budget, bytes), do: budget!(Budget.charge(budget, bytes))
  defp count!(budget), do: budget!(Budget.count(budget, :facts))

  defp grow!(budget, words, bytes \\ 0, counters \\ []),
    do: budget!(Budget.grow(budget, words, bytes, counters))

  defp shrink!(budget, growth), do: budget!(Budget.shrink(budget, growth))
  defp shrink_heap!(budget, words), do: budget!(Budget.shrink_heap(budget, words))
  defp reserve!(budget, bytes), do: budget!(Budget.reserve(budget, bytes))
  defp release!(budget, bytes), do: budget!(Budget.release(budget, bytes))
  defp budget!({:ok, budget}), do: budget
  defp budget!({:error, reason}), do: throw({:xml_budget_error, reason})

  defp entity("#x" <> digits), do: codepoint(digits, 16)
  defp entity("#" <> digits), do: codepoint(digits, 10)
  defp entity(name), do: @entities[name]

  defp codepoint(digits, base) do
    valid? = if base == 16, do: hex_digits?(digits), else: dec_digits?(digits)
    significant = String.trim_leading(digits, "0")
    number = if significant == "", do: "0", else: significant
    parsed = if valid? and byte_size(number) <= 7, do: Integer.parse(number, base)

    case parsed do
      {point, ""}
      when point in [9, 10, 13] or point in 0x20..0xD7FF or
             point in 0xE000..0xFFFD or point in 0x10000..0x10FFFF ->
        <<point::utf8>>

      _other ->
        nil
    end
  end

  defp hex_digits?(<<>>), do: false
  defp hex_digits?(digits), do: hex_digits_rest?(digits)

  defp hex_digits_rest?(<<>>), do: true

  defp hex_digits_rest?(<<byte, rest::binary>>)
       when byte in ?0..?9 or byte in ?a..?f or byte in ?A..?F,
       do: hex_digits_rest?(rest)

  defp hex_digits_rest?(_rest), do: false

  defp dec_digits?(<<>>), do: false
  defp dec_digits?(digits), do: dec_digits_rest?(digits)

  defp dec_digits_rest?(<<>>), do: true
  defp dec_digits_rest?(<<byte, rest::binary>>) when byte in ?0..?9, do: dec_digits_rest?(rest)
  defp dec_digits_rest?(_rest), do: false

  defp skip_space(body, offset) when offset >= byte_size(body), do: offset

  defp skip_space(body, offset) do
    if :binary.at(body, offset) in @space, do: skip_space(body, offset + 1), else: offset
  end

  defp starts?(body, offset, prefix) do
    size = byte_size(prefix)
    offset + size <= byte_size(body) and binary_part(body, offset, size) == prefix
  end

  defp match(body, offset, pattern),
    do: :binary.match(body, pattern, scope: {offset, byte_size(body) - offset})
end

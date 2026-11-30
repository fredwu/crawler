defmodule Crawler.HTMLSpans do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans.CharacterReferences
  alias Crawler.HTMLSpans.Context
  alias Crawler.HTMLSpans.Markup
  alias Crawler.HTMLSpans.ScriptData
  alias Crawler.HTMLSpans.Tags

  # The names that reference policy reads. They share one copy each.
  @attribute_names Map.new(
                     ~w(href xlink:href src srcset imagesrcset content data poster background
                        style srcdoc fill stroke filter clip-path mask marker marker-start
                        marker-mid marker-end cursor rel type as crossorigin http-equiv name
                        integrity disabled language crawler-from-header
                        crawler-speculation-rules),
                     &{&1, &1}
                   )
  @tag_names Map.new(
               ~w(a area audio base body embed iframe image img input link meta object script
                  source style table tbody td tfoot th thead tr track video use feimage
                  lineargradient radialgradient pattern filter div span p li ul ol h1 h2 h3 h4
                  br button form label section nav header footer main article svg path g i b
                  em strong title head html template math),
               &{&1, &1}
             )
  @names Map.merge(@tag_names, @attribute_names)

  # Tags and attributes that can carry a reference, or that reference policy and
  # callbacks read without one.
  @reference_tags ~w(a area iframe embed object meta script link img image source table thead
                     tbody tfoot tr td th body video audio track input style base use feimage
                     lineargradient radialgradient pattern filter)
  @value_attributes ~w(href xlink:href src srcset imagesrcset content data poster background
                       style srcdoc fill stroke filter clip-path mask marker marker-start
                       marker-mid marker-end cursor)

  # A decoded part of a value, with its cells.
  @segment_words 9
  # A kept tag with its span and its cell, and a kept attribute with its spans, its
  # value, and its cells.
  @reference_words 18
  @kept_attribute_words 18

  @name ~r/^<(\/?)([A-Za-z][^\t\n\f\r \/>]*)/
  @text_elements ~w(script style textarea title xmp iframe noembed noframes plaintext)
  @end_tag_stop ~c"\t\n\f\r />"

  def tags(body, opts \\ []), do: collect(body, 0, [], opts, [])

  def tags_result(body, opts, budget), do: collect_result(body, 0, [], opts, [], budget)

  @doc """
  Returns the tags that reference policy reads, in source order.

  Closing tags, tags in a template, and tags that carry no reference are left
  out, and each tag has only the attributes that policy reads. Every tag and
  attribute still counts as a fact.
  """
  def reference_tags_result(body, budget) do
    keep = fn tag, tags, budget ->
      case reference_attributes(tag) do
        nil ->
          {:cont, tags, budget}

        attributes ->
          with {:ok, budget} <- Budget.grow(budget, 0, Tags.record_bytes()) do
            tags = %{
              tags
              | index: Tags.put(tags.index, tag),
                policy: max(tags.policy, policy_scratch(attributes)),
                read: max(tags.read, read_scratch(tag, attributes))
            }

            {:cont, tags, budget}
          end
      end
    end

    with {:ok, tags, budget} <- reduce_tags_result(body, [], budget, %Tags{}, keep),
         do: {:ok, %{tags | index: :binary.copy(tags.index)}, budget}
  end

  @doc "Reads one tag of `reference_tags_result/2` again."
  def reference_tag_at(body, {start, length} = span, facts) do
    project = fn source, attribute, name_span, budget ->
      project_attribute(source, attribute, 0, [], {:tag, name_span}, budget)
    end

    {:ok, attributes, budget} = Markup.tag_result(body, start, project, Budget.unlimited())
    {:ok, tag, _budget} = tag(binary_part(body, start, length), start, [], attributes, budget)
    attributes = Enum.filter(attributes, &is_map_key(@attribute_names, &1.name))
    kept_tag(%{Map.merge(tag, facts) | span: span}, attributes)
  end

  defp reference_attributes(%{closing?: true}), do: nil
  defp reference_attributes(%{in_template?: true}), do: nil

  defp reference_attributes(%{name: name, attributes: attributes}) do
    if name in @reference_tags or Enum.any?(attributes, &(&1.name in @value_attributes)),
      do: Enum.filter(attributes, &is_map_key(@attribute_names, &1.name))
  end

  # All attributes are read again. A copied name or a decoded value grows by
  # doubling, and the block that it leaves can still be there.
  defp read_scratch(%{attributes: all, name: name} = tag, attributes) do
    {name_words, name_bytes} = copied_name(tag)
    words = Markup.words(length(all)) + @kept_attribute_words * length(attributes) + name_words

    Enum.reduce(all, Budget.heap(words) + 3 * name_bytes + 2 * byte_size(name), fn
      %{segments: nil}, bytes ->
        bytes

      attr, bytes ->
        bytes + 3 * byte_size(attr.value) + Budget.heap(@segment_words * length(attr.segments))
    end)
  end

  @doc "The heap words, and the bytes beside the heap, of a tag that is read again."
  def reference_tag_size(%{name: name, attributes: attributes}) do
    size = byte_size(name)

    {words, bytes} =
      if is_map_key(@names, name),
        do: {0, 0},
        else: {Budget.binary_words(size), Budget.binary_bytes(size)}

    Enum.reduce(attributes, {@reference_words + words, bytes}, fn attr, {words, bytes} ->
      {words + attribute_words(attr), bytes + attribute_bytes(attr)}
    end)
  end

  @doc "What the policy of a tag can take while it reads these attributes."
  def policy_scratch(attributes) do
    Enum.reduce(attributes, 512, fn attr, bytes ->
      bytes + 128 * byte_size(attr.name) + policy_bytes(attr.name) * byte_size(attr.decoded)
    end)
  end

  # The policy folds the case of these values, and splits `rel` into its tokens.
  defp policy_bytes("rel"), do: 640
  defp policy_bytes(name) when name in ["type", "as", "crossorigin", "http-equiv"], do: 256
  defp policy_bytes("language"), do: 256
  defp policy_bytes(_name), do: 0

  # A decoded value is a new binary.
  defp attribute_words(%{segments: nil}), do: @kept_attribute_words

  defp attribute_words(attr) do
    @kept_attribute_words + @segment_words * length(attr.segments) +
      Budget.binary_words(byte_size(attr.decoded))
  end

  defp attribute_bytes(%{segments: nil}), do: 0
  defp attribute_bytes(attr), do: Budget.binary_bytes(byte_size(attr.decoded))

  defp kept_tag(tag, attributes) do
    attributes =
      for attr <- attributes do
        %{
          name: attr.name,
          decoded: attr.decoded,
          segments: attr.segments,
          span: if(attr.name == "integrity" or tag.name == "base", do: attr.span),
          value_span: attr.value_span
        }
      end

    %{
      name: tag.name,
      closing?: false,
      span: tag.span,
      self_closing?: tag.self_closing?,
      attributes: attributes,
      content_span: tag.content_span,
      namespace: tag.namespace,
      in_template?: false,
      in_shadow_root?: tag.in_shadow_root?
    }
  end

  def parser_source(body) do
    edits =
      body
      |> collect(0, [], [attributes: false, declarations: true, comments: true], [])
      |> Enum.flat_map(fn
        %{declaration?: true, span: span} -> [{span, "<!-- -->"}]
        %{comment?: true, span: span} -> parser_comment(body, span)
        _tag -> []
      end)

    rewrite(body, edits)
  end

  defp parser_comment(body, span) do
    source = slice(body, span)

    if source in ["<!-->", "<!--->"] or String.ends_with?(source, "--!>"),
      do: [{span, "<!-- -->"}],
      else: []
  end

  defp collect(body, offset, acc, opts, context) do
    {:ok, tags, _budget} = collect_result(body, offset, acc, opts, context, Budget.unlimited())
    tags
  end

  @doc """
  Reduces canonical tags without retaining their scanner records.

  The callback receives a borrowed tag and returns `{:cont, acc, budget}`,
  `{:halt, acc, budget}`, or an error. It must charge any retained projections
  separately. Tag and attribute storage is released after the callback. Live
  scanner context stays charged until its element closes or the reduction ends,
  in both modes.
  """
  def reduce_tags_result(body, opts, budget, acc, fun) do
    reduce_tags(body, 0, opts, [], budget, acc, fun, :borrow, {0, 0})
  end

  defp collect_result(body, offset, acc, opts, context, budget) do
    collect = fn tag, tags, budget -> {:cont, [tag | tags], budget} end

    with {:ok, acc, budget} <-
           reduce_tags(body, offset, opts, context, budget, acc, collect, :retain, {0, 0}) do
      scratch = Budget.cost(:list_cell, length(acc))

      with {:ok, budget} <- Budget.reserve(budget, scratch) do
        tags = Enum.reverse(acc)
        with {:ok, budget} <- Budget.release(budget, scratch), do: {:ok, tags, budget}
      end
    end
  end

  defp reduce_tags(body, offset, opts, context, budget, acc, fun, mode, held) do
    before = budget

    case next_tag(body, offset, opts, context, budget) do
      {:ok, nil, budget} ->
        with {:ok, budget} <-
               release_tag(mode, Budget.growth(budget, before), held, budget),
             do: {:ok, acc, budget}

      {:ok, {tag, next, context}, budget} ->
        allocated = Budget.growth(budget, before)
        next_held = Context.held(context)

        with {:ok, budget} <- hold_context(budget, next_held, held) do
          case fun.(tag, acc, budget) do
            {:cont, acc, budget} ->
              with {:ok, budget} <- release_tag(mode, allocated, {0, 0}, budget) do
                reduce_tags(body, next, opts, context, budget, acc, fun, mode, next_held)
              end

            {:halt, acc, budget} ->
              with {:ok, budget} <- release_tag(mode, allocated, next_held, budget),
                   do: {:ok, acc, budget}

            {:error, _reason} = error ->
              error
          end
        end

      {:error, _reason} = error ->
        error
    end
  end

  # A tag can open one element and close others.
  defp hold_context(budget, {words, bytes}, {held_words, held_bytes}) do
    {words, bytes} = {words - held_words, bytes - held_bytes}

    with {:ok, budget} <- Budget.grow(budget, max(words, 0), max(bytes, 0)),
         do: release_context(budget, {max(-words, 0), max(-bytes, 0)})
  end

  defp release_context(budget, {words, bytes}),
    do: Budget.shrink(budget, {Budget.heap(words) + bytes, words})

  defp release_tag(:retain, _allocated, held, budget), do: release_context(budget, held)

  defp release_tag(:borrow, allocated, held, budget) do
    with {:ok, budget} <- Budget.shrink(budget, allocated),
         do: release_context(budget, held)
  end

  defp next_tag(body, offset, opts, context, budget) do
    project = fn source, attribute, name_span, budget ->
      project_attribute(source, attribute, 0, opts, {:tag, name_span}, budget)
    end

    case Markup.next_result(body, offset, Context.foreign?(context), project, budget) do
      {:ok, {start, length, :tag, attributes}, budget} ->
        source = binary_part(body, start, length)
        consumed = start + length

        with {:ok, tag, budget} <- tag(source, start, opts, attributes, budget) do
          namespace = Context.namespace(tag, context)
          {content, skip} = content_span(remaining(body, consumed), tag, consumed, namespace)

          facts = %{
            content_span: content,
            namespace: namespace,
            in_template?: Context.in_template?(context),
            in_shadow_root?: Context.in_shadow_root?(context)
          }

          tag =
            Map.merge(
              tag,
              facts
            )

          next_context = Context.advance(tag, namespace, context)
          tag = Map.delete(tag, :context_attributes)
          {:ok, {tag, consumed + skip, next_context}, budget}
        end

      {:ok, {start, length, kind, _attributes}, budget} ->
        non_tag(body, {start, length, kind}, opts, context, budget)

      {:ok, nil, budget} ->
        {:ok, nil, budget}

      {:error, _reason} = error ->
        error
    end
  end

  defp non_tag(body, {start, length, kind}, opts, context, budget) do
    consumed = declaration_end(body, start, length, kind)

    cond do
      kind == :declaration and Keyword.get(opts, :declarations, false) ->
        with {:ok, budget} <- Budget.charge(budget, Budget.cost(:tag), facts: 1),
             do:
               {:ok,
                {%{
                   declaration?: true,
                   span: {start, consumed - start},
                   in_template?: Context.in_template?(context)
                 }, consumed, context}, budget}

      kind == :comment and Keyword.get(opts, :comments, false) ->
        with {:ok, budget} <- Budget.charge(budget, Budget.cost(:tag), facts: 1),
             do: {:ok, {%{comment?: true, span: {start, length}}, consumed, context}, budget}

      true ->
        next_tag(body, consumed, opts, context, budget)
    end
  end

  defp tag(source, start, opts, attributes, budget) do
    [{_closing_at, closing_length}, {name_start, name_length}] =
      Regex.run(@name, source, capture: :all_but_first, return: :index)

    with {:ok, name, budget} <- downcase_result(source, {name_start, name_length}, budget) do
      {:ok,
       %{
         name: name,
         closing?: closing_length != 0,
         source: source,
         span: {start, byte_size(source)},
         self_closing?:
           String.ends_with?(source, "/>") and
             not Enum.any?(attributes, & &1.terminal_slash?),
         attributes: if(Keyword.get(opts, :attributes, true), do: attributes, else: []),
         context_attributes: attributes
       }, budget}
    end
  end

  defp content_span(body, %{closing?: false, name: name}, offset, :html)
       when name in @text_elements do
    {length, consumed} = raw_end(body, name)
    {{offset, length}, consumed}
  end

  defp content_span(body, %{closing?: false, self_closing?: false, name: name}, offset, :svg)
       when name in ["script", "style"] do
    {length, consumed} = raw_end(body, name)
    {{offset, length}, consumed}
  end

  defp content_span(_body, _tag, _offset, _namespace), do: {nil, 0}

  defp raw_end(body, "plaintext"), do: {byte_size(body), byte_size(body)}
  defp raw_end(body, "script"), do: ScriptData.finish(body)

  defp raw_end(body, name) do
    case end_tag_start(body, name, 0) do
      nil ->
        {byte_size(body), byte_size(body)}

      start ->
        case Markup.finish(body, start) do
          {finish, true} -> {start, finish}
          {_finish, false} -> {byte_size(body), byte_size(body)}
        end
    end
  end

  defp end_tag_start(body, name, offset) do
    size = byte_size(body)

    case :binary.match(body, "</", scope: {offset, size - offset}) do
      {at, 2} ->
        stop = at + 2 + byte_size(name)

        if stop < size and :binary.at(body, stop) in @end_tag_stop and
             String.downcase(binary_part(body, at + 2, byte_size(name)), :ascii) == name,
           do: at,
           else: end_tag_start(body, name, at + 2)

      :nomatch ->
        nil
    end
  end

  def attributes(source, offset \\ 0, opts \\ []) do
    {:ok, attributes, _budget} = attributes_result(source, offset, opts, Budget.unlimited())
    attributes
  end

  def attributes_result(source, offset, opts, budget) do
    project = fn body, attribute, _finish, budget ->
      project_attribute(body, attribute, offset, opts, :attributes, budget)
    end

    Markup.attributes_result(source, project, budget)
  end

  defp project_attribute(
         source,
         %{span: span, name_span: name_span, value_span: value_span},
         offset,
         opts,
         mode,
         budget
       ) do
    with {:ok, name, budget} <- downcase_result(source, name_span, budget),
         {:ok, budget} <- Budget.charge(budget, Budget.cost(:binary)) do
      value = if value_span, do: slice(source, value_span), else: ""

      decode? =
        case mode do
          {:tag, name_span} ->
            Keyword.get(opts, :attributes, true) or
              (name == "encoding" and annotation_xml?(source, name_span) and String.valid?(value))

          :attributes ->
            Keyword.get(opts, :decode, true)
        end

      with {:ok, {decoded, segments}, budget} <- attribute_decode(value, decode?, budget) do
        {:ok,
         %{
           name: name,
           value: value,
           decoded: decoded,
           segments: segments,
           span: shift(span, offset),
           value_span: if(value_span, do: shift(value_span, offset)),
           terminal_slash?: terminal_slash?(source, value_span, value, mode)
         }, budget}
      end
    end
  end

  defp annotation_xml?(source, {_start, 14} = span),
    do: source |> slice(span) |> String.downcase(:ascii) == "annotation-xml"

  defp annotation_xml?(_source, _span), do: false

  defp attribute_decode(value, true, budget), do: decode_result(value, budget)
  defp attribute_decode(value, false, budget), do: {:ok, {value, nil}, budget}

  defp terminal_slash?(source, {start, length}, value, mode) do
    finish = start + length

    terminal? =
      if is_tuple(mode),
        do: finish < byte_size(source) and :binary.at(source, finish) == ?>,
        else: finish == byte_size(source) - 1

    terminal? and String.ends_with?(value, "/") and :binary.at(source, start - 1) not in [?", ?']
  end

  defp terminal_slash?(_source, _span, _value, _mode), do: false

  # A name that is already lower case is a part of the source. Another one grows
  # by doubling, and the block that it leaves can still be there.
  defp downcase_result(source, span, budget) do
    name = slice(source, span)

    if lowercase_ascii?(name) do
      {:ok, Map.get(@names, name, name), budget}
    else
      with {:ok, budget} <- Budget.charge(budget, 3 * byte_size(name) + 256) do
        name = for <<byte <- name>>, into: <<>>, do: <<lower(byte)>>
        {:ok, Map.get(@names, name) || :binary.copy(name), budget}
      end
    end
  end

  @doc """
  The heap words, and the bytes beside the heap, of the name of a read tag that is
  neither a part of the source nor one that policy reads.
  """
  def copied_name(%{name: name, source: source, closing?: closing?}) do
    size = byte_size(name)
    start = if closing?, do: 2, else: 1

    if is_map_key(@names, name) or binary_part(source, start, size) == name,
      do: {0, 0},
      else: {Budget.binary_words(size), Budget.binary_bytes(size)}
  end

  defp lower(byte) when byte in ?A..?Z, do: byte + 32
  defp lower(byte), do: byte

  @doc """
  Decodes the HTML character references of an attribute value.

  Returns `{decoded, segments}`. Each segment is `{decoded_at, decoded_length,
  source_at, source_length}`, relative to the value. Segments are `nil` when
  no reference was decoded, so the decoded value is the value itself.
  """
  def decode_result(value, budget) do
    case :binary.match(value, "&") do
      :nomatch ->
        {:ok, {value, nil}, budget}

      {at, 1} ->
        capacity =
          Budget.cost(:binary) + CharacterReferences.decoded_capacity(byte_size(value))

        with {:ok, budget} <- Budget.reserve(budget, capacity),
             {:ok, decoded, segments, budget} <-
               decode_references(value, at, 0, 0, <<>>, [], budget) do
          if segments == [] do
            with {:ok, budget} <- Budget.release(budget, capacity),
                 do: {:ok, {value, nil}, budget}
          else
            decoded = :binary.copy(decoded)

            with {:ok, budget} <-
                   Budget.settle(budget, capacity, Budget.cost(:binary) + byte_size(decoded)),
                 do: {:ok, {decoded, segments}, budget}
          end
        end
    end
  end

  defp decode_references(value, nil, literal_at, decoded_at, decoded, segments, budget) do
    if segments == [] do
      {:ok, decoded, [], budget}
    else
      length = byte_size(value) - literal_at

      with {:ok, budget} <- Budget.grow(budget, @segment_words) do
        segments = [{decoded_at, length, literal_at, length} | segments]
        decoded = <<decoded::binary, binary_part(value, literal_at, length)::binary>>
        {:ok, decoded, Enum.reverse(segments), budget}
      end
    end
  end

  defp decode_references(value, at, literal_at, decoded_at, decoded, segments, budget) do
    case CharacterReferences.attribute_reference(value, at) do
      nil ->
        next = next_reference(value, at + 1)
        decode_references(value, next, literal_at, decoded_at, decoded, segments, budget)

      {replacement, length} ->
        with {:ok, budget} <- Budget.grow(budget, 2 * @segment_words) do
          literal = at - literal_at
          reference_at = decoded_at + literal
          finish = at + length

          segments = [
            {reference_at, byte_size(replacement), at, length},
            {decoded_at, literal, literal_at, literal} | segments
          ]

          decoded =
            <<decoded::binary, binary_part(value, literal_at, literal)::binary,
              replacement::binary>>

          decode_references(
            value,
            next_reference(value, finish),
            finish,
            reference_at + byte_size(replacement),
            decoded,
            segments,
            budget
          )
        end
    end
  end

  defp next_reference(value, offset) do
    case :binary.match(value, "&", scope: {offset, byte_size(value) - offset}) do
      {at, 1} -> at
      :nomatch -> nil
    end
  end

  @doc """
  The `{name, decoded}` pairs of a tag that reference policy reads. A tag of a
  response header keeps them.
  """
  def policy_attributes(%{active_attributes: attributes}), do: attributes

  def policy_attributes(%{attributes: attributes, namespace_uri: _uri}),
    do: attribute_projection(attributes, :xml)

  def policy_attributes(%{attributes: attributes}), do: attribute_projection(attributes, :html)

  @doc "The one copy of a name that reference policy reads, or the name."
  def intern(name), do: Map.get(@names, name, name)

  @doc "Whether reference policy reads the attribute."
  def policy_attribute?(name), do: is_map_key(@attribute_names, name)

  @doc "Whether a tag can carry a reference, or policy or callbacks read it."
  def reference_tag?(name, attributes) do
    (byte_size(name) <= 14 and String.downcase(name, :ascii) in @reference_tags) or
      Enum.any?(attributes, &(&1.name in @value_attributes))
  end

  @doc "Projects the active attributes to `{name, decoded}` pairs."
  def attribute_projection(attributes, :html),
    do: attributes |> Enum.uniq_by(& &1.name) |> Enum.map(&{&1.name, &1.decoded})

  def attribute_projection(attributes, :xml) do
    for attr <- attributes, name = active_attribute_name(attr, :xml), do: {name, attr.decoded}
  end

  @doc false
  def active_attribute_name(attr, :html), do: attr.name

  def active_attribute_name(attr, :xml) do
    cond do
      Map.get(attr, :namespace_uri) == nil and lowercase_ascii?(attr.name) ->
        attr.name

      Map.get(attr, :namespace_uri) == "http://www.w3.org/1999/xlink" and attr.name == "href" ->
        "xlink:href"

      true ->
        nil
    end
  end

  @doc false
  def active_attributes(tag, kind \\ nil) do
    kind = active_attribute_mode(tag, kind)

    if kind == :html do
      Enum.uniq_by(tag.attributes, & &1.name)
    else
      Enum.flat_map(tag.attributes, &active_xml_attribute/1)
    end
  end

  defp active_xml_attribute(attr) do
    case active_attribute_name(attr, :xml) do
      nil -> []
      name when name == attr.name -> [attr]
      name -> [%{attr | name: name}]
    end
  end

  @doc false
  def active_attribute(tag, name, kind \\ nil) do
    kind = active_attribute_mode(tag, kind)
    Enum.find(tag.attributes, &(active_attribute_name(&1, kind) == name))
  end

  defp active_attribute_mode(tag, kind) do
    cond do
      tag[:header?] -> :html
      kind != nil -> kind
      Map.has_key?(tag, :namespace_uri) -> :xml
      true -> :html
    end
  end

  defp lowercase_ascii?(<<>>), do: true
  defp lowercase_ascii?(<<char, _rest::binary>>) when char in ?A..?Z, do: false
  defp lowercase_ascii?(<<_char, rest::binary>>), do: lowercase_ascii?(rest)

  def attribute(tag, name) do
    Enum.find(tag.attributes, &(&1.name == name))
  end

  @doc """
  Applies non-overlapping byte-span edits to the original source.

  Each edit is `{{start, length}, binary_replacement}`.
  Adjacent spans and boundary insertions are allowed. Insertions at the start
  of a replacement precede it; insertions at the same offset keep their input
  order. Invalid, overlapping, or out-of-range spans raise `ArgumentError`.
  """
  def rewrite(body, edits) do
    {parts, offset} =
      edits
      |> Enum.sort_by(&edit_position/1)
      |> Enum.reduce({[], 0}, fn {{start, length}, replacement}, {parts, offset} ->
        if start < offset or start + length > byte_size(body) do
          raise ArgumentError, "HTML edits must use non-overlapping spans within the source"
        end

        before = binary_part(body, offset, start - offset)
        {[replacement, before | parts], start + length}
      end)

    IO.iodata_to_binary([Enum.reverse(parts), remaining(body, offset)])
  end

  defp edit_position({{start, length}, replacement})
       when is_integer(start) and start >= 0 and is_integer(length) and length >= 0 and
              is_binary(replacement),
       do: {start, length}

  defp edit_position(_edit),
    do: raise(ArgumentError, "HTML edits must contain a byte span and a binary replacement")

  def slice(body, {start, length}), do: binary_part(body, start, length)

  @pi_space ~c" \t\n\f\r"
  @pi_stop @pi_space ++ ~c"?>="

  # Resume after an xml-stylesheet. Quoted values can contain ">" and "?>",
  # so the HTML declaration end is too early and those bytes are not markup.
  # "?>" outside quotes ends the instruction. ">" outside quotes does not:
  # resume after it, do not read a sheet, and leave the next instruction.
  # A quote that never closes runs to the end of the page.
  defp declaration_end(body, start, length, :declaration) do
    case xml_stylesheet_boundary(body, start) do
      {_kind, finish} when finish > start + length -> finish
      _other -> start + length
    end
  end

  defp declaration_end(_body, start, length, _kind), do: start + length

  defp xml_stylesheet_boundary(body, start) do
    size = byte_size(body)

    with true <- start + 2 <= size,
         "<?" <- binary_part(body, start, 2),
         {name, offset} <- take_pi_name(body, start + 2, size, <<>>),
         true <- byte_size(name) == 14 and String.downcase(name, :ascii) == "xml-stylesheet",
         {kind, finish} when kind in [:pi, :gt, :open] <- pi_boundary(body, offset, size, nil) do
      {kind, finish}
    else
      _miss -> nil
    end
  end

  defp pi_boundary(body, offset, size, delimiter) when offset < size do
    byte = :binary.at(body, offset)

    cond do
      delimiter == nil and byte == ?? and offset + 1 < size and
          :binary.at(body, offset + 1) == ?> ->
        {:pi, offset + 2}

      delimiter == nil and byte == ?> ->
        {:gt, offset + 1}

      delimiter == nil and byte in ~c"\"'" ->
        pi_boundary(body, offset + 1, size, byte)

      delimiter != nil and byte == delimiter ->
        pi_boundary(body, offset + 1, size, nil)

      true ->
        pi_boundary(body, offset + 1, size, delimiter)
    end
  end

  defp pi_boundary(_body, _offset, size, delimiter) when is_integer(delimiter), do: {:open, size}

  defp pi_boundary(_body, _offset, _size, _delimiter), do: nil

  defp take_pi_name(source, offset, size, <<>>) do
    finish = pi_name_end(source, offset, size)
    {binary_part(source, offset, finish - offset), finish}
  end

  defp pi_name_end(_source, offset, size) when offset >= size, do: offset

  defp pi_name_end(source, offset, size) do
    if :binary.at(source, offset) in @pi_stop,
      do: offset,
      else: pi_name_end(source, offset + 1, size)
  end

  defp shift({start, length}, offset), do: {start + offset, length}
  defp remaining(body, start), do: binary_part(body, start, byte_size(body) - start)
end

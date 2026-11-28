defmodule Crawler.HTMLSpans do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans.CharacterReferences
  alias Crawler.HTMLSpans.Context
  alias Crawler.HTMLSpans.Markup
  alias Crawler.HTMLSpans.ScriptData

  @name ~r/^<(\/?)([A-Za-z][^\t\n\f\r \/>]*)/
  @text_elements ~w(script style textarea title xmp iframe noembed noframes plaintext)
  @end_tag_stop ~c"\t\n\f\r />"

  def tags(body, opts \\ []), do: collect(body, 0, [], opts, [])

  def tags_result(body, opts, budget), do: collect_result(body, 0, [], opts, [], budget)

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
    reduce_tags(body, 0, opts, [], budget, acc, fun, :borrow, 0)
  end

  defp collect_result(body, offset, acc, opts, context, budget) do
    collect = fn tag, tags, budget -> {:cont, [tag | tags], budget} end

    with {:ok, acc, budget} <-
           reduce_tags(body, offset, opts, context, budget, acc, collect, :retain, 0) do
      scratch = Budget.cost(:list_cell, length(acc))

      with {:ok, budget} <- Budget.reserve(budget, scratch) do
        tags = Enum.reverse(acc)
        with {:ok, budget} <- Budget.release(budget, scratch), do: {:ok, tags, budget}
      end
    end
  end

  defp reduce_tags(body, offset, opts, context, budget, acc, fun, mode, context_bytes) do
    before = budget.retained

    case next_tag(body, offset, opts, context, budget) do
      {:ok, nil, budget} ->
        with {:ok, budget} <- release_tag(mode, budget.retained - before, context_bytes, budget),
             do: {:ok, acc, budget}

      {:ok, {tag, next, context}, budget} ->
        allocated = budget.retained - before
        next_context_bytes = Context.bytes(context)

        with {:ok, budget} <- hold_context(budget, next_context_bytes - context_bytes) do
          case fun.(tag, acc, budget) do
            {:cont, acc, budget} ->
              with {:ok, budget} <- release_tag(mode, allocated, 0, budget) do
                reduce_tags(body, next, opts, context, budget, acc, fun, mode, next_context_bytes)
              end

            {:halt, acc, budget} ->
              with {:ok, budget} <- release_tag(mode, allocated, next_context_bytes, budget),
                   do: {:ok, acc, budget}

            {:error, _reason} = error ->
              error
          end
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp hold_context(budget, bytes) when bytes >= 0, do: Budget.charge(budget, bytes)
  defp hold_context(budget, bytes), do: Budget.refund(budget, -bytes)

  defp release_tag(:retain, _allocated, context_bytes, budget),
    do: Budget.refund(budget, context_bytes)

  defp release_tag(:borrow, allocated, context_bytes, budget),
    do: Budget.refund(budget, allocated + context_bytes)

  defp next_tag(body, offset, opts, context, budget) do
    project = fn source, attribute, name_span, budget ->
      project_attribute(source, attribute, 0, opts, {:tag, name_span}, budget)
    end

    case Markup.next_result(body, offset, Context.foreign?(context), project, budget) do
      {:ok, {start, length, :tag, attributes}, budget} ->
        source = binary_part(body, start, length)
        consumed = start + length

        with {:ok, budget} <- Budget.reserve(budget, Budget.cost(:tag, 2)),
             {:ok, tag, budget} <- tag(source, start, opts, attributes, budget),
             {:ok, active, budget} <- active_projection(tag, opts, budget) do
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
              if(active, do: Map.put(facts, :active_attributes, active), else: facts)
            )

          next_context = Context.advance(tag, namespace, context)
          tag = Map.delete(tag, :context_attributes)

          with {:ok, budget} <- Budget.release(budget, Budget.cost(:tag, 2)),
               do: {:ok, {tag, consumed + skip, next_context}, budget}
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
    length = if value_span, do: elem(value_span, 1), else: 0

    with {:ok, name, budget} <- downcase_result(source, name_span, budget),
         {:ok, budget} <- Budget.charge(budget, Budget.cost(:binary) + min(length, 64)) do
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

  defp downcase_result(source, {_start, length} = span, budget) do
    reservation = Budget.cost(:binary) + length * 33

    with {:ok, budget} <- Budget.reserve(budget, reservation) do
      result = source |> slice(span) |> String.downcase(:ascii)

      with {:ok, budget} <-
             Budget.settle(budget, reservation, Budget.cost(:binary) + byte_size(result)),
           do: {:ok, result, budget}
    end
  end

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
             {:ok, parts, segments, budget} <- decode_references(value, at, 0, 0, [], [], budget) do
          if segments == [] do
            with {:ok, budget} <- Budget.release(budget, capacity),
                 do: {:ok, {value, nil}, budget}
          else
            decoded = IO.iodata_to_binary(parts)

            with {:ok, budget} <-
                   Budget.settle(budget, capacity, Budget.cost(:binary) + byte_size(decoded)),
                 do: {:ok, {decoded, segments}, budget}
          end
        end
    end
  end

  defp decode_references(value, nil, literal_at, decoded_at, parts, segments, budget) do
    if segments == [] do
      {:ok, parts, [], budget}
    else
      length = byte_size(value) - literal_at

      with {:ok, budget} <- Budget.charge(budget, Budget.cost(:segment)) do
        segments = [{decoded_at, length, literal_at, length} | segments]
        {:ok, [parts | binary_part(value, literal_at, length)], Enum.reverse(segments), budget}
      end
    end
  end

  defp decode_references(value, at, literal_at, decoded_at, parts, segments, budget) do
    case CharacterReferences.attribute_reference(value, at) do
      nil ->
        next = next_reference(value, at + 1)
        decode_references(value, next, literal_at, decoded_at, parts, segments, budget)

      {replacement, length} ->
        with {:ok, budget} <- Budget.charge(budget, Budget.cost(:segment, 2)) do
          literal = at - literal_at
          reference_at = decoded_at + literal
          finish = at + length

          segments = [
            {reference_at, byte_size(replacement), at, length},
            {decoded_at, literal, literal_at, literal} | segments
          ]

          parts = [parts, binary_part(value, literal_at, literal) | replacement]

          decode_references(
            value,
            next_reference(value, finish),
            finish,
            reference_at + byte_size(replacement),
            parts,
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

  # Analysis keeps the active `{name, decoded}` projection on each tag, so
  # reference policy reads it without recomputing.
  defp active_projection(tag, opts, budget) do
    cond do
      not Keyword.get(opts, :active_attributes, false) ->
        {:ok, nil, budget}

      tag.closing? ->
        {:ok, [], budget}

      true ->
        with {:ok, budget} <- Budget.charge(budget, projection_cost(tag.attributes)),
             do: {:ok, attribute_projection(tag.attributes, :html), budget}
    end
  end

  @doc false
  def projection_cost(attributes), do: Budget.cost(:list_cell, 3 * length(attributes))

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

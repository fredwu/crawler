defmodule Crawler.HTMLSpans.Util do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans.CharacterReferences
  alias Crawler.HTMLSpans.Markup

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
  @reference_tags Map.new(
                    ~w(a area iframe embed object meta script link img image source table thead
                       tbody tfoot tr td th body video audio track input style base use feimage
                       lineargradient radialgradient pattern filter),
                    &{&1, true}
                  )
  @value_attributes Map.new(
                      ~w(href xlink:href src srcset imagesrcset content data poster background
                         style srcdoc fill stroke filter clip-path mask marker marker-start
                         marker-mid marker-end cursor),
                      &{&1, true}
                    )

  # A decoded part of a value, with its cells.
  @segment_words 9
  # A kept tag with its span and its cell, and a kept attribute with its spans, its
  # value, and its cells.
  @reference_words 18
  @kept_attribute_words 18

  @tag_name_stop ~c" \t\n\f\r/>"

  def intern(name), do: Map.get(@names, name, name)

  def policy_attribute?(name), do: is_map_key(@attribute_names, name)

  def reference_tag?(name, attributes) do
    (byte_size(name) <= 14 and is_map_key(@reference_tags, downcase_ascii(name))) or
      Enum.any?(attributes, &is_map_key(@value_attributes, &1.name))
  end

  def reference_attribute_name?(name), do: is_map_key(@attribute_names, name)

  def reference_attributes(%{closing?: true}), do: nil
  def reference_attributes(%{in_template?: true}), do: nil

  def reference_attributes(%{name: name, attributes: attributes}) do
    if is_map_key(@reference_tags, name) or
         Enum.any?(attributes, &is_map_key(@value_attributes, &1.name)),
       do: Enum.filter(attributes, &is_map_key(@attribute_names, &1.name))
  end

  def reference_tag_at(body, {start, length} = span, facts) do
    ends_slash? =
      length >= 2 and :binary.at(body, start + length - 2) == ?/ and
        :binary.at(body, start + length - 1) == ?>

    project = fn source, attribute ->
      project_reference_attribute(source, attribute, ends_slash?)
    end

    {raw_attrs, _closing?, name_span} = Markup.tag_info_fast(body, start, project)
    name = fast_downcase(body, name_span)
    {attributes, terminal_slash?} = finalize_reference_attributes(raw_attrs, name, [], false)

    %{
      name: name,
      closing?: false,
      span: span,
      self_closing?: ends_slash? and not terminal_slash?,
      attributes: attributes,
      content_span: facts.content_span,
      namespace: facts.namespace,
      in_template?: false,
      in_shadow_root?: facts.in_shadow_root?
    }
  end

  # All attributes are read again. A copied name or a decoded value grows by
  # doubling, and the block that it leaves can still be there.
  def read_scratch(%{attributes: all, name: name} = tag, attributes) do
    {name_words, name_bytes} = copied_name(tag)
    words = Markup.words(length(all)) + @kept_attribute_words * length(attributes) + name_words

    Enum.reduce(all, Budget.heap(words) + 3 * name_bytes + 2 * byte_size(name), fn
      %{segments: nil}, bytes ->
        bytes

      attr, bytes ->
        bytes + 3 * byte_size(attr.value) + Budget.heap(@segment_words * length(attr.segments))
    end)
  end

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

  def tag(source, start, opts, attributes, budget) do
    closing? = byte_size(source) >= 2 and :binary.at(source, 1) == ?/
    name_start = if closing?, do: 2, else: 1
    name_length = tag_name_end(source, name_start, byte_size(source)) - name_start
    tag(source, start, opts, attributes, {closing?, name_length}, budget)
  end

  def tag(source, start, opts, attributes, {closing?, name_length}, budget) do
    name_start = if closing?, do: 2, else: 1

    with {:ok, name, budget} <- downcase_result(source, {name_start, name_length}, budget) do
      {:ok,
       %{
         name: name,
         closing?: closing?,
         source: source,
         span: {start, byte_size(source)},
         self_closing?:
           String.ends_with?(source, "/>") and
             not Enum.any?(attributes, & &1.terminal_slash?),
         attributes: if(Keyword.get(opts, :attributes, true), do: attributes, else: []),
         context_attributes: attributes,
         content_span: nil,
         namespace: nil,
         in_template?: false,
         in_shadow_root?: false
       }, budget}
    end
  end

  def project_attribute(
        source,
        %{span: span, name_span: name_span, value_span: value_span},
        offset,
        opts,
        mode,
        budget
      ) do
    with {:ok, name, budget} <- downcase_result(source, name_span, budget),
         {:ok, budget} <- Budget.charge(budget, Budget.cost(:binary)),
         value = if(value_span, do: slice(source, value_span), else: ""),
         decode? = decode_attribute?(source, name, value, opts, mode),
         {:ok, {decoded, segments}, budget} <- attribute_decode(value, decode?, budget) do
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

  def copied_name(%{name: name, source: source, closing?: closing?}) do
    size = byte_size(name)
    start = if closing?, do: 2, else: 1

    if is_map_key(@names, name) or binary_part(source, start, size) == name,
      do: {0, 0},
      else: {Budget.binary_words(size), Budget.binary_bytes(size)}
  end

  def decode_result(value, budget) do
    case :binary.match(value, "&") do
      :nomatch ->
        {:ok, {value, nil}, budget}

      {at, 1} ->
        decode_with_capacity(value, at, budget)
    end
  end

  def slice(body, {start, length}), do: binary_part(body, start, length)

  def lowercase_ascii?(<<>>), do: true
  def lowercase_ascii?(<<char, _rest::binary>>) when char in ?A..?Z, do: false
  def lowercase_ascii?(<<_char, rest::binary>>), do: lowercase_ascii?(rest)

  def kept_tag(tag, attributes) do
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

  defp project_reference_attribute(
         source,
         %{span: span, name_span: name_span, value_span: value_span},
         ends_slash?
       ) do
    name = fast_downcase(source, name_span)

    if is_map_key(@attribute_names, name) do
      value = if value_span, do: slice(source, value_span), else: ""
      {:ok, {decoded, segments}, _budget} = decode_result(value, Budget.unlimited())
      slash? = ends_slash? and terminal_slash?(source, value_span, value, {:tag, name_span})
      {:attr, name, decoded, segments, span, value_span, slash?}
    else
      if ends_slash? and non_policy_terminal_slash?(source, value_span),
        do: :terminal_slash,
        else: :skip
    end
  end

  defp non_policy_terminal_slash?(source, {start, length}) when length > 0 do
    finish = start + length

    finish < byte_size(source) and :binary.at(source, finish) == ?> and
      :binary.at(source, finish - 1) == ?/ and :binary.at(source, start - 1) not in [?", ?']
  end

  defp non_policy_terminal_slash?(_source, _value_span), do: false

  defp finalize_reference_attributes([], _tag_name, acc, slash?),
    do: {Enum.reverse(acc), slash?}

  defp finalize_reference_attributes([:terminal_slash | rest], tag_name, acc, _slash?),
    do: finalize_reference_attributes(rest, tag_name, acc, true)

  defp finalize_reference_attributes(
         [{:attr, name, decoded, segments, span, value_span, attr_slash?} | rest],
         tag_name,
         acc,
         slash?
       ) do
    attr = %{
      name: name,
      decoded: decoded,
      segments: segments,
      span: if(name == "integrity" or tag_name == "base", do: span),
      value_span: value_span
    }

    finalize_reference_attributes(rest, tag_name, [attr | acc], slash? or attr_slash?)
  end

  defp decode_attribute?(source, name, value, opts, {:tag, name_span}) do
    Keyword.get(opts, :attributes, true) or
      (name == "encoding" and annotation_xml?(source, name_span) and String.valid?(value))
  end

  defp decode_attribute?(_source, _name, _value, opts, :attributes),
    do: Keyword.get(opts, :decode, true)

  defp decode_with_capacity(value, at, budget) do
    capacity = Budget.cost(:binary) + CharacterReferences.decoded_capacity(byte_size(value))

    with {:ok, budget} <- Budget.reserve(budget, capacity),
         {:ok, decoded, segments, budget} <-
           decode_references(value, at, 0, 0, <<>>, [], budget) do
      settle_decoded(value, decoded, segments, capacity, budget)
    end
  end

  defp settle_decoded(value, _decoded, [], capacity, budget) do
    with {:ok, budget} <- Budget.release(budget, capacity),
         do: {:ok, {value, nil}, budget}
  end

  defp settle_decoded(_value, decoded, segments, capacity, budget) do
    decoded = :binary.copy(decoded)

    with {:ok, budget} <-
           Budget.settle(budget, capacity, Budget.cost(:binary) + byte_size(decoded)),
         do: {:ok, {decoded, segments}, budget}
  end

  defp tag_name_end(_source, offset, size) when offset >= size, do: offset

  defp tag_name_end(source, offset, size) do
    if :binary.at(source, offset) in @tag_name_stop,
      do: offset,
      else: tag_name_end(source, offset + 1, size)
  end

  # A decoded value is a new binary.
  defp attribute_words(%{segments: nil}), do: @kept_attribute_words

  defp attribute_words(attr) do
    @kept_attribute_words + @segment_words * length(attr.segments) +
      Budget.binary_words(byte_size(attr.decoded))
  end

  defp attribute_bytes(%{segments: nil}), do: 0
  defp attribute_bytes(attr), do: Budget.binary_bytes(byte_size(attr.decoded))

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

  defp fast_downcase(source, span) do
    name = slice(source, span)

    case Map.fetch(@names, name) do
      {:ok, interned} -> interned
      :error -> downcase_unknown(name)
    end
  end

  defp downcase_unknown(name) do
    if lowercase_ascii?(name) do
      name
    else
      lowered = for <<byte <- name>>, into: <<>>, do: <<lower(byte)>>
      Map.get(@names, lowered) || :binary.copy(lowered)
    end
  end

  defp downcase_ascii(name) do
    if lowercase_ascii?(name),
      do: name,
      else: for(<<byte <- name>>, into: <<>>, do: <<lower(byte)>>)
  end

  # A name that is already lower case is a part of the source. Another one grows
  # by doubling, and the block that it leaves can still be there.
  defp downcase_result(source, span, budget) do
    name = slice(source, span)

    case Map.fetch(@names, name) do
      {:ok, interned} -> {:ok, interned, budget}
      :error -> downcase_uninterned(name, budget)
    end
  end

  defp downcase_uninterned(name, budget) do
    if lowercase_ascii?(name) do
      {:ok, name, budget}
    else
      with {:ok, budget} <- Budget.charge(budget, 3 * byte_size(name) + 256) do
        lowered = lower_ascii_binary(name)
        {:ok, Map.get(@names, lowered) || :binary.copy(lowered), budget}
      end
    end
  end

  defp lower_ascii_binary(name), do: for(<<byte <- name>>, into: <<>>, do: <<lower(byte)>>)

  defp lower(byte) when byte in ?A..?Z, do: byte + 32
  defp lower(byte), do: byte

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
        decode_matched_reference(
          value,
          at,
          replacement,
          length,
          literal_at,
          decoded_at,
          decoded,
          segments,
          budget
        )
    end
  end

  defp decode_matched_reference(
         value,
         at,
         replacement,
         length,
         literal_at,
         decoded_at,
         decoded,
         segments,
         budget
       ) do
    with {:ok, budget} <- Budget.grow(budget, 2 * @segment_words) do
      literal = at - literal_at
      reference_at = decoded_at + literal
      finish = at + length

      segments = [
        {reference_at, byte_size(replacement), at, length},
        {decoded_at, literal, literal_at, literal} | segments
      ]

      decoded =
        <<decoded::binary, binary_part(value, literal_at, literal)::binary, replacement::binary>>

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

  defp next_reference(value, offset) do
    case :binary.match(value, "&", scope: {offset, byte_size(value) - offset}) do
      {at, 1} -> at
      :nomatch -> nil
    end
  end

  defp shift({start, length}, offset), do: {start + offset, length}
end

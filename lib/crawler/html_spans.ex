defmodule Crawler.HTMLSpans do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans.Context
  alias Crawler.HTMLSpans.Markup
  alias Crawler.HTMLSpans.ScriptData
  alias Crawler.HTMLSpans.Tags
  alias Crawler.HTMLSpans.Util

  @text_elements ~w(script style textarea title xmp iframe noembed noframes plaintext)
  @end_tag_stop ~c"\t\n\f\r />"

  def tags(body, opts \\ []), do: collect(body, 0, [], opts, Context.new())

  def tags_result(body, opts, budget),
    do: collect_result(body, 0, [], opts, Context.new(), budget)

  @doc """
  Returns the tags that reference policy reads, in source order.

  Closing tags, tags in a template, and tags that carry no reference are left
  out, and each tag has only the attributes that policy reads. Every tag and
  attribute still counts as a fact.
  """
  def reference_tags_result(body, budget) do
    keep = fn tag, tags, budget ->
      case Util.reference_attributes(tag) do
        nil ->
          {:cont, tags, budget}

        attributes ->
          with {:ok, budget} <- Budget.grow(budget, 0, Tags.record_bytes()) do
            tags = %{
              tags
              | index: Tags.put(tags.index, tag),
                policy: max(tags.policy, policy_scratch(attributes)),
                read: max(tags.read, Util.read_scratch(tag, attributes))
            }

            {:cont, tags, budget}
          end
      end
    end

    with {:ok, tags, budget} <- reduce_tags_result(body, [], budget, %Tags{}, keep),
         do: {:ok, %{tags | index: :binary.copy(tags.index)}, budget}
  end

  @doc "Reads one tag of `reference_tags_result/2` again."
  defdelegate reference_tag_at(body, span, facts), to: Util

  @doc "The heap words, and the bytes beside the heap, of a tag that is read again."
  defdelegate reference_tag_size(tag), to: Util

  @doc false
  defdelegate reference_attributes(tag), to: Util

  @doc false
  defdelegate read_scratch(tag, attributes), to: Util

  @doc false
  defdelegate kept_tag(tag, attributes), to: Util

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
    reduce_tags(body, 0, opts, Context.new(), budget, acc, fun, :borrow, {0, 0})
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
  defp hold_context(budget, held, held), do: {:ok, budget}

  defp hold_context(budget, {words, bytes}, {held_words, held_bytes}) do
    {words, bytes} = {words - held_words, bytes - held_bytes}

    with {:ok, budget} <- grow_context(budget, words, bytes),
         do: release_context(budget, {max(-words, 0), max(-bytes, 0)})
  end

  defp grow_context(budget, words, bytes) when words > 0 or bytes > 0,
    do: Budget.grow(budget, max(words, 0), max(bytes, 0))

  defp grow_context(budget, _words, _bytes), do: {:ok, budget}

  defp release_context(budget, {0, 0}), do: {:ok, budget}

  defp release_context(budget, {words, bytes}),
    do: Budget.shrink(budget, {Budget.heap(words) + bytes, words})

  defp release_tag(:retain, _allocated, held, budget), do: release_context(budget, held)

  defp release_tag(:borrow, {0, 0}, held, budget), do: release_context(budget, held)

  defp release_tag(:borrow, allocated, held, budget) do
    with {:ok, budget} <- Budget.shrink(budget, allocated),
         do: release_context(budget, held)
  end

  defp next_tag(body, offset, opts, context, budget) do
    project = fn source, attribute, name_span, budget ->
      Util.project_attribute(source, attribute, 0, opts, {:tag, name_span}, budget)
    end

    case Markup.next_result(body, offset, Context.foreign?(context), project, budget) do
      {:ok, {start, length, :tag, attributes, closing?, {_name_start, name_length}}, budget} ->
        source = binary_part(body, start, length)
        consumed = start + length

        with {:ok, tag, budget} <-
               Util.tag(source, start, opts, attributes, {closing?, name_length}, budget) do
          {skip, tag, next_context} =
            if tag.closing? do
              {namespace, next_context} = Context.close(tag.name, context)

              tag = %{
                tag
                | content_span: nil,
                  namespace: namespace,
                  in_template?: Context.in_template?(context),
                  in_shadow_root?: Context.in_shadow_root?(context)
              }

              {0, tag, next_context}
            else
              namespace = Context.namespace(tag, context)
              {content, skip} = open_content_span(body, tag, consumed, namespace)

              tag = %{
                tag
                | content_span: content,
                  namespace: namespace,
                  in_template?: Context.in_template?(context),
                  in_shadow_root?: Context.in_shadow_root?(context)
              }

              {skip, tag, Context.advance(tag, namespace, context)}
            end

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

  defp open_content_span(body, %{closing?: false, name: name}, offset, :html)
       when name in @text_elements do
    {length, consumed} = raw_end(remaining(body, offset), name)
    {{offset, length}, consumed}
  end

  defp open_content_span(
         body,
         %{closing?: false, self_closing?: false, name: name},
         offset,
         :svg
       )
       when name in ["script", "style"] do
    {length, consumed} = raw_end(remaining(body, offset), name)
    {{offset, length}, consumed}
  end

  defp open_content_span(_body, _tag, _offset, _namespace), do: {nil, 0}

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
      Util.project_attribute(body, attribute, offset, opts, :attributes, budget)
    end

    Markup.attributes_result(source, project, budget)
  end

  @doc """
  The heap words, and the bytes beside the heap, of the name of a read tag that is
  neither a part of the source nor one that policy reads.
  """
  defdelegate copied_name(tag), to: Util

  @doc """
  Decodes the HTML character references of an attribute value.

  Returns `{decoded, segments}`. Each segment is `{decoded_at, decoded_length,
  source_at, source_length}`, relative to the value. Segments are `nil` when
  no reference was decoded, so the decoded value is the value itself.
  """
  defdelegate decode_result(value, budget), to: Util

  @doc """
  The `{name, decoded}` pairs of a tag that reference policy reads. A tag of a
  response header keeps them.
  """
  def policy_attributes(%{active_attributes: attributes}), do: attributes

  def policy_attributes(%{attributes: attributes, namespace_uri: _uri}),
    do: attribute_projection(attributes, :xml)

  def policy_attributes(%{attributes: attributes}), do: attribute_projection(attributes, :html)

  @doc "The one copy of a name that reference policy reads, or the name."
  defdelegate intern(name), to: Util

  @doc "Whether reference policy reads the attribute."
  defdelegate policy_attribute?(name), to: Util

  @doc "Whether a tag can carry a reference, or policy or callbacks read it."
  defdelegate reference_tag?(name, attributes), to: Util

  @doc "Projects the active attributes to `{name, decoded}` pairs."
  def attribute_projection([], :html), do: []
  def attribute_projection([attr], :html), do: [{attr.name, attr.decoded}]

  def attribute_projection([first, second], :html) do
    if first.name == second.name,
      do: [{first.name, first.decoded}],
      else: [{first.name, first.decoded}, {second.name, second.decoded}]
  end

  def attribute_projection(attributes, :html),
    do: attributes |> Enum.uniq_by(& &1.name) |> Enum.map(&{&1.name, &1.decoded})

  def attribute_projection(attributes, :xml) do
    for attr <- attributes, name = active_attribute_name(attr, :xml), do: {name, attr.decoded}
  end

  @doc false
  def active_attribute_name(attr, :html), do: attr.name

  def active_attribute_name(attr, :xml) do
    cond do
      Map.get(attr, :namespace_uri) == nil and Util.lowercase_ascii?(attr.name) ->
        attr.name

      Map.get(attr, :namespace_uri) == "http://www.w3.org/1999/xlink" and attr.name == "href" ->
        "xlink:href"

      true ->
        nil
    end
  end

  @doc false
  def active_attributes(tag, kind \\ nil) do
    if active_attribute_mode(tag, kind) == :html do
      unique_html_attributes(tag.attributes)
    else
      Enum.flat_map(tag.attributes, &active_xml_attribute/1)
    end
  end

  defp unique_html_attributes([]), do: []
  defp unique_html_attributes([_attr] = attrs), do: attrs

  defp unique_html_attributes([first, second] = attrs),
    do: if(first.name == second.name, do: [first], else: attrs)

  defp unique_html_attributes(attrs), do: Enum.uniq_by(attrs, & &1.name)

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

  defdelegate slice(body, span), to: Util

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

  defp remaining(body, start), do: binary_part(body, start, byte_size(body) - start)
end

defmodule Crawler.HTMLSpans.Markup do
  @moduledoc false

  @space ~c" \t\n\f\r"
  @tag_name_stop @space ++ ~c"/>"
  @name_stop @space ++ ~c"/=>"
  @separator @space ++ ~c"/"
  @unquoted_stop @space ++ ~c">"

  alias Crawler.Analysis.Budget

  # A tag record with its span, its name, and its keys. An attribute record with
  # its spans, its name, its value, its projection, and the cells of their lists.
  @tag_words 40
  @attribute_words 40

  @doc "The heap words of a tag that is read, with this number of attributes."
  def words(attributes), do: @tag_words + @attribute_words * attributes

  def next_result(body, offset, foreign?, project, budget) do
    case next_opening(body, offset, byte_size(body)) do
      nil -> {:ok, nil, budget}
      start -> markup_finish(body, start, foreign?, project, budget)
    end
  end

  def finish(body, start) do
    {:ok, {finish, complete?, _attributes, _closing?, _name_span}, _budget} =
      read_result(body, start, :discard, Budget.unlimited())

    {finish, complete?}
  end

  @doc "The attributes of the tag that starts here."
  def tag_result(body, start, project, budget) do
    with {:ok, {_finish, _complete?, attributes, _closing?, _name_span}, budget} <-
           read_result(body, start, project, budget),
         do: {:ok, attributes, budget}
  end

  @doc "The attributes, closing flag, and name span of the tag that starts here."
  def tag_info_result(body, start, project, budget) do
    with {:ok, {_finish, _complete?, attributes, closing?, name_span}, budget} <-
           read_result(body, start, project, budget),
         do: {:ok, {attributes, closing?, name_span}, budget}
  end

  @doc "Fast unbudgeted variant of `tag_info_result/4` for already-budgeted tag replays."
  def tag_info_fast(body, start, project) do
    closing? = starts_with?(body, start, "</")
    after_opening = if closing?, do: start + 2, else: start + 1
    size = byte_size(body)
    offset = take_tag_name(body, after_opening, size)
    name_span = {after_opening, offset - after_opening}
    attributes = read_attributes_fast(body, size, offset, [], project)
    {attributes, closing?, name_span}
  end

  @doc """
  Fast raw `value_span` lookup for the `target_index`-th active HTML attribute
  matching `keep_name?` starting at `start`, skipping entity decoding and
  stopping as soon as reached.
  """
  def attribute_value_span_fast(body, start, target_index, keep_name?) do
    size = byte_size(body)
    after_opening = if starts_with?(body, start, "</"), do: start + 2, else: start + 1
    offset = take_tag_name(body, after_opening, size)
    scan_attribute_value_span(body, size, offset, target_index, keep_name?, 0, %{})
  end

  defp scan_attribute_value_span(body, size, offset, target_index, keep_name?, active, seen) do
    start = skip_separators(body, offset, size)

    if start >= size or :binary.at(body, start) == ?> do
      nil
    else
      {%{name_span: {ns, nl}, value_span: value_span}, finish} =
        read_attribute(body, offset, start)

      name = String.downcase(binary_part(body, ns, nl), :ascii)

      cond do
        not keep_name?.(name) or is_map_key(seen, name) ->
          scan_attribute_value_span(body, size, finish, target_index, keep_name?, active, seen)

        active == target_index ->
          value_span

        true ->
          scan_attribute_value_span(
            body,
            size,
            finish,
            target_index,
            keep_name?,
            active + 1,
            Map.put(seen, name, true)
          )
      end
    end
  end

  def attributes_result(source, project, budget) do
    with {:ok, {_finish, _complete?, attributes, _closing?, _name_span}, budget} <-
           read_result(source, 0, project, budget),
         do: {:ok, attributes, budget}
  end

  defp next_opening(body, offset, size) when offset < size do
    case :binary.match(body, "<", scope: {offset, size - offset}) do
      {at, 1} ->
        if opening_at?(body, at, size), do: at, else: next_opening(body, at + 1, size)

      :nomatch ->
        nil
    end
  end

  defp next_opening(_body, _offset, _size), do: nil

  defp opening_at?(body, at, size) when at + 1 < size do
    byte = :binary.at(body, at + 1)

    cond do
      byte in ?A..?Z or byte in ?a..?z or byte in [?!, ??] ->
        true

      byte == ?/ and at + 2 < size ->
        next = :binary.at(body, at + 2)
        next in ?A..?Z or next in ?a..?z

      true ->
        false
    end
  end

  defp opening_at?(_body, _at, _size), do: false

  defp read_result(body, start, project, budget) do
    closing? = starts_with?(body, start, "</")
    after_opening = if closing?, do: start + 2, else: start + 1
    size = byte_size(body)
    offset = take_tag_name(body, after_opening, size)
    name_span = {after_opening, offset - after_opening}
    read_attributes(body, size, offset, [], project, name_span, closing?, budget)
  end

  defp markup_finish(body, start, foreign?, project, budget) do
    cond do
      starts_with?(body, start, "<!--") ->
        {:ok, {start, comment_finish(body, start + 4) - start, :comment, []}, budget}

      foreign? and starts_with?(body, start, "<![CDATA[") ->
        {:ok, {start, terminated(body, start + 9, "]]>") - start, :cdata, []}, budget}

      starts_with?(body, start, "<!") or starts_with?(body, start, "<?") ->
        {:ok, {start, terminated(body, start + 2, ">") - start, :declaration, []}, budget}

      true ->
        read_tag_finish(body, start, project, budget)
    end
  end

  defp read_tag_finish(body, start, project, budget) do
    with {:ok, budget} <- Budget.grow(budget, @tag_words, 0, facts: 1),
         {:ok, {finish, complete?, attributes, closing?, name_span}, budget} <-
           read_result(body, start, project, budget) do
      result =
        if complete?,
          do: {start, finish - start, :tag, attributes, closing?, name_span}

      {:ok, result, budget}
    end
  end

  defp comment_finish(body, offset) do
    cond do
      starts_with?(body, offset, ">") -> offset + 1
      starts_with?(body, offset, "->") -> offset + 2
      true -> terminated(body, offset, ["-->", "--!>"])
    end
  end

  defp read_attributes(body, size, offset, acc, project, name_span, closing?, budget) do
    start = skip_separators(body, offset, size)

    cond do
      start >= size ->
        finish_attributes(start, false, acc, closing?, name_span, budget)

      :binary.at(body, start) == ?> ->
        finish_attributes(start + 1, true, acc, closing?, name_span, budget)

      project == :discard ->
        {_attribute, finish} = read_attribute(body, offset, start)
        read_attributes(body, size, finish, acc, project, name_span, closing?, budget)

      true ->
        read_projected_attribute(
          body,
          size,
          offset,
          start,
          acc,
          project,
          name_span,
          closing?,
          budget
        )
    end
  end

  defp read_projected_attribute(
         body,
         size,
         offset,
         start,
         acc,
         project,
         name_span,
         closing?,
         budget
       ) do
    with {:ok, budget} <- Budget.grow(budget, @attribute_words, 0, facts: 1),
         {attribute, finish} = read_attribute(body, offset, start),
         {:ok, attribute, budget} <- project.(body, attribute, name_span, budget) do
      acc = if attribute == :skip, do: acc, else: [attribute | acc]
      read_attributes(body, size, finish, acc, project, name_span, closing?, budget)
    end
  end

  defp finish_attributes(finish, complete?, acc, closing?, name_span, budget),
    do: {:ok, {finish, complete?, Enum.reverse(acc), closing?, name_span}, budget}

  defp read_attributes_fast(body, size, offset, acc, project) do
    start = skip_separators(body, offset, size)

    cond do
      start >= size or :binary.at(body, start) == ?> ->
        Enum.reverse(acc)

      true ->
        {attribute, finish} = read_attribute(body, offset, start)
        acc = append_fast_attribute(project.(body, attribute), acc)
        read_attributes_fast(body, size, finish, acc, project)
    end
  end

  defp append_fast_attribute(:skip, acc), do: acc
  defp append_fast_attribute(attribute, acc), do: [attribute | acc]

  defp read_attribute(body, offset, start) do
    size = byte_size(body)
    name_end = take_name(body, start + 1, size)
    after_name = skip_space(body, name_end, size)
    {value_span, finish} = attribute_value(body, after_name, size)
    finish = if is_nil(value_span), do: name_end, else: finish

    {%{
       span: {offset, finish - offset},
       name_span: {start, name_end - start},
       value_span: value_span
     }, finish}
  end

  defp attribute_value(body, offset, size) do
    if offset < size and :binary.at(body, offset) == ?= do
      start = skip_space(body, offset + 1, size)
      read_value(body, start, size)
    else
      {nil, offset}
    end
  end

  defp read_value(_body, start, size) when start >= size, do: {{start, 0}, start}

  defp read_value(body, start, size) do
    case :binary.at(body, start) do
      quote when quote in [?", ?'] ->
        value_start = start + 1
        value_end = quoted_end(body, value_start, size, quote)
        finish = if value_end < size, do: value_end + 1, else: value_end
        {{value_start, value_end - value_start}, finish}

      _byte ->
        finish = unquoted_end(body, start, size)
        {{start, finish - start}, finish}
    end
  end

  defp take_tag_name(_body, offset, size) when offset >= size, do: offset

  defp take_tag_name(body, offset, _size) do
    <<_::binary-size(offset), rest::binary>> = body
    scan_tag_name(rest, offset)
  end

  defp scan_tag_name(<<byte, rest::binary>>, offset) when byte not in @tag_name_stop,
    do: scan_tag_name(rest, offset + 1)

  defp scan_tag_name(_rest, offset), do: offset

  defp take_name(_body, offset, size) when offset >= size, do: offset

  defp take_name(body, offset, _size) do
    <<_::binary-size(offset), rest::binary>> = body
    scan_name(rest, offset)
  end

  defp scan_name(<<byte, rest::binary>>, offset) when byte not in @name_stop,
    do: scan_name(rest, offset + 1)

  defp scan_name(_rest, offset), do: offset

  defp skip_separators(_body, offset, size) when offset >= size, do: offset

  defp skip_separators(body, offset, _size) do
    <<_::binary-size(offset), rest::binary>> = body
    scan_separators(rest, offset)
  end

  defp scan_separators(<<byte, rest::binary>>, offset) when byte in @separator,
    do: scan_separators(rest, offset + 1)

  defp scan_separators(_rest, offset), do: offset

  defp skip_space(_body, offset, size) when offset >= size, do: offset

  defp skip_space(body, offset, _size) do
    <<_::binary-size(offset), rest::binary>> = body
    scan_space(rest, offset)
  end

  defp scan_space(<<byte, rest::binary>>, offset) when byte in @space,
    do: scan_space(rest, offset + 1)

  defp scan_space(_rest, offset), do: offset

  defp unquoted_end(_body, offset, size) when offset >= size, do: offset

  defp unquoted_end(body, offset, _size) do
    <<_::binary-size(offset), rest::binary>> = body
    scan_unquoted(rest, offset)
  end

  defp scan_unquoted(<<byte, rest::binary>>, offset) when byte not in @unquoted_stop,
    do: scan_unquoted(rest, offset + 1)

  defp scan_unquoted(_rest, offset), do: offset

  defp quoted_end(body, offset, size, quote) do
    case :binary.match(body, <<quote>>, scope: {offset, size - offset}) do
      {at, 1} -> at
      :nomatch -> size
    end
  end

  defp terminated(body, offset, terminator) do
    size = byte_size(body)

    case :binary.match(body, terminator, scope: {offset, size - offset}) do
      {at, length} -> at + length
      :nomatch -> size
    end
  end

  defp starts_with?(body, start, prefix) do
    length = byte_size(prefix)
    start + length <= byte_size(body) and binary_part(body, start, length) == prefix
  end
end

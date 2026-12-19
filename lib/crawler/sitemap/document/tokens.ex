defmodule Crawler.Sitemap.Document.Tokens do
  @moduledoc false

  alias Crawler.Sitemap.Document.Entities
  alias Crawler.Sitemap.Document.State

  @deadline_chunk_bytes 64

  def window(body, state),
    do: binary_part(body, 0, min(byte_size(body), state.limits.max_control_token_bytes + 2))

  def ensure_window!(body, win, tail, state) do
    consumed = byte_size(win) - byte_size(tail)
    State.bound!(consumed, state.limits.max_control_token_bytes, :max_control_token_bytes)

    if tail == "" and byte_size(body) > byte_size(win),
      do: throw({:document_error, {:limit, :max_control_token_bytes}})
  end

  def marker_size(body, marker, state) do
    max_token = state.limits.max_control_token_bytes
    limit = min(byte_size(body), max_token + 2)

    size =
      case :binary.match(body, marker, scope: {0, limit}) do
        {at, n} -> at + n
        :nomatch -> limit
      end

    State.bound!(size, max_token, :max_control_token_bytes)
    size
  end

  def declaration_size(body, state) do
    max_token = state.limits.max_control_token_bytes
    limit = min(byte_size(body), max_token + 1)
    scan_declaration(body, 0, limit, 0, max_token)
  end

  def tag(body, offset, state) do
    size = tag_size(body, state.limits.max_control_token_bytes)
    {state, workspace} = State.reserve_workspace(state, size)
    candidate = binary_part(body, 0, size)
    inner = strip_tag_open(candidate)
    {name, name_rest} = take_name(inner)
    {attrs, self_closing?} = parse_tag_tail(candidate, name_rest, size, offset, state)
    {size, name, attrs, self_closing?, state, workspace}
  end

  def count_tag_attributes(tag_bin, state) do
    inner = strip_tag_open(tag_bin)
    {_name, name_rest} = take_name(inner)
    count_attributes_tail(name_rest, 0, state.limits.max_xml_attributes)
  end

  def plain_length(body, max) do
    limit = min(byte_size(body), max + 1)

    case :binary.match(body, "<", scope: {0, limit}) do
      {n, 1} -> n
      :nomatch -> limit
    end
  end

  def scan_plain_length(body, nil) do
    case :binary.match(body, "<") do
      {at, 1} -> at
      :nomatch -> byte_size(body)
    end
  end

  def scan_plain_length(body, deadline) do
    scan_plain_chunk(body, 0, byte_size(body), deadline)
  end

  def name_start?(<<char, _::binary>>)
      when char in ?A..?Z or char in ?a..?z or char in ~c"_:",
      do: true

  def name_start?(_rest), do: false

  def take_name(rest) do
    size = name_size(rest, 0)
    <<name::binary-size(^size), tail::binary>> = rest
    {name, tail}
  end

  def name_size_in_scope(_rest, pos, limit, size) when pos >= limit, do: size

  def name_size_in_scope(rest, pos, limit, size) do
    char = :binary.at(rest, pos)

    if char in ?A..?Z or char in ?a..?z or char in ?0..?9 or char in [?_, ?-, ?:, ?.] do
      name_size_in_scope(rest, pos + 1, limit, size + 1)
    else
      size
    end
  end

  def drop(body, n) do
    <<_::binary-size(^n), rest::binary>> = body
    rest
  end

  defp scan_plain_chunk(_body, pos, total, _deadline) when pos >= total, do: total

  defp scan_plain_chunk(body, pos, total, deadline) do
    if pos > 0, do: State.check_deadline!(deadline)
    len = min(@deadline_chunk_bytes, total - pos)

    case :binary.match(body, "<", scope: {pos, len}) do
      {at, 1} -> at
      :nomatch -> scan_plain_chunk(body, pos + len, total, deadline)
    end
  end

  defp scan_declaration(_body, pos, limit, _brackets, max_token) when pos >= limit do
    State.bound!(limit, max_token, :max_control_token_bytes)
    limit
  end

  defp scan_declaration(body, pos, limit, brackets, max_token) do
    case :binary.match(body, [">", "[", "]", "\"", "'"], scope: {pos, limit - pos}) do
      {at, 1} ->
        handle_declaration_byte(body, at, limit, brackets, max_token)

      :nomatch ->
        State.bound!(limit, max_token, :max_control_token_bytes)
        limit
    end
  end

  defp handle_declaration_byte(body, at, limit, brackets, max_token) do
    case :binary.at(body, at) do
      ?> when brackets == 0 ->
        size = at + 1
        State.bound!(size, max_token, :max_control_token_bytes)
        size

      ?> ->
        scan_declaration(body, at + 1, limit, brackets, max_token)

      ?[ ->
        scan_declaration(body, at + 1, limit, brackets + 1, max_token)

      ?] ->
        scan_declaration(body, at + 1, limit, max(brackets - 1, 0), max_token)

      quote ->
        scan_declaration_quote(body, at + 1, limit, quote, brackets, max_token)
    end
  end

  defp scan_declaration_quote(_body, pos, limit, _quote, _brackets, max_token)
       when pos >= limit do
    State.bound!(limit, max_token, :max_control_token_bytes)
    limit
  end

  defp scan_declaration_quote(body, pos, limit, quote, brackets, max_token) do
    case :binary.match(body, <<quote>>, scope: {pos, limit - pos}) do
      {at, 1} ->
        scan_declaration(body, at + 1, limit, brackets, max_token)

      :nomatch ->
        State.bound!(limit, max_token, :max_control_token_bytes)
        limit
    end
  end

  defp strip_tag_open(<<"</", rest::binary>>), do: skip_space(rest)
  defp strip_tag_open(<<"<", rest::binary>>), do: skip_space(rest)

  defp parse_tag_tail(_candidate, ">", _size, _offset, _state), do: {[], false}
  defp parse_tag_tail(_candidate, "/>", _size, _offset, _state), do: {[], true}

  defp parse_tag_tail(candidate, name_rest, size, offset, state) do
    start = size - byte_size(name_rest)
    attrs = read_attributes(name_rest, offset + start, [], 0, state)
    {attrs, self_closing_tag?(candidate)}
  end

  defp self_closing_tag?(candidate) do
    idx = trim_trailing_space_index(candidate, byte_size(candidate) - 1)
    idx >= 1 and :binary.at(candidate, idx) == ?> and :binary.at(candidate, idx - 1) == ?/
  end

  defp trim_trailing_space_index(_bin, idx) when idx < 0, do: -1

  defp trim_trailing_space_index(bin, idx) do
    if :binary.at(bin, idx) in ~c" \t\r\n",
      do: trim_trailing_space_index(bin, idx - 1),
      else: idx
  end

  defp tag_size(body, max_token) do
    limit = min(byte_size(body), max_token + 1)
    scan_tag_end(body, 0, limit, max_token)
  end

  defp scan_tag_end(_body, pos, limit, max_token) when pos >= limit do
    State.bound!(limit, max_token, :max_control_token_bytes)
    limit
  end

  defp scan_tag_end(body, pos, limit, max_token) do
    case :binary.match(body, [">", "\"", "'"], scope: {pos, limit - pos}) do
      {at, 1} ->
        handle_tag_end_byte(body, at, limit, max_token)

      :nomatch ->
        State.bound!(limit, max_token, :max_control_token_bytes)
        limit
    end
  end

  defp handle_tag_end_byte(body, at, limit, max_token) do
    case :binary.at(body, at) do
      ?> ->
        size = at + 1
        State.bound!(size, max_token, :max_control_token_bytes)
        size

      quote ->
        scan_tag_quote(body, at + 1, limit, quote, max_token)
    end
  end

  defp scan_tag_quote(_body, pos, limit, _quote, max_token) when pos >= limit do
    State.bound!(limit, max_token, :max_control_token_bytes)
    limit
  end

  defp scan_tag_quote(body, pos, limit, quote, max_token) do
    case :binary.match(body, <<quote>>, scope: {pos, limit - pos}) do
      {at, 1} ->
        scan_tag_end(body, at + 1, limit, max_token)

      :nomatch ->
        State.bound!(limit, max_token, :max_control_token_bytes)
        limit
    end
  end

  defp read_attributes(body, offset, acc, count, state) do
    rest = skip_space(body)
    offset = offset + byte_size(body) - byte_size(rest)

    case rest do
      <<>> ->
        Enum.reverse(acc)

      <<byte, _::binary>> when byte in [?>, ?/] ->
        Enum.reverse(acc)

      _ ->
        read_named_attribute(rest, offset, acc, count, state)
    end
  end

  defp read_named_attribute(rest, offset, acc, count, state) do
    {name, tail} = take_name(rest)

    if name == "" do
      read_attributes(drop(rest, 1), offset + 1, acc, count, state)
    else
      State.bound!(count + 1, state.limits.max_xml_attributes, :max_xml_attributes)
      after_name = skip_space(tail)
      read_attribute_value(after_name, name, rest, offset, acc, count, state)
    end
  end

  defp read_attribute_value(<<"=", remaining::binary>>, name, rest, offset, acc, count, state) do
    value_body = skip_space(remaining)
    at = offset + byte_size(rest) - byte_size(value_body)
    {raw, next, quoted?} = attribute_value(value_body)
    span = {at + if(quoted?, do: 1, else: 0), byte_size(raw)}
    value = Entities.decode(raw)
    next_at = offset + byte_size(rest) - byte_size(next)

    read_attributes(
      next,
      next_at,
      [{State.downcase_ascii(name), value, span} | acc],
      count + 1,
      state
    )
  end

  defp read_attribute_value(after_name, name, rest, offset, acc, count, state) do
    next_at = offset + byte_size(rest) - byte_size(after_name)

    read_attributes(
      after_name,
      next_at,
      [{State.downcase_ascii(name), "", nil} | acc],
      count + 1,
      state
    )
  end

  defp count_attributes_tail(">", count, _max_attrs), do: count
  defp count_attributes_tail("/>", count, _max_attrs), do: count

  defp count_attributes_tail(body, count, max_attrs) do
    case skip_space(body) do
      <<>> -> count
      <<byte, _::binary>> when byte in [?>, ?/] -> count
      rest -> count_named_attribute(rest, count, max_attrs)
    end
  end

  defp count_named_attribute(rest, count, max_attrs) do
    {name, tail} = take_name(rest)

    if name == "" do
      count_attributes_tail(drop(rest, 1), count, max_attrs)
    else
      State.bound!(count + 1, max_attrs, :max_xml_attributes)
      next = skip_attribute_value(skip_space(tail))
      count_attributes_tail(next, count + 1, max_attrs)
    end
  end

  defp skip_attribute_value(<<"=", remaining::binary>>) do
    {_raw, next, _quoted?} = attribute_value(skip_space(remaining))
    next
  end

  defp skip_attribute_value(after_name), do: after_name

  defp attribute_value(<<quote, rest::binary>>) when quote in [?", ?'] do
    case :binary.match(rest, <<quote>>) do
      {at, 1} -> {binary_part(rest, 0, at), drop(rest, at + 1), true}
      :nomatch -> {rest, "", true}
    end
  end

  defp attribute_value(body) do
    size = unquoted_size(body, 0)
    {binary_part(body, 0, size), drop(body, size), false}
  end

  defp unquoted_size(<<c, rest::binary>>, n) when c not in ~c" \t\n\r>/",
    do: unquoted_size(rest, n + 1)

  defp unquoted_size(_, n), do: n

  defp skip_space(<<c, rest::binary>>) when c in ~c" \t\r\n", do: skip_space(rest)
  defp skip_space(body), do: body

  defp name_size(<<char, rest::binary>>, size)
       when char in ?A..?Z or char in ?a..?z or char in ?0..?9 or char in [?_, ?-, ?:, ?.],
       do: name_size(rest, size + 1)

  defp name_size(_rest, size), do: size
end

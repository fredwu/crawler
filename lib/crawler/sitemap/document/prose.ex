defmodule Crawler.Sitemap.Document.Prose do
  @moduledoc false

  alias Crawler.Sitemap.Document.Entities
  alias Crawler.Sitemap.Document.State
  alias Crawler.Sitemap.Document.Tokens

  @initial_flags %{no_cdata_close?: false, no_comment_close?: false, no_pi_close?: false}

  def read_text(<<"</", _::binary>> = rest, state, _depth), do: {"", rest, state}
  def read_text(<<>>, state, _depth), do: {"", "", state}

  def read_text(body, state, depth) do
    case body do
      <<"<", _::binary>> ->
        read_text_loop(body, state, depth, [], [], false)

      _ ->
        n = Tokens.scan_plain_length(body, state.deadline)
        rest = Tokens.drop(body, n)
        chunk = binary_part(body, 0, n)
        state = State.token(state, n)
        finish_or_continue_text(rest, chunk, state, depth)
    end
  end

  def skip_prose(body, local, state, base_depth) do
    skip_prose_loop(body, local, 1, state, base_depth, [], @initial_flags)
  end

  defp finish_or_continue_text(<<"</", _::binary>> = rest, chunk, state, _depth) do
    value = chunk |> Entities.decode() |> String.trim()
    {value, rest, state}
  end

  defp finish_or_continue_text(<<>>, chunk, state, _depth) do
    value = chunk |> Entities.decode() |> String.trim()
    {value, "", state}
  end

  defp finish_or_continue_text(rest, chunk, state, depth) do
    read_text_loop(rest, state, depth, [], [{:text, chunk}], false)
  end

  defp read_text_loop(<<"</", _::binary>> = rest, state, _depth, _stack, parts, _no_pi?),
    do: {join_text(parts), rest, state}

  defp read_text_loop(<<>>, state, _depth, _stack, parts, _no_pi?),
    do: {join_text(parts), "", state}

  defp read_text_loop(<<"<?", rest::binary>>, state, depth, stack, parts, true) do
    State.check_periodic_deadline!(state.deadline, state.tokens)
    state = State.token(state, 2)
    read_text_loop(rest, state, depth, stack, [{:text, "<?"} | parts], true)
  end

  defp read_text_loop(<<"<?", rest::binary>>, state, depth, stack, parts, false) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case :binary.match(rest, "?>") do
      {at, 2} ->
        size = 2 + at + 2
        state = State.token(state, size)
        read_text_loop(Tokens.drop(rest, at + 2), state, depth, stack, parts, false)

      :nomatch ->
        state = State.token(state, 2)
        read_text_loop(rest, state, depth, stack, [{:text, "<?"} | parts], true)
    end
  end

  defp read_text_loop(
         <<"<![CDATA[", rest::binary>> = body,
         state,
         depth,
         stack,
         parts,
         no_pi?
       ) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case :binary.match(rest, "]]>") do
      {at, 3} ->
        inner = binary_part(rest, 0, at)
        size = 9 + at + 3
        state = State.token(state, size)
        tail = Tokens.drop(rest, at + 3)
        read_text_loop(tail, state, depth, stack, [{:raw, inner} | parts], no_pi?)

      :nomatch ->
        state = account_unclosed_tail(Tokens.drop(body, 2), State.token(state, 2), depth, stack)
        {join_text([{:raw, rest} | parts]), "", state}
    end
  end

  defp read_text_loop(<<"<!--", rest::binary>> = body, state, depth, stack, parts, no_pi?) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case :binary.match(rest, "-->") do
      {at, 3} ->
        size = 4 + at + 3
        state = State.token(state, size)
        read_text_loop(Tokens.drop(rest, at + 3), state, depth, stack, parts, no_pi?)

      :nomatch ->
        state = account_unclosed_tail(Tokens.drop(body, 2), State.token(state, 2), depth, stack)
        {join_text(parts), "", state}
    end
  end

  defp read_text_loop(<<"<", rest::binary>> = body, state, depth, stack, parts, no_pi?) do
    State.check_periodic_deadline!(state.deadline, state.tokens)
    read_text_tag(body, rest, state, depth, stack, parts, no_pi?)
  end

  defp read_text_loop(body, state, depth, stack, parts, no_pi?) do
    State.check_periodic_deadline!(state.deadline, state.tokens)
    n = Tokens.scan_plain_length(body, state.deadline)
    chunk = binary_part(body, 0, n)
    state = State.token(state, n)
    read_text_loop(Tokens.drop(body, n), state, depth, stack, [{:text, chunk} | parts], no_pi?)
  end

  defp read_text_tag(body, rest, state, depth, stack, parts, no_pi?) do
    case tag_boundary(rest, "") do
      {:tag, name, tail, self_closing?} ->
        size = byte_size(body) - byte_size(tail)
        tag_bin = binary_part(body, 0, size)

        if :binary.match(tag_bin, "</") == :nomatch do
          {state, stack} = account_nested_tag(tag_bin, name, self_closing?, state, depth, stack)
          read_text_loop(tail, state, depth, stack, [{:text, tag_bin} | parts], no_pi?)
        else
          state = State.token(state, 1)
          read_text_loop(rest, state, depth, stack, [{:text, "<"} | parts], no_pi?)
        end

      :text ->
        state = State.token(state, 1)
        read_text_loop(rest, state, depth, stack, [{:text, "<"} | parts], no_pi?)
    end
  end

  defp account_unclosed_tail(<<>>, state, _depth, _stack), do: state

  defp account_unclosed_tail(body, state, depth, stack) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case body do
      <<"<!--", _::binary>> ->
        account_unclosed_marker(body, "-->", state, depth, stack)

      <<"<![CDATA[", _::binary>> ->
        account_unclosed_marker(body, "]]>", state, depth, stack)

      <<"<?", _::binary>> ->
        account_unclosed_marker(body, "?>", state, depth, stack)

      <<"</", rest::binary>> ->
        account_unclosed_close(body, rest, state, depth, stack)

      <<"<", rest::binary>> ->
        account_unclosed_open(body, rest, state, depth, stack)

      _ ->
        size = Tokens.plain_length(body, state.limits.max_control_token_bytes)
        account_unclosed_tail(Tokens.drop(body, size), State.token(state, size), depth, stack)
    end
  end

  defp account_unclosed_marker(body, marker, state, depth, stack) do
    case :binary.match(body, marker) do
      {at, n} ->
        size = at + n
        account_unclosed_tail(Tokens.drop(body, size), State.token(state, size), depth, stack)

      :nomatch ->
        account_unclosed_tail(Tokens.drop(body, 2), State.token(state, 2), depth, stack)
    end
  end

  defp account_unclosed_close(body, rest, state, depth, stack) do
    {name, _} = Tokens.take_name(rest)

    case :binary.match(rest, [">", "<"]) do
      {n, 1} ->
        closing? = :binary.at(rest, n) == ?>
        size = n + 2 + if(closing?, do: 1, else: 0)
        stack = pop_nested_stack(stack, name)
        account_unclosed_tail(Tokens.drop(body, size), State.token(state, size), depth, stack)

      :nomatch ->
        State.token(state, byte_size(body))
    end
  end

  defp account_unclosed_open(body, rest, state, depth, stack) do
    case tag_boundary(rest, "") do
      {:tag, name, tail, self_closing?} ->
        size = byte_size(body) - byte_size(tail)
        tag_bin = binary_part(body, 0, size)
        {state, stack} = account_nested_tag(tag_bin, name, self_closing?, state, depth, stack)
        account_unclosed_tail(tail, state, depth, stack)

      :text ->
        account_unclosed_tail(rest, State.token(state, 1), depth, stack)
    end
  end

  defp skip_prose_loop(rest, _local, 0, state, _base_depth, _stack, _flags), do: {rest, state}

  defp skip_prose_loop(<<>>, _local, _prose_depth, state, _base_depth, _stack, _flags),
    do: {<<>>, state}

  defp skip_prose_loop(body, local, prose_depth, state, base_depth, stack, flags) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case body do
      <<"<![CDATA[", rest::binary>> ->
        skip_prose_marked(
          rest,
          9,
          "]]>",
          :no_cdata_close?,
          local,
          prose_depth,
          state,
          base_depth,
          stack,
          flags
        )

      <<"<!--", rest::binary>> ->
        skip_prose_marked(
          rest,
          4,
          "-->",
          :no_comment_close?,
          local,
          prose_depth,
          state,
          base_depth,
          stack,
          flags
        )

      <<"<?", rest::binary>> ->
        skip_prose_pi(body, rest, local, prose_depth, state, base_depth, stack, flags)

      <<"</", rest::binary>> ->
        skip_prose_close(body, rest, local, prose_depth, state, base_depth, stack, flags)

      <<"<", rest::binary>> ->
        skip_prose_open(body, rest, local, prose_depth, state, base_depth, stack, flags)

      _ ->
        n = Tokens.scan_plain_length(body, state.deadline)
        state = State.token(state, n)
        skip_prose_loop(Tokens.drop(body, n), local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp skip_prose_marked(
         rest,
         open_size,
         marker,
         flag_key,
         local,
         prose_depth,
         state,
         base_depth,
         stack,
         flags
       ) do
    if Map.fetch!(flags, flag_key) do
      state = State.token(state, open_size)
      skip_prose_loop(rest, local, prose_depth, state, base_depth, stack, flags)
    else
      match_prose_marker(
        rest,
        open_size,
        marker,
        flag_key,
        local,
        prose_depth,
        state,
        base_depth,
        stack,
        flags
      )
    end
  end

  defp match_prose_marker(
         rest,
         open_size,
         marker,
         flag_key,
         local,
         prose_depth,
         state,
         base_depth,
         stack,
         flags
       ) do
    case :binary.match(rest, marker) do
      {at, marker_size} ->
        size = open_size + at + marker_size
        tail = Tokens.drop(rest, at + marker_size)
        state = State.token(state, size)
        skip_prose_loop(tail, local, prose_depth, state, base_depth, stack, flags)

      :nomatch ->
        state = State.token(state, open_size)
        flags = Map.put(flags, flag_key, true)
        skip_prose_loop(rest, local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp skip_prose_pi(body, rest, local, prose_depth, state, base_depth, stack, flags) do
    if flags.no_pi_close? do
      state = State.token(state, 2)
      skip_prose_loop(rest, local, prose_depth, state, base_depth, stack, flags)
    else
      scan_prose_pi(body, rest, local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp scan_prose_pi(body, rest, local, prose_depth, state, base_depth, stack, flags) do
    case :binary.match(rest, "?>") do
      :nomatch ->
        state = State.token(state, 2)
        flags = %{flags | no_pi_close?: true}
        skip_prose_loop(rest, local, prose_depth, state, base_depth, stack, flags)

      {_at, 2} ->
        resolve_prose_pi(body, rest, local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp resolve_prose_pi(body, rest, local, prose_depth, state, base_depth, stack, flags) do
    case take_instruction(rest, local) do
      {:closed, tail} ->
        size = byte_size(body) - byte_size(tail)
        state = State.token(state, size)
        skip_prose_loop(tail, local, prose_depth, state, base_depth, stack, flags)

      :open ->
        state = State.token(state, 2)
        skip_prose_loop(rest, local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp skip_prose_close(body, rest, local, prose_depth, state, base_depth, stack, flags) do
    case tag_boundary(rest, local) do
      {:tag, name, tail, _self_closing?} ->
        size = byte_size(body) - byte_size(tail)
        state = State.token(state, size)
        stack = pop_nested_stack(stack, name)
        prose_depth = if State.local_name(name) == local, do: prose_depth - 1, else: prose_depth
        skip_prose_loop(tail, local, prose_depth, state, base_depth, stack, flags)

      :text ->
        state = State.token(state, 2)
        close_open_field(rest, local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp close_open_field(rest, local, prose_depth, state, base_depth, stack, flags) do
    if field_end?(rest, local) do
      release_field(rest, local, prose_depth, state, base_depth, stack, flags)
    else
      skip_prose_loop(rest, local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp release_field(rest, _local, 1, state, _base_depth, _stack, _flags), do: {rest, state}

  defp release_field(rest, local, prose_depth, state, base_depth, stack, flags),
    do: skip_prose_loop(rest, local, prose_depth - 1, state, base_depth, stack, flags)

  defp skip_prose_open(body, rest, local, prose_depth, state, base_depth, stack, flags) do
    case tag_boundary(rest, local) do
      {:tag, name, tail, self_closing?} ->
        size = byte_size(body) - byte_size(tail)
        tag_bin = binary_part(body, 0, size)

        {state, stack} =
          account_nested_tag(tag_bin, name, self_closing?, state, base_depth, stack)

        prose_depth =
          if State.local_name(name) == local and not self_closing?,
            do: prose_depth + 1,
            else: prose_depth

        skip_prose_loop(tail, local, prose_depth, state, base_depth, stack, flags)

      :text ->
        state = State.token(state, 1)
        skip_prose_loop(rest, local, prose_depth, state, base_depth, stack, flags)
    end
  end

  defp account_nested_tag(tag_bin, name, self_closing?, state, base_depth, stack) do
    size = byte_size(tag_bin)
    {state, workspace} = State.reserve_workspace(state, size)
    attr_count = Tokens.count_tag_attributes(tag_bin, state)

    nested_depth =
      case stack do
        [{_name, n} | _] -> n
        [] -> 0
      end

    state =
      state
      |> State.token(size)
      |> State.attributes(attr_count)
      |> State.record_depth(base_depth + nested_depth + 1)
      |> State.release_working(workspace)

    stack = if self_closing?, do: stack, else: [{name, nested_depth + 1} | stack]
    {state, stack}
  end

  defp pop_nested_stack([{name, _} | tail], name), do: tail
  defp pop_nested_stack(stack, _name), do: stack

  defp take_instruction(rest, local) do
    case :binary.match(rest, ["?>", "</", "\"", "'"]) do
      :nomatch -> :open
      {at, 2} -> handle_instruction_pair(rest, at, local)
      {at, 1} -> handle_instruction_quote(rest, at, local)
    end
  end

  defp handle_instruction_pair(rest, at, local) do
    if :binary.at(rest, at) == ?? do
      {:closed, Tokens.drop(rest, at + 2)}
    else
      after_close = Tokens.drop(rest, at + 2)
      if field_end?(after_close, local), do: :open, else: take_instruction(after_close, local)
    end
  end

  defp handle_instruction_quote(rest, at, local) do
    quote_byte = :binary.at(rest, at)

    case skip_quoted_in_prose(Tokens.drop(rest, at + 1), quote_byte, local) do
      {:ok, after_quote} -> take_instruction(after_quote, local)
      :crosses -> :open
    end
  end

  defp tag_boundary(rest, local) do
    if Tokens.name_start?(rest) do
      match_tag_boundary(rest, local)
    else
      :text
    end
  end

  defp match_tag_boundary(rest, local) do
    case scan_tag(rest, local) do
      {:tag, after_tag, self_closing?} ->
        {name, _remainder} = Tokens.take_name(rest)
        {:tag, name, after_tag, self_closing?}

      :text ->
        :text
    end
  end

  defp scan_tag(rest, local) do
    case :binary.match(rest, [">", "<", "\"", "'"]) do
      :nomatch -> :text
      {at, 1} -> handle_scan_tag_byte(rest, at, local)
    end
  end

  defp handle_scan_tag_byte(rest, at, local) do
    case :binary.at(rest, at) do
      ?> -> {:tag, Tokens.drop(rest, at + 1), trailing_slash?(rest, at - 1)}
      ?< -> :text
      quote_byte -> resume_scan_tag_quote(rest, at, quote_byte, local)
    end
  end

  defp resume_scan_tag_quote(rest, at, quote_byte, local) do
    case skip_quoted_in_prose(Tokens.drop(rest, at + 1), quote_byte, local) do
      {:ok, after_quote} -> scan_tag(after_quote, local)
      :crosses -> :text
    end
  end

  defp trailing_slash?(_rest, idx) when idx < 0, do: false

  defp trailing_slash?(rest, idx) do
    case :binary.at(rest, idx) do
      ?/ -> true
      byte when byte in ~c" \t\n\r" -> trailing_slash?(rest, idx - 1)
      _other -> false
    end
  end

  defp skip_quoted_in_prose(rest, quote_byte, local) do
    case :binary.match(rest, <<quote_byte>>) do
      :nomatch ->
        :crosses

      {q_pos, 1} ->
        if local != "" and quoted_crosses_field?(rest, 0, q_pos, local) do
          :crosses
        else
          {:ok, Tokens.drop(rest, q_pos + 1)}
        end
    end
  end

  defp quoted_crosses_field?(_rest, pos, q_pos, _local) when pos >= q_pos, do: false

  defp quoted_crosses_field?(rest, pos, q_pos, local) do
    case :binary.match(rest, "</", scope: {pos, q_pos - pos}) do
      :nomatch -> false
      {at, 2} -> check_quoted_close(rest, at + 2, q_pos, local)
    end
  end

  defp check_quoted_close(rest, start, q_pos, local) do
    case field_mark_offset(rest, start, q_pos, local) do
      {:yes, tail_pos} ->
        tail_pos < q_pos and
          :binary.match(rest, "<", scope: {tail_pos, q_pos - tail_pos}) != :nomatch

      :no ->
        quoted_crosses_field?(rest, start, q_pos, local)
    end
  end

  defp field_end?(rest, local) do
    {name, tail} = Tokens.take_name(rest)
    name != "" and State.local_name(name) == local and mark_tail?(tail)
  end

  defp mark_tail?(<<">", _rest::binary>>), do: true
  defp mark_tail?(<<"<", _rest::binary>>), do: true
  defp mark_tail?(<<byte, rest::binary>>) when byte in ~c" \t\n\r", do: mark_tail?(rest)
  defp mark_tail?(_rest), do: false

  defp field_mark_offset(rest, start, q_pos, local) do
    name_len = Tokens.name_size_in_scope(rest, start, q_pos, 0)

    if name_len > 0 and State.local_name(binary_part(rest, start, name_len)) == local do
      mark_tail_offset(rest, start + name_len, q_pos)
    else
      :no
    end
  end

  defp mark_tail_offset(_rest, pos, q_pos) when pos >= q_pos, do: :no

  defp mark_tail_offset(rest, pos, q_pos) do
    case :binary.at(rest, pos) do
      ?> -> {:yes, pos + 1}
      ?< -> {:yes, pos}
      byte when byte in ~c" \t\n\r" -> mark_tail_offset(rest, pos + 1, q_pos)
      _other -> :no
    end
  end

  defp join_text(parts) do
    parts
    |> Enum.reverse()
    |> Enum.map_join(fn
      {:raw, text} -> text
      {:text, text} -> Entities.decode(text)
    end)
    |> String.trim()
  end
end

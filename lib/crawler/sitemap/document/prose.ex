defmodule Crawler.Sitemap.Document.Prose do
  @moduledoc false

  # The content of an element that has a text, not other elements. `nested` has the
  # open elements in it with their depth, and starts with the element itself:
  # `{name, depth, scope, charge}`.

  alias Crawler.SearchPattern
  alias Crawler.Sitemap.Document.Entities
  alias Crawler.Sitemap.Document.References
  alias Crawler.Sitemap.Document.State
  alias Crawler.Sitemap.Document.Tokens

  @instruction_marks ["?>", "</", "\"", "'"]
  @tag_marks [">", "<", "\"", "'"]
  @unclosed %{"]]>" => false, "-->" => false, "?>" => false}

  @doc """
  Reads the text up to the next end tag. `state.window_end` is the end of `body` in the
  document. The caller releases what the text reserved.
  """
  def read(body, %{depth: depth}, scope, state),
    do: read_text(body, state, [{nil, depth, scope, 0}], [], false)

  @doc "Skips the content and the end tag, which are read for their limits and references."
  def skip(body, %{local: local, depth: depth}, scope, state) do
    field = %{local: local, open: 1, unclosed: @unclosed}
    {rest, state} = skip_field(body, field, [{nil, depth, scope, 0}], state)
    {"", rest, state}
  end

  # `no_pi?` tells that no instruction ends after this place.
  defp read_text(<<"</", _::binary>> = rest, state, _nested, parts, _no_pi?),
    do: {join_text(parts), rest, state}

  defp read_text(<<>>, state, _nested, parts, _no_pi?), do: {join_text(parts), "", state}

  defp read_text(body, state, nested, parts, no_pi?) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case body do
      <<"<?", rest::binary>> ->
        read_instruction(rest, state, nested, parts, no_pi?)

      <<"<![CDATA[", rest::binary>> ->
        case :binary.match(rest, "]]>") do
          {at, 3} ->
            parts = [{:raw, binary_part(rest, 0, at)} | parts]
            read_text(Tokens.drop(rest, at + 3), take(state, at + 12), nested, parts, no_pi?)

          :nomatch ->
            state = State.reserve_text(state, byte_size(rest))
            {join_text([{:raw, rest} | parts]), "", skip_unclosed(body, state, nested)}
        end

      <<"<!--", rest::binary>> ->
        case :binary.match(rest, "-->") do
          {at, 3} ->
            read_text(
              Tokens.drop(rest, at + 3),
              State.token(state, at + 7),
              nested,
              parts,
              no_pi?
            )

          :nomatch ->
            {join_text(parts), "", skip_unclosed(body, state, nested)}
        end

      <<"<", rest::binary>> ->
        read_text_tag(body, rest, state, nested, parts, no_pi?)

      _ ->
        size = Tokens.scan_plain_length(body, state.deadline)
        parts = [{:text, binary_part(body, 0, size)} | parts]
        read_text(Tokens.drop(body, size), take(state, size), nested, parts, no_pi?)
    end
  end

  defp read_instruction(rest, state, nested, parts, no_pi?) do
    case if(no_pi?, do: :nomatch, else: :binary.match(rest, "?>")) do
      {at, 2} ->
        read_text(Tokens.drop(rest, at + 2), State.token(state, at + 4), nested, parts, false)

      :nomatch ->
        read_text(rest, take(state, 2), nested, [{:text, "<?"} | parts], true)
    end
  end

  defp read_text_tag(body, rest, state, nested, parts, no_pi?) do
    with {:tag, _name, tail, self_closing?} <- tag_boundary(rest, ""),
         source = binary_part(body, 0, byte_size(body) - byte_size(tail)),
         :nomatch <- :binary.match(source, "</") do
      {state, nested} = open_nested(body, source, self_closing?, state, nested)
      state = State.reserve_text(state, byte_size(source))
      read_text(tail, state, nested, [{:text, source} | parts], no_pi?)
    else
      _text -> read_text(rest, take(state, 1), nested, [{:text, "<"} | parts], no_pi?)
    end
  end

  # The text and its parts stay until the element ends.
  defp take(state, size), do: state |> State.token(size) |> State.reserve_text(size)

  # What follows an open comment or CDATA mark has no references, but has limits.
  defp skip_unclosed(<<_mark::binary-size(2), rest::binary>>, state, nested) do
    nested = Enum.map(nested, fn {name, depth, _scope, charge} -> {name, depth, nil, charge} end)
    account_unclosed(rest, State.token(state, 2), nested)
  end

  defp account_unclosed(<<>>, state, _nested), do: state

  defp account_unclosed(body, state, nested) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case body do
      <<"<!--", _::binary>> -> account_marker(body, "-->", state, nested)
      <<"<![CDATA[", _::binary>> -> account_marker(body, "]]>", state, nested)
      <<"<?", _::binary>> -> account_marker(body, "?>", state, nested)
      <<"</", rest::binary>> -> account_close(body, rest, state, nested)
      <<"<", rest::binary>> -> account_open(body, rest, state, nested)
      _ -> account(body, Tokens.plain_length(body, token_bytes(state)), state, nested)
    end
  end

  defp account(body, size, state, nested),
    do: account_unclosed(Tokens.drop(body, size), State.token(state, size), nested)

  defp account_marker(body, marker, state, nested) do
    case :binary.match(body, marker) do
      {at, size} -> account(body, at + size, state, nested)
      :nomatch -> account(body, 2, state, nested)
    end
  end

  defp account_close(body, rest, state, nested) do
    {name, _} = Tokens.take_name(rest)

    case :binary.match(rest, [">", "<"]) do
      {at, 1} ->
        size = at + 2 + if(:binary.at(rest, at) == ?>, do: 1, else: 0)
        {state, nested} = close_nested(state, nested, name)
        account(body, size, state, nested)

      :nomatch ->
        State.token(state, byte_size(body))
    end
  end

  defp account_open(body, rest, state, nested) do
    case tag_boundary(rest, "") do
      {:tag, _name, tail, self_closing?} ->
        source = binary_part(body, 0, byte_size(body) - byte_size(tail))
        {state, nested} = open_nested(body, source, self_closing?, state, nested)
        account_unclosed(tail, state, nested)

      :text ->
        account(body, 1, state, nested)
    end
  end

  defp token_bytes(state), do: state.limits.max_control_token_bytes

  # `field.open` counts the elements with the name of the field that are open.
  defp skip_field(rest, %{open: 0}, _nested, state), do: {rest, state}
  defp skip_field(<<>>, _field, _nested, state), do: {<<>>, state}

  defp skip_field(body, field, nested, state) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case body do
      <<"<![CDATA[", _::binary>> -> skip_marked(body, 9, "]]>", field, nested, state)
      <<"<!--", _::binary>> -> skip_marked(body, 4, "-->", field, nested, state)
      <<"<?", rest::binary>> -> skip_instruction(body, rest, field, nested, state)
      <<"</", rest::binary>> -> skip_close(body, rest, field, nested, state)
      <<"<", rest::binary>> -> skip_open(body, rest, field, nested, state)
      _ -> skip_text(body, Tokens.scan_plain_length(body, state.deadline), field, nested, state)
    end
  end

  defp skip_token(body, size, field, nested, state),
    do: skip_field(Tokens.drop(body, size), field, nested, State.token(state, size))

  defp skip_text(body, size, field, nested, state) do
    state = keep_text(body, {0, size}, :xml_text, nested, state)
    skip_token(body, size, field, nested, state)
  end

  defp keep_text(body, {from, size}, kind, [{_name, _depth, scope, _charge} | _], state) do
    at = place(state, body) + from
    References.text(state, scope, binary_part(body, from, size), at, kind)
  end

  # A mark that does not end before the window ends is a text.
  defp skip_marked(body, open_size, marker, field, nested, state) do
    found =
      if field.unclosed[marker],
        do: :nomatch,
        else: :binary.match(body, marker, scope: {open_size, byte_size(body) - open_size})

    case found do
      {at, size} when marker == "]]>" ->
        state = keep_text(body, {open_size, at - open_size}, :xml_cdata, nested, state)
        skip_token(body, at + size, field, nested, state)

      {at, size} ->
        skip_token(body, at + size, field, nested, state)

      :nomatch ->
        skip_token(body, open_size, unclosed(field, marker), nested, state)
    end
  end

  defp unclosed(field, marker), do: put_in(field.unclosed[marker], true)

  defp skip_instruction(body, rest, field, nested, state) do
    cond do
      field.unclosed["?>"] ->
        skip_token(body, 2, field, nested, state)

      :binary.match(rest, "?>") == :nomatch ->
        skip_token(body, 2, unclosed(field, "?>"), nested, state)

      true ->
        case take_instruction(rest, field.local) do
          {:closed, tail} ->
            skip_token(body, byte_size(body) - byte_size(tail), field, nested, state)

          :open ->
            skip_token(body, 2, field, nested, state)
        end
    end
  end

  defp skip_close(body, rest, %{local: local} = field, nested, state) do
    case tag_boundary(rest, local) do
      {:tag, name, tail, _self_closing?} ->
        {state, nested} = close_nested(state, nested, name)
        field = if State.local_name(name) == local, do: close_field(field), else: field
        skip_token(body, byte_size(body) - byte_size(tail), field, nested, state)

      :text ->
        field = if field_end?(rest, local), do: close_field(field), else: field
        skip_token(body, 2, field, nested, state)
    end
  end

  defp close_field(field), do: %{field | open: field.open - 1}

  defp skip_open(body, rest, %{local: local} = field, nested, state) do
    case tag_boundary(rest, local) do
      {:tag, name, tail, self_closing?} ->
        source = binary_part(body, 0, byte_size(body) - byte_size(tail))
        {state, nested} = open_nested(body, source, self_closing?, state, nested)
        again? = State.local_name(name) == local and not self_closing?

        skip_field(
          tail,
          if(again?, do: %{field | open: field.open + 1}, else: field),
          nested,
          state
        )

      :text ->
        skip_text(body, 1, field, nested, state)
    end
  end

  defp open_nested(body, source, self_closing?, state, [{_name, depth, scope, _} | _] = nested) do
    held = state.budget.scratch
    {tag, state} = Tokens.read_tag(source, place(state, body), state)
    tag = %{tag | self_closing?: self_closing?}
    {scope, charge, state} = References.open(state, scope, tag)
    State.check_depth!(state, depth + 1)
    state = State.token(state, byte_size(source))

    if self_closing?,
      do: {State.release_to(state, held), nested},
      else:
        {State.release_to(state, held + charge), [{tag.name, depth + 1, scope, charge} | nested]}
  end

  defp close_nested(state, [{name, _depth, _scope, charge} | nested], name),
    do: {State.release(state, charge), nested}

  defp close_nested(state, nested, _name), do: {state, nested}

  # The place of `body`, which goes to the end of the window, in the document.
  defp place(state, body), do: state.window_end - byte_size(body)

  defp take_instruction(rest, local) do
    case :binary.match(rest, SearchPattern.get(@instruction_marks)) do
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
    case :binary.match(rest, SearchPattern.get(@tag_marks)) do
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

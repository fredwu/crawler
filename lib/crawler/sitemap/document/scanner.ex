defmodule Crawler.Sitemap.Document.Scanner do
  @moduledoc false

  alias Crawler.Sitemap.Document.Prose
  alias Crawler.Sitemap.Document.References
  alias Crawler.Sitemap.Document.State
  alias Crawler.Sitemap.Document.Tokens

  @doc """
  The name of the first element, or `nil`. `scan/2` finds the same one first, but has
  limits, which do not apply before the kind of the document is known. A name with other
  characters than ASCII is no name of a sitemap or a feed, and is `""`.
  """
  def root(body),
    do: root(body, %{limits: %{max_control_token_bytes: byte_size(body)}})

  defp root(body, state) do
    case body do
      <<>> ->
        nil

      <<"<!--", _::binary>> ->
        body |> skip_mark("-->", state) |> root(state)

      <<"<![CDATA[", _::binary>> ->
        body |> skip_mark("]]>", state) |> root(state)

      <<"<?", _::binary>> ->
        body |> skip_mark("?>", state) |> root(state)

      <<"<!", _::binary>> ->
        body |> skip(Tokens.declaration_size(body, state)) |> root(state)

      <<"</", _::binary>> ->
        body |> skip(Tokens.tag_size(body, state)) |> root(state)

      <<"<", char, _::binary>> when char >= 128 ->
        ""

      <<"<", rest::binary>> ->
        if Tokens.name_start?(rest), do: name(rest), else: root(rest, state)

      _ ->
        body |> skip(Tokens.plain_length(body, byte_size(body))) |> root(state)
    end
  end

  defp skip_mark(body, marker, state), do: skip(body, Tokens.marker_size(body, marker, state))
  defp skip(body, size), do: Tokens.drop(body, size)

  defp name(rest) do
    case Tokens.take_name(rest) do
      {_start, <<char, _::binary>>} when char >= 128 -> ""
      {name, _tail} -> name
    end
  end

  def scan(body, state), do: walk(body, 0, state)

  defp walk(<<>>, _offset, state), do: State.finish(state)

  defp walk(body, offset, state) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case body do
      <<"<!--", _::binary>> ->
        token(body, Tokens.marker_size(body, "-->", state), offset, state)

      <<"<![CDATA[", _::binary>> ->
        size = Tokens.marker_size(body, "]]>", state)
        state = text(body, 9, size - 12, :xml_cdata, offset, state)
        token(body, size, offset, state)

      <<"<?", _::binary>> ->
        size = Tokens.marker_size(body, "?>", state)
        state = References.instruction(state, binary_part(body, 0, size), offset, scope(state))
        token(body, size, offset, state)

      <<"<!", _::binary>> ->
        token(body, Tokens.declaration_size(body, state), offset, state)

      <<"</", _::binary>> ->
        held = state.budget.scratch
        {%{span: {_offset, size}}, state} = Tokens.tag(body, offset, state)
        token(body, size, offset, state |> State.release_to(held) |> State.pop_frame())

      <<"<", rest::binary>> ->
        if Tokens.name_start?(rest),
          do: element(body, offset, state),
          else: token(body, 1, offset, text(body, 0, 1, :xml_text, offset, state))

      _ ->
        size = Tokens.plain_length(body, state.limits.max_control_token_bytes)
        token(body, size, offset, text(body, 0, size, :xml_text, offset, state))
    end
  end

  defp token(body, size, offset, state),
    do: walk(Tokens.drop(body, size), offset + size, State.token(state, size))

  defp text(_body, _from, size, _kind, _offset, state) when size <= 0, do: state

  defp text(body, from, size, kind, offset, state) do
    References.text(state, scope(state), binary_part(body, from, size), offset + from, kind)
  end

  defp scope(%{stack: [frame | _]}), do: frame.scope
  defp scope(%{references: nil}), do: nil
  defp scope(_state), do: References.root()

  defp element(body, offset, state) do
    held = state.budget.scratch
    outer = scope(state)
    {%{span: {_offset, size}} = tag, state} = Tokens.tag(body, offset, state)
    local = State.local_name(tag.name)
    attrs = State.element_attributes(tag.attributes)
    {frame, parent, depth, state} = State.begin_element(local, attrs, State.token(state, size))
    {scope, charge, state} = References.open(state, outer, tag)

    element = %{local: local, parent: parent, attrs: attrs, depth: depth}
    frame = %{frame | scope: scope, charge: frame.charge + charge}
    rest = Tokens.drop(body, size)
    offset = offset + size

    cond do
      tag.self_closing? ->
        state = State.add_entry(state, element, frame, "")
        walk(rest, offset, State.release_to(state, held))

      State.prose?(local, attrs) ->
        state = State.add_entry(state, element, frame, "")
        {_text, size, state} = content(rest, offset, state, &Prose.skip(&1, element, scope, &2))
        walk(Tokens.drop(rest, size), offset + size, State.release_to(state, held))

      State.text_element?(local) ->
        {text, size, state} = content(rest, offset, state, &Prose.read(&1, element, scope, &2))
        state = State.add_entry(state, element, frame, text)
        {end_size, state} = close(Tokens.drop(rest, size), offset + size, state)
        size = size + end_size
        walk(Tokens.drop(rest, size), offset + size, State.release_to(state, held))

      true ->
        state = State.add_entry(state, element, frame, "")
        state = State.release_to(state, held + frame.charge)
        walk(rest, offset, %{state | stack: [frame | state.stack], depth: depth})
    end
  end

  # The content of a text or prose element has the size limit of one token.
  defp content(body, offset, state, read) do
    limit = state.limits.max_control_token_bytes
    window = binary_part(body, 0, min(byte_size(body), limit + 2))
    state = State.reserve_workspace(%{state | window_end: offset + byte_size(window)}, 0)
    {text, left, state} = read.(window, state)

    if left == "" and byte_size(body) > byte_size(window),
      do: State.document_error({:limit, :max_control_token_bytes})

    size = byte_size(window) - byte_size(left)
    {text, size, State.scalar(state, size)}
  end

  defp close(<<"</", _::binary>> = body, offset, state) do
    {%{span: {_offset, size}}, state} = Tokens.tag(body, offset, state)
    {size, State.token(state, size)}
  end

  defp close(_body, _offset, state), do: {0, state}
end

defmodule Crawler.Sitemap.Document.Scanner do
  @moduledoc false

  alias Crawler.Sitemap.Document.Prose
  alias Crawler.Sitemap.Document.State
  alias Crawler.Sitemap.Document.Tokens

  def scan(body, state) do
    walk(body, 0, state)
  end

  defp walk(<<>>, offset, state), do: State.finish(state, offset)

  defp walk(body, offset, state) do
    State.check_periodic_deadline!(state.deadline, state.tokens)

    case body do
      <<"<!--", _::binary>> ->
        marked(body, offset, state, "-->")

      <<"<![CDATA[", _::binary>> ->
        marked(body, offset, state, "]]>")

      <<"<?", _::binary>> ->
        marked(body, offset, state, "?>")

      <<"<!", _::binary>> ->
        size = Tokens.declaration_size(body, state)
        walk(Tokens.drop(body, size), offset + size, State.token(state, size))

      <<"</", _::binary>> ->
        {size, _name, _attrs, _self_closing, state, workspace} = Tokens.tag(body, offset, state)

        state =
          state
          |> State.token(size)
          |> State.release_working(workspace)
          |> State.pop_frame()

        walk(Tokens.drop(body, size), offset + size, state)

      <<"<", rest::binary>> ->
        if Tokens.name_start?(rest) do
          element(body, offset, state)
        else
          walk(rest, offset + 1, State.token(state, 1))
        end

      _ ->
        size = Tokens.plain_length(body, state.limits.max_control_token_bytes)
        state = state |> State.token(size) |> State.scalar(size)
        walk(Tokens.drop(body, size), offset + size, state)
    end
  end

  defp element(body, offset, state) do
    {size, name, located_attrs, self_closing?, state, tag_workspace} =
      Tokens.tag(body, offset, state)

    local = State.local_name(name)
    attrs = State.element_attributes(located_attrs)

    {frame, parent, depth, state} =
      State.begin_element(local, attrs, length(located_attrs), State.token(state, size))

    rest = Tokens.drop(body, size)

    cond do
      State.prose?(local, attrs) and not self_closing? ->
        prose_element(
          rest,
          offset + size,
          local,
          parent,
          attrs,
          located_attrs,
          frame,
          depth,
          tag_workspace,
          state
        )

      State.text_element?(local) and not self_closing? ->
        text_element(
          rest,
          offset + size,
          local,
          parent,
          attrs,
          located_attrs,
          frame,
          depth,
          tag_workspace,
          state
        )

      true ->
        container_element(
          rest,
          offset + size,
          local,
          parent,
          attrs,
          located_attrs,
          frame,
          depth,
          self_closing?,
          tag_workspace,
          state
        )
    end
  end

  defp prose_element(
         rest,
         offset,
         local,
         parent,
         attrs,
         located_attrs,
         frame,
         depth,
         tag_workspace,
         state
       ) do
    state = State.add_entry(state, local, parent, attrs, "", frame.base, located_attrs, nil)
    win = Tokens.window(rest, state)
    {state, scalar_workspace} = State.reserve_workspace(state, byte_size(win))
    {tail, state} = Prose.skip_prose(win, local, state, depth)
    consumed = byte_size(win) - byte_size(tail)
    Tokens.ensure_window!(rest, win, tail, state)

    state =
      state
      |> State.scalar(consumed)
      |> State.release_working(scalar_workspace + tag_workspace)
      |> State.release_frame(frame)

    walk(Tokens.drop(rest, consumed), offset + consumed, state)
  end

  defp text_element(
         rest,
         offset,
         local,
         parent,
         attrs,
         located_attrs,
         frame,
         depth,
         tag_workspace,
         state
       ) do
    win = Tokens.window(rest, state)
    {state, scalar_workspace} = State.reserve_workspace(state, byte_size(win))
    {value, tail, state} = Prose.read_text(win, state, depth)
    consumed = byte_size(win) - byte_size(tail)
    Tokens.ensure_window!(rest, win, tail, state)
    state = State.scalar(state, consumed)
    span = {offset, consumed}
    state = State.add_entry(state, local, parent, attrs, value, frame.base, located_attrs, span)
    remaining = Tokens.drop(rest, consumed)
    {closing_size, state} = consume_closing_tag(remaining, offset + consumed, state)

    state =
      state
      |> State.release_working(scalar_workspace + tag_workspace)
      |> State.release_frame(frame)

    walk(Tokens.drop(remaining, closing_size), offset + consumed + closing_size, state)
  end

  defp container_element(
         rest,
         offset,
         local,
         parent,
         attrs,
         located_attrs,
         frame,
         depth,
         self_closing?,
         tag_workspace,
         state
       ) do
    state = State.add_entry(state, local, parent, attrs, "", frame.base, located_attrs, nil)

    state =
      if self_closing?,
        do: State.release_frame(state, frame),
        else: %{state | stack: [frame | state.stack], depth: depth}

    walk(rest, offset, State.release_working(state, tag_workspace))
  end

  defp consume_closing_tag(<<"</", _::binary>> = remaining, offset, state) do
    {n, _name, _attrs, _self_closing, state, closing_workspace} =
      Tokens.tag(remaining, offset, state)

    {n, state |> State.token(n) |> State.release_working(closing_workspace)}
  end

  defp consume_closing_tag(_remaining, _offset, state), do: {0, state}

  defp marked(body, offset, state, marker) do
    size = Tokens.marker_size(body, marker, state)
    walk(Tokens.drop(body, size), offset + size, State.token(state, size))
  end
end

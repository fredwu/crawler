defmodule Crawler.Sitemap.Document.Text do
  @moduledoc false

  alias Crawler.Site
  alias Crawler.Sitemap.Document.State

  def scan(body, state) do
    text_lines(body, 0, %{state | kind: :text})
  end

  defp text_lines(<<>>, offset, state), do: State.finish(state, offset)

  defp text_lines(body, offset, state) do
    State.check_periodic_deadline!(state.deadline, state.tokens)
    limit = min(byte_size(body), state.limits.max_control_token_bytes + 2)

    size =
      case :binary.match(body, ["\r", "\n"], scope: {0, limit}) do
        {at, 1} -> at
        :nomatch -> limit
      end

    state = state |> State.scalar(size) |> State.token(size)
    {state, workspace} = State.reserve_workspace(state, size)
    state = maybe_add_line(body, offset, size, state)
    consumed = size + newline_size(body, size)
    rest = drop(body, consumed)
    text_lines(rest, offset + consumed, State.release_working(state, workspace))
  end

  defp maybe_add_line(_body, _offset, 0, state), do: state

  defp maybe_add_line(body, offset, size, state) do
    trimmed = body |> binary_part(0, size) |> String.trim()

    if Site.http_url?(trimmed) do
      State.resolved_entry(
        state,
        :page,
        trimmed,
        state.document_url,
        %{element: nil, attribute: nil},
        {offset, size}
      )
    else
      state
    end
  end

  defp newline_size(body, size) when size >= byte_size(body), do: 0

  defp newline_size(body, size) do
    case :binary.at(body, size) do
      ?\r when size + 1 < byte_size(body) ->
        if :binary.at(body, size + 1) == ?\n, do: 2, else: 1

      _other ->
        1
    end
  end

  defp drop(body, n) do
    <<_::binary-size(^n), rest::binary>> = body
    rest
  end
end

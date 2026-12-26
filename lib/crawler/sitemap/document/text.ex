defmodule Crawler.Sitemap.Document.Text do
  @moduledoc false

  alias Crawler.SearchPattern
  alias Crawler.Site
  alias Crawler.Sitemap.Document.State

  def scan(<<>>, state), do: State.finish(state)

  def scan(body, state) do
    State.check_periodic_deadline!(state.deadline, state.tokens)
    limit = min(byte_size(body), state.limits.max_control_token_bytes + 2)

    size =
      case :binary.match(body, SearchPattern.get(["\r", "\n"]), scope: {0, limit}) do
        {at, 1} -> at
        :nomatch -> limit
      end

    state = state |> State.scalar(size) |> State.token(size)
    held = state.budget.scratch
    state = maybe_add_line(body, size, State.reserve_workspace(state, size))
    consumed = size + newline_size(body, size)
    rest = drop(body, consumed)
    scan(rest, State.release_to(state, held))
  end

  defp maybe_add_line(_body, 0, state), do: state

  defp maybe_add_line(body, size, state) do
    trimmed = body |> binary_part(0, size) |> String.trim()

    if Site.http_url?(trimmed),
      do: State.resolved_entry(state, :page, trimmed, state.document_url),
      else: state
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

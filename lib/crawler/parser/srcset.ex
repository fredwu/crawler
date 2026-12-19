defmodule Crawler.Parser.Srcset do
  @moduledoc false

  alias Crawler.Analysis.Budget

  # A candidate with its URL and its cells.
  @candidate_words 16

  def spans_result(value, budget), do: collect(value, 0, [], budget)

  @doc false
  def spans_fast(value), do: collect_fast(value, 0, [])

  defp collect(value, offset, acc, budget) do
    case next_candidate(value) do
      {start, length, consumed} ->
        with {:ok, budget} <- Budget.grow(budget, @candidate_words, 0, facts: 1),
             {:ok, budget} <- Budget.reserve(budget, length + Budget.cost(:binary)) do
          raw = binary_part(value, start, length)
          url = trim_trailing_commas(raw)
          {tail, consumed} = candidate_tail(value, consumed, raw)
          acc = if url == "", do: acc, else: [{offset + start, byte_size(url), url} | acc]

          with {:ok, budget} <- Budget.release(budget, length + Budget.cost(:binary)),
               do: collect(tail, offset + consumed, acc, budget)
        end

      nil ->
        {:ok, Enum.reverse(acc), budget}
    end
  end

  defp collect_fast(value, offset, acc) do
    case next_candidate(value) do
      {start, length, consumed} ->
        raw = binary_part(value, start, length)
        url = trim_trailing_commas(raw)
        {tail, consumed} = candidate_tail(value, consumed, raw)
        acc = if url == "", do: acc, else: [{offset + start, byte_size(url), url} | acc]
        collect_fast(tail, offset + consumed, acc)

      nil ->
        Enum.reverse(acc)
    end
  end

  defp next_candidate(value) do
    start = skip_leading(value, 0)
    size = byte_size(value)

    if start < size do
      <<_::binary-size(start), rest::binary>> = value
      stop = take_url(rest, start)
      {start, stop - start, stop}
    end
  end

  defp skip_leading(<<byte, rest::binary>>, offset) when byte in ~c"\t\n\f\r ,",
    do: skip_leading(rest, offset + 1)

  defp skip_leading(_rest, offset), do: offset

  defp take_url(<<byte, rest::binary>>, offset) when byte not in ~c"\t\n\f\r ",
    do: take_url(rest, offset + 1)

  defp take_url(_rest, offset), do: offset

  defp trim_trailing_commas(raw) do
    size = byte_size(raw)

    if size > 0 and :binary.at(raw, size - 1) == ?,,
      do: trim_trailing_commas(binary_part(raw, 0, size - 1)),
      else: raw
  end

  defp candidate_tail(value, consumed, url) do
    tail = binary_part(value, consumed, byte_size(value) - consumed)

    if byte_size(url) > 0 and :binary.at(url, byte_size(url) - 1) == ?, do
      {tail, consumed}
    else
      {tail, length} = skip_descriptors(tail, 0, false)
      {tail, consumed + length}
    end
  end

  defp skip_descriptors(<<>>, length, _in_parens), do: {"", length}
  defp skip_descriptors(<<?,, tail::binary>>, length, false), do: {tail, length + 1}

  defp skip_descriptors(<<?(, tail::binary>>, length, false),
    do: skip_descriptors(tail, length + 1, true)

  defp skip_descriptors(<<?), tail::binary>>, length, true),
    do: skip_descriptors(tail, length + 1, false)

  defp skip_descriptors(<<_char, tail::binary>>, length, in_parens),
    do: skip_descriptors(tail, length + 1, in_parens)
end

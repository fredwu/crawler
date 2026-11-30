defmodule Crawler.Parser.Spans do
  @moduledoc false

  alias Crawler.Analysis.Budget

  # Pairs of numbers in one binary, such as the places of the strings of a script. A
  # list of them would have five terms for each pair, and a measure visits each term.

  @record 8

  @doc "The bytes that a pair takes while the binary grows, and at its end."
  def record_bytes, do: 3 * @record

  def put(spans, first, second), do: <<spans::binary, first::32, second::32>>

  def next(<<first::32, second::32, rest::binary>>), do: {{first, second}, rest}

  def reduce(<<first::32, second::32, rest::binary>>, acc, fun),
    do: reduce(rest, fun.({first, second}, acc), fun)

  def reduce(<<>>, acc, _fun), do: acc

  @doc "The packed data without the room to grow, with its words charged."
  def trim(<<>>, budget), do: {:ok, <<>>, budget}

  def trim(packed, budget) do
    with {:ok, budget} <- Budget.grow(budget, Budget.binary_words(byte_size(packed))),
         do: {:ok, :binary.copy(packed), budget}
  end

  # These read the spans of strings, `{start, stop}` in source order and without overlap.
  def member?(spans, start, stop), do: at_or_before(spans, start) == {start, stop}

  def inside?(spans, at) do
    case at_or_before(spans, at) do
      {_start, stop} -> at < stop
      nil -> false
    end
  end

  defp at_or_before(spans, at), do: search(spans, at, 0, div(byte_size(spans), @record) - 1, nil)

  defp search(_spans, _at, low, high, found) when low > high, do: found

  defp search(spans, at, low, high, found) do
    middle = div(low + high, 2)
    <<_before::binary-size(@record * middle), start::32, stop::32, _after::binary>> = spans

    if start <= at,
      do: search(spans, at, middle + 1, high, {start, stop}),
      else: search(spans, at, low, middle - 1, found)
  end
end

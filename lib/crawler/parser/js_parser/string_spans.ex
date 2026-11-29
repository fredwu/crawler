defmodule Crawler.Parser.JsParser.StringSpans do
  @moduledoc false

  # The scanner returns string spans in source order and without overlap.
  def new(strings) when is_list(strings), do: List.to_tuple(strings)

  def member?(spans, start, stop), do: at_or_before(spans, start) == {start, stop}

  def inside?(spans, at) do
    case at_or_before(spans, at) do
      {_start, stop} -> at < stop
      nil -> false
    end
  end

  defp at_or_before(spans, at), do: search(spans, at, 0, tuple_size(spans) - 1, nil)

  defp search(_spans, _at, low, high, found) when low > high, do: found

  defp search(spans, at, low, high, found) do
    middle = div(low + high, 2)

    case elem(spans, middle) do
      {start, _stop} = span when start <= at -> search(spans, at, middle + 1, high, span)
      _later -> search(spans, at, low, middle - 1, found)
    end
  end
end

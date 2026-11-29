defmodule Crawler.Parser.JsParser do
  @moduledoc """
  Finds literal JavaScript module specifiers in imports and re-exports.

  Decodes string escapes for URL resolution and keeps original byte spans for rewriting.
  The source goal is `:module`, or `:script` for classic JavaScript.
  """

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.JsParser.Specifiers
  alias Crawler.Parser.JsParser.StringLiteral
  alias Crawler.Parser.JsParser.StringSpans

  # A decoded specifier and its cells, and the pattern and state of the search.
  @span_words 10
  @search_scratch 32_768

  # Scanner masks literal contents. Only its completed string tokens can be specifiers.
  def specifier_spans_result(body, _goal, {masked, strings, _comments}, budget)
      when is_binary(body) do
    scratch = @search_scratch + Budget.heap(length(strings) + 1)

    with {:ok, budget} <- Budget.reserve(budget, scratch),
         {:ok, found, budget, held} <- Specifiers.find_result(masked, budget) do
      strings = StringSpans.new(strings)

      result =
        Enum.reduce_while(found, {:ok, [], budget}, fn {kind, at, len}, {:ok, acc, budget} ->
          if StringSpans.member?(strings, at, at + len),
            do: decode_span(body, kind, at, len, acc, budget),
            else: {:cont, {:ok, acc, budget}}
        end)

      with {:ok, spans, budget} <- result,
           {:ok, budget} <- Budget.release(budget, scratch + held) do
        {:ok, Enum.reverse(spans), budget}
      end
    end
  end

  defp decode_span(body, kind, at, len, acc, budget) do
    scratch = StringLiteral.scratch(len) + Budget.heap(@span_words) + Budget.heap_binary(len)

    with {:ok, budget} <- Budget.count(budget, :facts),
         {:ok, budget} <- Budget.reserve(budget, scratch),
         result = StringLiteral.decode(binary_part(body, at, len)),
         {:ok, budget} <- Budget.release(budget, scratch),
         {:ok, budget} <- keep_spec(result, budget) do
      case result do
        {:ok, spec} -> {:cont, {:ok, [{kind, at, len, spec} | acc], budget}}
        :error -> {:cont, {:ok, acc, budget}}
      end
    else
      error -> {:halt, error}
    end
  end

  # Only a specifier that decodes has a result.
  defp keep_spec({:ok, spec}, budget) do
    size = byte_size(spec)
    Budget.grow(budget, @span_words + Budget.binary_words(size), Budget.binary_bytes(size))
  end

  defp keep_spec(:error, budget), do: {:ok, budget}
end

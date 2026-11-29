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

  # Scanner masks literal contents. Only its completed string tokens can be specifiers.
  def specifier_spans_result(body, _goal, {masked, strings, _comments}, budget)
      when is_binary(body) do
    scratch = byte_size(body) * Budget.cost(:token) + Budget.cost(:context, 8)

    with {:ok, budget} <- Budget.reserve(budget, scratch) do
      strings = StringSpans.new(strings)

      result =
        masked
        |> Specifiers.find()
        |> Enum.reduce_while({:ok, [], budget, 0}, fn {kind, at, len},
                                                      {:ok, acc, budget, bytes} ->
          if StringSpans.member?(strings, at, at + len),
            do: decode_span(body, kind, at, len, acc, budget, bytes),
            else: {:cont, {:ok, acc, budget, bytes}}
        end)

      with {:ok, spans, budget, retained} <- result,
           {:ok, budget} <- Budget.settle(budget, scratch, retained) do
        {:ok, Enum.reverse(spans), budget}
      end
    end
  end

  defp decode_span(body, kind, at, len, acc, budget, retained) do
    with {:ok, budget} <- Budget.count(budget, :facts) do
      case StringLiteral.decode(binary_part(body, at, len)) do
        {:ok, spec} ->
          bytes =
            Budget.cost(:token) + Budget.cost(:binary) +
              Budget.cost(:list_cell, 2) + byte_size(spec)

          {:cont, {:ok, [{kind, at, len, spec} | acc], budget, retained + bytes}}

        :error ->
          {:cont, {:ok, acc, budget, retained}}
      end
    else
      error -> {:halt, error}
    end
  end
end

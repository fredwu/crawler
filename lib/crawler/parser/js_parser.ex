defmodule Crawler.Parser.JsParser do
  @moduledoc """
  Finds literal JavaScript module specifiers in imports and re-exports.

  Decodes string escapes for URL resolution and keeps original byte spans for rewriting.
  The source goal is `:module`, or `:script` for classic JavaScript.
  """

  # Scanner masks literal contents. Only its completed string tokens can be specifiers.
  @from ~r/(?:^|[\n\r;}])\s*(?:import|export)\b[^;]*?\bfrom\s*(["'`])([^"'`]+)\1/
  @side_effect ~r/(?:^|[\n\r;}])\s*import\s*(["'`])([^"'`]+)\1/
  # The argument must end the call or start the options object. `+` does not.
  @dynamic ~r/\bimport\s*\(\s*(["'`])([^"'`]+)\1\s*[,)]/

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.JsParser.Matches
  alias Crawler.Parser.JsParser.StringLiteral

  def specifier_spans_result(body, _goal, {masked, strings, _comments}, budget)
      when is_binary(body) do
    scratch = byte_size(body) * Budget.cost(:token) + Budget.cost(:context, 8)

    with {:ok, budget} <- Budget.reserve(budget, scratch) do
      strings = MapSet.new(strings)

      result =
        Enum.reduce_while(
          [{:static, @from}, {:static, @side_effect}, {:dynamic, @dynamic}],
          {:ok, [], budget, 0},
          fn {kind, regex}, {:ok, acc, budget, retained} ->
            case span_matches(regex, kind, body, masked, strings, acc, budget, retained) do
              {:ok, acc, budget, retained} -> {:cont, {:ok, acc, budget, retained}}
              error -> {:halt, error}
            end
          end
        )

      with {:ok, spans, budget, retained} <- result,
           {:ok, budget} <- Budget.settle(budget, scratch, retained) do
        {:ok, Enum.reverse(spans), budget}
      end
    end
  end

  defp span_matches(regex, kind, original, masked, strings, acc, budget, retained) do
    result =
      Matches.reduce(regex, masked, {acc, budget, retained}, fn [_statement, _quote, {at, len}],
                                                                {acc, budget, retained} ->
        if MapSet.member?(strings, {at, at + len}) do
          with {:ok, budget} <- Budget.count(budget, :facts) do
            decode_span(original, kind, at, len, acc, budget, retained)
          else
            error -> {:halt, error}
          end
        else
          {:cont, {acc, budget, retained}}
        end
      end)

    case result do
      {:ok, {acc, budget, retained}} -> {:ok, acc, budget, retained}
      error -> error
    end
  end

  defp decode_span(original, kind, at, len, acc, budget, retained) do
    case StringLiteral.decode(binary_part(original, at, len)) do
      {:ok, spec} ->
        bytes =
          Budget.cost(:token) + Budget.cost(:binary) +
            Budget.cost(:list_cell, 2) + byte_size(spec)

        {:cont, {[{kind, at, len, spec} | acc], budget, retained + bytes}}

      :error ->
        {:cont, {acc, budget, retained}}
    end
  end
end

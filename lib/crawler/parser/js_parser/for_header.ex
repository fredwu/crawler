defmodule Crawler.Parser.JsParser.ForHeader do
  @moduledoc false

  # Each header has the number of the headers up to it.

  def open(headers, "for", depth), do: [{depth, :binding, count(headers) + 1} | headers]
  def open(headers, _statement, _depth), do: headers

  def close([{depth, _phase, _count} | headers], depth), do: headers
  def close(headers, _depth), do: headers

  def binding?([{depth, :binding, _count} | _headers], depth), do: true
  def binding?(_headers, _depth), do: false

  def operator([{depth, :binding, count} | headers], depth, operator)
      when operator in [?;, ?=, ?,],
      do: [{depth, :expression, count} | headers]

  def operator(headers, _depth, _operator), do: headers

  def word([{depth, :binding, count} | headers], depth, word, complete?, previous)
      when word in ["of", "in"] and complete? and previous not in ["const", "let", "var"] do
    {word == "of", [{depth, :expression, count} | headers]}
  end

  def word(headers, _depth, _word, _complete?, _previous), do: {false, headers}

  @doc "The heap words of the headers."
  def words(headers), do: 6 * count(headers)

  defp count([{_depth, _phase, count} | _headers]), do: count
  defp count([]), do: 0
end

defmodule Crawler.Parser.JsParser.ClassField do
  @moduledoc false

  # `ordered?` tells that the deepest fields come first, and that none is deeper
  # than the current depth. Then a change shares the fields that it keeps.

  def start(fields, depth, ordered?),
    do: [%{depth: depth, phase: :key} | finish(fields, depth, ordered?)]

  def finish(fields, depth, true), do: Enum.drop_while(fields, &(&1.depth == depth))
  def finish(fields, depth, false), do: Enum.reject(fields, &(&1.depth == depth))

  def active?(fields, depth), do: Enum.any?(fields, &(&1.depth == depth))
  def key?(fields, depth), do: Enum.any?(fields, &(&1.depth == depth and &1.phase == :key))

  def close(fields, depth, true), do: Enum.drop_while(fields, &(&1.depth > depth))
  def close(fields, depth, false), do: Enum.filter(fields, &(&1.depth <= depth))

  def operator([%{depth: depth} = field | fields], ?=, depth, true),
    do: [%{field | phase: :value} | operator(fields, ?=, depth, true)]

  def operator(fields, ?=, _depth, true), do: fields

  def operator(fields, ?=, depth, false) do
    Enum.map(fields, fn
      %{depth: ^depth} = field -> %{field | phase: :value}
      field -> field
    end)
  end

  def operator(fields, ?;, depth, ordered?), do: finish(fields, depth, ordered?)
  def operator(fields, _operator, _depth, _ordered?), do: fields
end

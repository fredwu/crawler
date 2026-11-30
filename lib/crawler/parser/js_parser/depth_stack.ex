defmodule Crawler.Parser.JsParser.DepthStack do
  @moduledoc false

  # A stack of entries with their depths, whose older states stay usable. A state
  # that a template or a parameter list restores can lose the same entries again,
  # so the entries that a level removes must not be read one by one. Each cell has
  # a second way down, with the least depth that the way passes.
  #
  # `low` is the least depth to which a level closed while the cell was the top. It
  # decides later which entries below the cell are gone.

  # {entry, depth, low, height, below, jump, passed}

  @doc "The heap words of a cell, without its entry."
  def cell_words, do: 8

  def new, do: nil

  def push(stack, entry, depth) do
    {jump, passed} = jump(stack)
    {entry, depth, :none, height(stack) + 1, stack, jump, passed}
  end

  defp jump({_entry, depth, _low, height, _below, {_, _, _, _, _, _, _} = next, passed} = cell) do
    {_next_entry, next_depth, _next_low, next_height, _next_below, far, next_passed} = next

    if height - next_height == next_height - height(far),
      do: {far, depth |> min(passed) |> min(next_depth) |> min(next_passed)},
      else: {cell, :none}
  end

  defp jump(stack), do: {stack, :none}

  def height(nil), do: 0
  def height(stack), do: elem(stack, 3)

  def entry(nil), do: nil
  def entry(stack), do: elem(stack, 0)

  @doc "Whether the top entry has this depth."
  def at?({_entry, depth, _low, _height, _below, _jump, _passed}, depth), do: true
  def at?(_stack, _depth), do: false

  def pop({_entry, _depth, low, _height, below, _jump, _passed}),
    do: below |> drop(low) |> lower(low)

  def replace({_entry, _depth, low, height, below, jump, passed}, entry, depth),
    do: {entry, depth, low, height, below, jump, passed}

  @doc "Removes each entry that is deeper than `depth`."
  def close(stack, depth), do: stack |> drop(depth) |> lower(depth)

  @doc "Removes the deeper entries of a stack in which the deepest entries come first."
  def drop({_, depth, _, _, _below, jump, passed}, limit) when depth > limit and passed > limit,
    do: drop(jump, limit)

  def drop({_, depth, _, _, below, _jump, _passed}, limit) when depth > limit,
    do: drop(below, limit)

  def drop(stack, _limit), do: stack

  defp lower({_, _, low, _, _, _, _} = stack, depth) when low > depth,
    do: put_elem(stack, 2, depth)

  defp lower(stack, _depth), do: stack
end

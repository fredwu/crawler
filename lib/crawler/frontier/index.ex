defmodule Crawler.Frontier.Index do
  @moduledoc false

  # `classes` orders the entries by ceiling, and those of one ceiling by when they
  # came. The key of an entry there is also its value in `entries`.
  defstruct classes: :gb_trees.empty(), entries: %{}, sequence: 0

  def new, do: %__MODULE__{}
  def size(index), do: map_size(index.entries)
  def empty?(index), do: map_size(index.entries) == 0

  def put(index, id, ceiling) when is_integer(ceiling) or ceiling == :infinity do
    index = delete(index, id)
    place = {ceiling, index.sequence}

    %{
      index
      | classes: :gb_trees.insert(place, id, index.classes),
        entries: Map.put(index.entries, id, place),
        sequence: index.sequence + 1
    }
  end

  def delete(index, id) do
    case Map.pop(index.entries, id) do
      {nil, _entries} ->
        index

      {place, entries} ->
        %{index | classes: :gb_trees.delete(place, index.classes), entries: entries}
    end
  end

  @doc "The entry with the lowest ceiling."
  def first(index), do: index.classes |> :gb_trees.smallest() |> elem(1)

  def eligible?(index, used), do: first_after(index, used) != :none

  def take(index, used) do
    case first_after(index, used) do
      :none -> :empty
      {_place, id} -> {:ok, id, delete(index, id)}
    end
  end

  def maximum(index) do
    if empty?(index), do: nil, else: index.classes |> :gb_trees.largest() |> elem(0) |> elem(0)
  end

  def minimum(index) do
    if empty?(index), do: nil, else: index.classes |> :gb_trees.smallest() |> elem(0) |> elem(0)
  end

  def first_full(index, completed) do
    if empty?(index) do
      :none
    else
      {{ceiling, _sequence}, id} = :gb_trees.smallest(index.classes)
      if is_integer(ceiling) and ceiling <= completed, do: {:ok, id}, else: :none
    end
  end

  # The first entry whose ceiling is above `used`. An atom sorts after any integer.
  defp first_after(index, used) do
    case :gb_trees.next(:gb_trees.iterator_from({used + 1, 0}, index.classes)) do
      :none -> :none
      {place, id, _iterator} -> {place, id}
    end
  end
end

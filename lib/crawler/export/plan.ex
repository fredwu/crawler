defmodule Crawler.Export.Plan do
  @moduledoc false

  # A staging plan: the descriptor of one private staged file, without its
  # payload. `measure/2` is the structural tariff that plans, manifest
  # records, and replayed metadata are charged by.

  @derive {Inspect, only: [:kind, :area, :path, :bytes]}
  @enforce_keys [:kind, :area, :path, :bytes, :digest]
  defstruct [
    :kind,
    :area,
    :path,
    :bytes,
    :digest,
    :source_revision,
    :source_digest,
    :analysis_revision,
    :css_revision,
    :source_path,
    :source_bytes,
    :analysis_budget,
    :original_budget,
    :bound_budget,
    :decoded_bytes,
    :read_capacity,
    :edges_digest,
    :unavailable,
    :root_ownership,
    :root_bytes
  ]

  def measure(term, limit) when is_integer(limit) and limit >= 0,
    do: walk(term, 0, 0, limit)

  def edge_digest(occurrences) do
    occurrences
    |> Enum.reduce(:crypto.hash_init(:sha256), fn occurrence, hash ->
      :crypto.hash_update(
        hash,
        :erlang.term_to_binary(
          {occurrence.id, occurrence.source_revision, occurrence.target, occurrence.url}
        )
      )
    end)
    |> :crypto.hash_final()
  end

  def compact_edges(occurrences),
    do: Enum.map(occurrences, &Map.take(&1, [:id, :source_revision, :target, :url]))

  defp walk(_term, _depth, used, limit) when used > limit,
    do: {:error, {:limit, :analysis_bytes}}

  defp walk(_term, depth, _used, _limit) when depth > 256,
    do: {:error, {:limit, :analysis_depth}}

  # A binary of at most 64 bytes is on the heap, a larger one is behind a handle.
  defp walk(term, _depth, used, limit) when is_binary(term) and byte_size(term) <= 64,
    do: add(used, 24 + byte_size(term), limit)

  defp walk(term, _depth, used, limit) when is_binary(term),
    do: add(used, 64 + byte_size(term), limit)

  # An immediate takes the one word that the term which holds it pays.
  defp walk([], _depth, used, limit), do: add(used, 0, limit)

  defp walk([head | tail], depth, used, limit) do
    with {:ok, used} <- add(used, 16, limit),
         {:ok, used} <- walk(head, depth + 1, used, limit),
         do: walk(tail, depth, used, limit)
  end

  defp walk(term, depth, used, limit) when is_map(term) do
    with {:ok, used} <- add(used, 40, limit),
         do: walk_map(:maps.iterator(term), entry_bytes(term), depth, used, limit)
  end

  defp walk(term, depth, used, limit) when is_tuple(term) do
    with {:ok, used} <- add(used, 8 + 8 * tuple_size(term), limit),
         do: walk_tuple(term, 0, depth, used, limit)
  end

  defp walk(term, _depth, used, limit) when is_atom(term), do: add(used, 0, limit)

  defp walk(term, _depth, used, limit)
       when is_integer(term) and term <= 134_217_727 and term >= -134_217_728,
       do: add(used, 0, limit)

  defp walk(term, _depth, used, limit) when is_integer(term) or is_float(term),
    do: add(used, 16 + :erlang.external_size(term), limit)

  defp walk(term, _depth, used, limit) when is_reference(term),
    do: add(used, 40, limit)

  defp walk(_term, _depth, _used, _limit), do: {:error, :unsupported_metadata}

  # A map of at most 32 entries keeps its keys and values in two arrays. A larger
  # one is a tree whose entries take up to four words each.
  defp entry_bytes(map) when map_size(map) <= 32, do: 16
  defp entry_bytes(_map), do: 32

  defp walk_map(iterator, entry, depth, used, limit) do
    case :maps.next(iterator) do
      :none ->
        {:ok, used}

      {key, value, next} ->
        with {:ok, used} <- add(used, entry, limit),
             {:ok, used} <- walk(key, depth + 1, used, limit),
             {:ok, used} <- walk(value, depth + 1, used, limit),
             do: walk_map(next, entry, depth, used, limit)
    end
  end

  defp walk_tuple(term, index, _depth, used, _limit) when index == tuple_size(term),
    do: {:ok, used}

  defp walk_tuple(term, index, depth, used, limit) do
    with {:ok, used} <- walk(elem(term, index), depth + 1, used, limit),
         do: walk_tuple(term, index + 1, depth, used, limit)
  end

  defp add(used, bytes, limit) when used + bytes <= limit, do: {:ok, used + bytes}
  defp add(_used, _bytes, _limit), do: {:error, {:limit, :analysis_bytes}}
end

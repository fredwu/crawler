defmodule Crawler.Export.Plan do
  @moduledoc false

  # A staging plan: the descriptor of one private staged file, without its
  # payload. A metadata plan has what its reader reserves before it reads: the
  # analysis limit, the occurrence count, and the sizes. The file itself, which
  # the digest pins, has the budgets. `measure/2` is the structural tariff that
  # plans, manifest records, and replayed metadata are charged by, and `entry/4`
  # that of a record in one of the export's maps.

  alias Crawler.Store.Retained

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
    :limit,
    :occurrences,
    :read_capacity,
    :edges_digest,
    :unavailable,
    :root_ownership,
    :root_bytes
  ]

  def measure(term, limit) when is_integer(limit) and limit >= 0,
    do: walk(term, 0, 0, limit)

  # A map of records is a tree, in which an entry takes at most 34 bytes beside its
  # key and value. The records of one kind share their keys.
  @entry_bytes 40
  @word 8

  @doc """
  What an entry of a large map takes that has a reference or another handle as
  its key, and a flat map, a struct, or a tuple as its value. The values of
  `shared` fields are terms that another record of the same owner pays.
  """
  def entry(key, record, limit, shared \\ []) do
    with {:ok, used} <- add(@entry_bytes, 0, limit),
         {:ok, used} <- walk(key, 0, used, limit),
         do: record(record, shared, used, limit)
  end

  defp record(record, shared, used, limit) when is_map(record) do
    with {:ok, used} <- add(used, @word * (3 + map_size(record)), limit) do
      record
      |> Map.drop(shared)
      |> Map.values()
      |> Enum.reduce_while({:ok, used}, fn value, {:ok, used} ->
        value(walk(value, 1, used, limit))
      end)
    end
  end

  defp record(record, _shared, used, limit), do: walk(record, 0, used, limit)

  defp value({:ok, _used} = measured), do: {:cont, measured}
  defp value(error), do: {:halt, error}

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
         do:
           walk_map(
             :maps.iterator(term),
             map_size(term),
             depth,
             used,
             limit
           )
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

  defp walk_map(iterator, size, depth, used, limit) do
    case :maps.next(iterator) do
      :none ->
        {:ok, used}

      {key, value, next} ->
        with {:ok, used} <- add(used, Retained.entry_bytes(size, key), limit),
             {:ok, used} <- walk(key, depth + 1, used, limit),
             {:ok, used} <- walk(value, depth + 1, used, limit),
             do: walk_map(next, size, depth, used, limit)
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

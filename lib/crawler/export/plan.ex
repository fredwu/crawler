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

  # A map of records is a tree, in which an entry takes at most 34 bytes beside its
  # key and value. The records of one kind share their keys.
  @entry_bytes 40
  @word 8

  # SHA-256 of an empty byte sequence (equivalent to hashing an empty edges map).
  @empty_edge_digest Base.decode16!(
                       "E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855"
                     )

  @plan_policy %{
    binary: :byte_size,
    bitstring: :unsupported,
    big_int: 16,
    float: :external_16,
    reference: 40,
    other: :unsupported,
    function: :unsupported,
    list: 16,
    tuple: :sized,
    map_header: 40,
    map_entry: :retained,
    map_space: :iterator
  }

  def measure(term, limit) when is_integer(limit) and limit >= 0,
    do: run_walk([{term, 0}], 0, limit)

  @doc """
  What an entry of a large map takes that has a reference or another handle as
  its key, and a flat map, a struct, or a tuple as its value. The values of
  `shared` fields are terms that another record of the same owner pays.
  """
  def entry(key, record, limit, shared \\ [])

  def entry(key, record, limit, shared) when is_map(record) do
    items = [
      {key, 0},
      {:add, @word * (3 + map_size(record)), :bytes},
      {:map_values, record, shared, 1}
    ]

    run_walk(items, @entry_bytes, limit)
  end

  def entry(key, record, limit, _shared) do
    run_walk([{key, 0}, {record, 0}], @entry_bytes, limit)
  end

  @doc """
  Returns the exact `measure/2` byte cost of a map with `entry_count` atom keys,
  `counter_count` integer values normalized to `counter_value`, and immediate
  values in the remaining entries.
  """
  def scalar_counters_bytes(entry_count, counter_count, counter_value)
      when is_integer(entry_count) and entry_count >= 0 and
             is_integer(counter_count) and counter_count >= 0 and
             counter_count <= entry_count and is_integer(counter_value) do
    40 + entry_count * Retained.entry_bytes(entry_count, :atom) +
      counter_count * integer_bytes(counter_value)
  end

  @doc "The precomputed digest of an empty edges map (`%{}`)."
  def empty_edge_digest, do: @empty_edge_digest

  @doc """
  The digest of the edges that `Crawler.Export.Manifest.edges/2` makes.
  Accepts either an edges map or an already-computed 32-byte SHA-256 digest.
  """
  def edge_digest(digest) when is_binary(digest) and byte_size(digest) == 32,
    do: digest

  def edge_digest(edges) when is_map(edges) and map_size(edges) == 0,
    do: @empty_edge_digest

  def edge_digest(edges) when is_map(edges) do
    edges
    |> Enum.sort()
    |> Enum.reduce(:crypto.hash_init(:sha256), fn edge, hash ->
      :crypto.hash_update(hash, :erlang.term_to_binary(edge))
    end)
    |> :crypto.hash_final()
  end

  defp run_walk(items, bytes, limit) do
    case Retained.walk(items, bytes, limit, @plan_policy) do
      {:ok, used} -> {:ok, used}
      {:error, :depth} -> {:error, {:limit, :analysis_depth}}
      {:error, :unsupported} -> {:error, :unsupported_metadata}
      {:error, _limit} -> {:error, {:limit, :analysis_bytes}}
    end
  end

  defp integer_bytes(value) when value <= 134_217_727 and value >= -134_217_728, do: 0
  defp integer_bytes(value), do: 16 + :erlang.external_size(value)
end

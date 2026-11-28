defmodule Crawler.Store.Holds do
  @moduledoc false

  # The Store's own hold on a receipt has typed holders, counted in one table:
  #
  #   * `:source` - a reusable response source that the scheduler published;
  #   * `:page` and `:issued` - stored pages and issued copies of them;
  #   * `:witness` - an execution's decoded-source witness;
  #   * `:source_cache` - source-cache publications;
  #   * `:robots` - a run's cached robots rules;
  #   * `:export` - export writes in custody.
  #
  # `:source`, `:witness`, and `:robots` are flags; the other kinds count.
  # The Store releases its hold when the last holder other than export custody
  # goes; while custody remains, that release is deferred (`deferred`) until
  # custody ends. `scopes` indexes the receipts of a scope that the scope's
  # disposal releases: those with `:page` or `:robots` holders.

  alias Crawler.Frontier.Ring

  defstruct receipts: %{}, scopes: %{}, deferred: MapSet.new()

  @flags [:source, :witness, :robots]
  @counts [:page, :issued, :source_cache, :export]
  @scoped [:page, :robots]

  def put(%__MODULE__{} = holds, receipt, kind, scope \\ nil)
      when kind in @flags or kind in @counts do
    record = Map.get(holds.receipts, receipt, %{})
    value = if kind in @flags, do: 1, else: Map.get(record, kind, 0) + 1
    record = Map.put(record, kind, value)
    record = if kind in @scoped, do: Map.put(record, :scope, scope), else: record
    holds = %{holds | receipts: Map.put(holds.receipts, receipt, record)}

    if kind in @scoped,
      do: %{holds | scopes: index(holds.scopes, scope, receipt)},
      else: holds
  end

  @doc "Removes one `kind` holder (all of a flag), and the scope entry when it was the last."
  def drop(%__MODULE__{} = holds, receipt, kind) do
    case holds.receipts[receipt] do
      %{^kind => value} = record ->
        value = if kind in @flags, do: 0, else: value - 1
        record = if value > 0, do: Map.put(record, kind, value), else: Map.delete(record, kind)
        store(holds, receipt, record)

      _ ->
        holds
    end
  end

  @doc "Removes every `kind` holder."
  def clear(%__MODULE__{} = holds, receipt, kind) do
    case holds.receipts[receipt] do
      %{^kind => _} = record -> store(holds, receipt, Map.delete(record, kind))
      _ -> holds
    end
  end

  def count(%__MODULE__{} = holds, receipt, kind),
    do: holds.receipts |> Map.get(receipt, %{}) |> Map.get(kind, 0)

  @doc "Whether a holder other than export custody keeps the Store's hold."
  def held?(%__MODULE__{} = holds, receipt) do
    case holds.receipts[receipt] do
      nil -> false
      record -> Enum.any?(@flags ++ (@counts -- [:export]), &Map.has_key?(record, &1))
    end
  end

  def custody?(%__MODULE__{} = holds, receipt), do: count(holds, receipt, :export) > 0

  def defer(%__MODULE__{} = holds, receipt),
    do: %{holds | deferred: MapSet.put(holds.deferred, receipt)}

  @doc "Takes the deferred mark of `receipt`, returning whether it was set."
  def take_deferred(%__MODULE__{} = holds, receipt),
    do:
      {MapSet.member?(holds.deferred, receipt),
       %{holds | deferred: MapSet.delete(holds.deferred, receipt)}}

  @doc "Takes the scope's index of disposable receipts."
  def take_scope(%__MODULE__{} = holds, scope) do
    {ring, scopes} = Map.pop(holds.scopes, scope, Ring.new())
    {ring, %{holds | scopes: scopes}}
  end

  defp store(holds, receipt, record) do
    scope = Map.get(record, :scope)

    holds =
      if Enum.any?(@scoped, &Map.has_key?(record, &1)),
        do: holds,
        else: %{holds | scopes: unindex(holds.scopes, scope, receipt)}

    record =
      if Enum.any?(@scoped, &Map.has_key?(record, &1)),
        do: record,
        else: Map.delete(record, :scope)

    if map_size(record) == 0,
      do: %{holds | receipts: Map.delete(holds.receipts, receipt)},
      else: %{holds | receipts: Map.put(holds.receipts, receipt, record)}
  end

  defp index(scopes, scope, receipt),
    do: Map.update(scopes, scope, Ring.put(Ring.new(), receipt), &Ring.put(&1, receipt))

  defp unindex(scopes, scope, receipt) do
    case scopes[scope] do
      nil ->
        scopes

      ring ->
        ring = Ring.delete(ring, receipt)
        if Ring.size(ring) == 0, do: Map.delete(scopes, scope), else: Map.put(scopes, scope, ring)
    end
  end
end

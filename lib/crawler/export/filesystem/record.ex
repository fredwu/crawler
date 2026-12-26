defmodule Crawler.Export.Filesystem.Record do
  @moduledoc false
  # The ownership record of a claim: its `owner` file.
  #
  # The record is complete before its claim takes the claim's name, and it never
  # changes. It names the staging area and holds the identity of everything that
  # the claim has at that time. The actor keeps the same data in memory as its
  # receipt. A reader treats the file as untrusted input.

  alias Crawler.Export.Filesystem.Policy

  @version 2
  @max_bytes 4_096
  @keys [
    :id,
    :owner,
    :mode,
    :destination,
    :file_path,
    :limits,
    :root_id,
    :registry_id,
    :claim_id,
    :journal_id,
    :stage_id,
    :area_ids
  ]
  @identities [:root_id, :registry_id, :claim_id, :stage_id]

  def encode(receipt), do: :erlang.term_to_binary({@version, Map.take(receipt, @keys)})

  @doc "The receipt of a claim directory, from its record."
  def load(root, claim, uid) do
    path = Policy.header_path(claim)

    with {:ok, info} <- header_info(path, uid),
         {:ok, header} <- Policy.bounded_read(path, @max_bytes),
         {:ok, record} <- decode(header) do
      {:ok,
       Map.merge(record, %{
         root: root,
         uid: uid,
         claim: claim,
         stage: Policy.stage_path(claim, record.id),
         header: header,
         header_id: Policy.record_identity(info)
       })}
    end
  end

  defp header_info(path, uid) do
    case Policy.raw_info(path) do
      {:ok, info}
      when elem(info, 2) == :regular and elem(info, 8) == 1 and elem(info, 12) == uid ->
        {:ok, info}

      {:ok, _info} ->
        {:error, :invalid_record}

      {:error, :enoent} ->
        {:error, :incomplete_record}

      error ->
        error
    end
  end

  defp decode(<<131, 80, _::binary>>), do: {:error, :invalid_record}

  defp decode(header) do
    case :erlang.binary_to_term(header, [:safe]) do
      {@version, record} when is_map(record) ->
        if valid?(record), do: {:ok, record}, else: {:error, :invalid_record}

      other when is_tuple(other) and is_integer(elem(other, 0)) ->
        {:error, :unsupported_record}

      _other ->
        {:error, :invalid_record}
    end
  rescue
    ArgumentError -> {:error, :invalid_record}
  end

  defp valid?(record) do
    Enum.sort(Map.keys(record)) == Enum.sort(@keys) and
      Policy.random?(record.id) and is_binary(record.owner) and
      target?(record) and limits?(record.limits) and
      Enum.all?(@identities, &Policy.identity?(record[&1], :directory)) and
      Policy.identity?(record.journal_id, :regular) and
      areas?(record.area_ids)
  end

  defp target?(%{mode: :managed, destination: name, file_path: nil}),
    do: Policy.name(name) == :ok

  defp target?(%{mode: :standalone, destination: name, file_path: path}),
    do: Policy.relative(path) == :ok and name == hd(Path.split(path))

  defp target?(_record), do: false

  defp limits?(limits) when is_map(limits),
    do: match?({:ok, ^limits}, limits |> Map.to_list() |> Policy.limits())

  defp limits?(_limits), do: false

  defp areas?(ids) when is_map(ids) do
    map_size(ids) == length(Policy.areas()) and
      Enum.all?(Policy.areas(), &Policy.identity?(ids[&1], :directory))
  end

  defp areas?(_ids), do: false
end

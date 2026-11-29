defmodule Crawler.Store.Funding do
  @moduledoc false

  # A funding token: an execution's reservation, validated against the real
  # Resources ledger, that pays for staged export work. The owner freezes
  # receipt capacities while a token is live; a receipt commit or role change
  # needs a new token. Authority fences the grants and lease at use time.

  alias Crawler.Store.Authority
  alias Crawler.Store.Resources

  @derive {Inspect, only: [:retained_capacity, :backing_capacity, :overlap_capacity]}
  @enforce_keys [
    :retained,
    :backing,
    :overlap,
    :grants,
    :lease,
    :holder,
    :arena,
    :run,
    :retained_capacity,
    :backing_capacity,
    :overlap_capacity,
    :unavailable
  ]
  defstruct @enforce_keys

  def validate(
        ledger,
        %{retained: retained, backing: backing, overlap: overlap, unavailable: unavailable} =
          capsule,
        lease,
        holder
      )
      when is_integer(unavailable) and unavailable >= 0 and is_reference(lease) and
             is_pid(holder) do
    with true <- capsule?(capsule, &is_reference/1),
         refs = retained ++ backing ++ [overlap],
         true <- length(Enum.uniq(refs)) == length(refs),
         {:ok, grants} <- grants(ledger, refs, lease, holder),
         [first | _] = Map.values(grants),
         true <-
           Enum.all?(grants, fn {_ref, grant} ->
             grant.arena == first.arena and grant.run == first.run
           end),
         funding = %__MODULE__{
           retained: retained,
           backing: backing,
           overlap: overlap,
           grants: grants,
           lease: lease,
           holder: holder,
           arena: first.arena,
           run: first.run,
           retained_capacity: total(grants, retained),
           backing_capacity: total(grants, backing),
           overlap_capacity: grants[overlap].capacity,
           unavailable: unavailable
         },
         :ok <- current(funding) do
      {:ok, funding}
    else
      _ -> {:error, :unfunded}
    end
  end

  def validate(_ledger, _capsule, _lease, _holder), do: {:error, :unfunded}

  @doc "Whether `capsule` has the shape of a credit whose receipts `ref?` accepts."
  def capsule?(
        %{retained: retained, backing: backing, overlap: overlap, unavailable: _} = capsule,
        ref?
      )
      when map_size(capsule) == 4,
      do: bounded_refs?(retained, ref?) and bounded_refs?(backing, ref?) and ref?.(overlap)

  def capsule?(_capsule, _ref?), do: false

  defp bounded_refs?(refs, ref?, remaining \\ 4)
  defp bounded_refs?([], _ref?, _remaining), do: true

  defp bounded_refs?([ref | rest], ref?, remaining) when remaining > 0,
    do: ref?.(ref) and bounded_refs?(rest, ref?, remaining - 1)

  defp bounded_refs?(_refs, _ref?, _remaining), do: false

  defp grants(ledger, refs, lease, holder) do
    Enum.reduce_while(refs, {:ok, %{}}, fn ref, {:ok, found} ->
      with %{holders: holders} = record <- Resources.receipt(ledger, ref),
           %{status: status, lease: ^lease, arena: arena} <- holders[holder],
           true <- status in [:owned, :pending, :adopted, :retained],
           %{open?: true, lease: ^lease, run: run} <- ledger.arenas[arena],
           %{retired?: false} <- ledger.runs[run],
           capacity = record.actual || record.capacity,
           true <- is_integer(capacity) and capacity >= 0 do
        {:cont, {:ok, Map.put(found, ref, %{arena: arena, run: run, capacity: capacity})}}
      else
        _ -> {:halt, {:error, :unfunded}}
      end
    end)
  end

  defp total(grants, refs), do: Enum.reduce(refs, 0, &(&2 + grants[&1].capacity))

  @doc "Whether the funding's lease and grants are still current."
  def current(%__MODULE__{} = funding) do
    if Authority.execution_current?(funding.lease) and
         Enum.all?(funding.grants, fn {ref, grant} ->
           grant.arena == funding.arena and grant.run == funding.run and
             Authority.resource_current?(ref, funding.lease, funding.holder)
         end),
       do: :ok,
       else: {:error, :stale_resource}
  end
end

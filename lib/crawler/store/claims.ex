defmodule Crawler.Store.Claims do
  @moduledoc false

  defmodule Claim do
    @moduledoc false
    defstruct [
      :worker,
      :scope,
      :generation,
      :queue,
      :primary_key,
      reserved?: true,
      aliases: MapSet.new()
    ]
  end

  # `keys` maps `{key, generation}` to the claims that hold that key as their
  # primary key or an alias, and `workers` maps a worker to its claims.
  defstruct active: %{}, keys: %{}, workers: %{}

  def track(claims, ref, worker, opts, reserved? \\ true) do
    claim = %Claim{
      worker: worker,
      scope: opts[:scope],
      generation: opts[:generation],
      queue: opts[:queue],
      primary_key: opts[:page_key],
      reserved?: reserved?
    }

    put(claims, ref, claim)
  end

  def owned?(claims, ref, worker), do: match?(%Claim{worker: ^worker}, claims.active[ref])

  def in_use?(claims, key, worker, generation, active_queues) do
    claims.keys
    |> Map.get({key, generation}, %{})
    |> Enum.any?(fn {ref, true} ->
      claim = claims.active[ref]
      claim.worker != worker and Map.has_key?(active_queues, claim.queue)
    end)
  end

  def add_alias(claims, worker, {_url, scope} = key, queue, generation) do
    update_aliases(claims, worker, scope, queue, generation, &MapSet.put(&1, key))
  end

  def delete_alias(claims, worker, {_url, scope} = key, queue, generation) do
    update_aliases(claims, worker, scope, queue, generation, &MapSet.delete(&1, key))
  end

  defp update_aliases(claims, worker, scope, queue, generation, update) do
    claims.workers
    |> Map.get(worker, %{})
    |> Enum.reduce(claims, fn {ref, true}, claims ->
      case claims.active[ref] do
        %Claim{scope: ^scope, queue: ^queue, generation: ^generation} = claim ->
          put(claims, ref, %{claim | aliases: update.(claim.aliases)})

        _ ->
          claims
      end
    end)
  end

  def take(claims, ref, worker) do
    case claims.active[ref] do
      %Claim{worker: ^worker} = claim -> {claim, delete(claims, ref)}
      _ -> {nil, claims}
    end
  end

  defp put(claims, ref, claim) do
    claims = unindex(claims, ref, claims.active[ref])
    claims = %{claims | active: Map.put(claims.active, ref, claim)}

    %{
      claims
      | keys: Enum.reduce(terms(claim), claims.keys, &add_ref(&2, &1, ref)),
        workers: add_ref(claims.workers, claim.worker, ref)
    }
  end

  defp delete(claims, ref) do
    claims = unindex(claims, ref, claims.active[ref])
    %{claims | active: Map.delete(claims.active, ref)}
  end

  defp unindex(claims, _ref, nil), do: claims

  defp unindex(claims, ref, claim) do
    %{
      claims
      | keys: Enum.reduce(terms(claim), claims.keys, &delete_ref(&2, &1, ref)),
        workers: delete_ref(claims.workers, claim.worker, ref)
    }
  end

  defp terms(claim) do
    [claim.primary_key | MapSet.to_list(claim.aliases)]
    |> Enum.uniq()
    |> Enum.map(&{&1, claim.generation})
  end

  defp add_ref(index, term, ref),
    do: Map.update(index, term, %{ref => true}, &Map.put(&1, ref, true))

  defp delete_ref(index, term, ref) do
    refs = index |> Map.get(term, %{}) |> Map.delete(ref)
    if map_size(refs) == 0, do: Map.delete(index, term), else: Map.put(index, term, refs)
  end
end

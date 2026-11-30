defmodule Crawler.Store.ResourceOps do
  @moduledoc """
  Applies one execution's adjacent resource transitions in a single Store turn.

  A batch is a list of operations. Each operation sees the ledger that the
  operations before it produced, and `{:op, index}` names the receipt that an
  earlier `:reserve` or `:reserve_up_to` produced. `{:funding, credit}` validates
  a funding token for the worker; `{:funding, credit, holder}` validates one for
  another holder of every receipt in `credit`, such as a process that a
  `:reserve` with that holder gave its own hold. When an operation fails, the
  receipts that the batch reserved are released before the error is returned, so
  a failed batch leaves no charge. A malformed operation fails the batch before
  any of it is applied. A commit states the final size of a payload, so one that
  came before the operation that failed stays: a caller that waits for credit
  holds no more than that size, and sends the commit again.

  The release list is applied after the operations whether they succeed or not.
  It holds only assertions that the caller has dropped its references, so a
  caller that sends a batch never releases those receipts again. Releases may
  only follow, never precede, the allocations the batch funds: a batch
  reserves credit before the payload it pays for, and holds every charge until
  each payload holder releases it.

  A size that is not a non-negative integer fails its operation with
  `{:error, :invalid_size}`: a caller's mistake must not end the Store, which
  every crawl shares.
  """

  alias Crawler.Store.Authority
  alias Crawler.Store.Funding
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  @doc "Whether `size` can be the size of a reservation, a receipt, or a limit."
  defguard is_size(size) when is_integer(size) and size >= 0

  @doc """
  Runs `ops` for `worker` under execution `lease` and then applies `release`.

  `execution?` and `work?` are the Store's authority checks for this lease and
  for its scope, generation, and queue. Reservations need `execution?`;
  `:reserve_up_to` and `:funding` also need `work?`.
  """
  def run(state, lease, worker, ops, release, execution?, work?) do
    cond do
      not proper?(release) ->
        {{:error, :stale}, state}

      ops == [] ->
        {{:ok, []}, release(state, lease, worker, release)}

      true ->
        {reply, state} = apply_ops(state, lease, worker, ops, execution?, work?)
        {reply, release(state, lease, worker, release)}
    end
  end

  @doc """
  Releases `entries` in order. An entry is a receipt that the caller holds,
  `{receipt, holder}` for a holder that the caller's current grant may release,
  or `{:pregrant, receipt}` for the Store grant of a copy that the Store has not
  adopted.
  """
  def release(state, lease, worker, entries) do
    Enum.reduce(entries, state, &release_entry(&2, lease, worker, &1))
  end

  defp release_entry(state, lease, worker, {:pregrant, receipt}) do
    case Resources.receipt(state.resources, receipt) do
      %{kind: kind, holders: %{} = holders} when kind in [:source, :response] ->
        case holders[self()] do
          %{status: :pending, origin: ^worker, lease: ^lease} ->
            release_holder(state, receipt, self())

          _ ->
            state
        end

      _ ->
        state
    end
  end

  defp release_entry(state, lease, worker, {receipt, holder}) do
    if worker == holder or Authority.resource_current?(receipt, lease, worker),
      do: release_holder(state, receipt, holder),
      else: state
  end

  defp release_entry(state, _lease, worker, receipt), do: release_holder(state, receipt, worker)

  defp release_holder(state, receipt, holder),
    do:
      elem(
        ResourceManager.transition(state, Resources.release(state.resources, receipt, holder)),
        1
      )

  defp apply_ops(state, _lease, _worker, _ops, false, _work?), do: {{:error, :stale}, state}

  defp apply_ops(state, lease, worker, ops, true, work?) do
    case state.executions[lease] do
      %{arena: arena} ->
        case invalid_batch(ops) do
          nil ->
            step(state, %{lease: lease, worker: worker, arena: arena, work?: work?}, ops, [], [])

          reason ->
            {{:error, reason}, state}
        end

      _ ->
        {{:error, :stale}, state}
    end
  end

  defp invalid_batch(ops) do
    if proper?(ops), do: ops |> List.to_tuple() |> invalid_from(0), else: :stale
  end

  defp invalid_from(ops, index) when index == tuple_size(ops), do: nil

  defp invalid_from(ops, index),
    do: invalid(elem(ops, index), {ops, index}) || invalid_from(ops, index + 1)

  defp proper?(list), do: is_list(list) and not List.improper?(list)

  # An operation names a receipt, or an operation before it that reserves one.
  defp ref?({:op, of}, at), do: result?(of, at, [:reserve, :reserve_up_to])
  defp ref?(ref, _at), do: is_reference(ref)

  defp result?(of, {ops, index}, names),
    do: is_size(of) and of < index and elem(elem(ops, of), 0) in names

  defp invalid({op, kind, bytes, holder}, _at) when op in [:reserve, :reserve_up_to] do
    cond do
      not is_size(bytes) -> :invalid_size
      not Resources.kind?(kind) -> :invalid_kind
      not is_pid(holder) -> :stale
      true -> nil
    end
  end

  defp invalid({:commit, ref, bytes}, at) do
    cond do
      not is_size(bytes) -> :invalid_size
      not ref?(ref, at) -> :stale
      true -> nil
    end
  end

  defp invalid({:commit_response, ref, bytes, copy}, at) do
    cond do
      not is_size(bytes) or not is_size(copy) -> :invalid_size
      copy > bytes -> :invalid_response_charge
      not ref?(ref, at) -> :stale
      true -> nil
    end
  end

  defp invalid({:funding, credit}, at), do: invalid({:funding, credit, self()}, at)

  defp invalid({:funding, credit, holder}, at) do
    if is_pid(holder) and Funding.capsule?(credit, &ref?(&1, at)) and
         unavailable?(credit.unavailable, at),
       do: nil,
       else: :unfunded
  end

  defp invalid(_op, _at), do: :stale

  defp unavailable?({:shortfall, base, maximum, of}, at),
    do: is_size(base) and is_size(maximum) and result?(of, at, [:reserve_up_to])

  defp unavailable?(value, _at), do: is_size(value)

  defp step(state, _context, [], results, _reserved), do: {{:ok, Enum.reverse(results)}, state}

  defp step(state, context, [op | ops], results, reserved) do
    case operate(state, context, op, Enum.reverse(results)) do
      {{:ok, result}, state, receipt} ->
        reserved = if receipt, do: [receipt | reserved], else: reserved
        step(state, context, ops, [result | results], reserved)

      {{:error, _} = error, state} ->
        {error, compensate(state, reserved)}
    end
  end

  defp operate(state, context, {:reserve, kind, bytes, holder}, _results) do
    if live?(holder) do
      reserve(
        state,
        Resources.reserve(
          ResourceManager.ledger(state),
          context.arena,
          context.lease,
          kind,
          bytes,
          holder
        )
      )
    else
      {{:error, :stale}, state}
    end
  end

  defp operate(state, %{work?: true} = context, {:reserve_up_to, kind, maximum, holder}, _results) do
    if live?(holder) do
      state = ResourceManager.make_room(state, context.arena, kind, maximum)

      operation =
        Resources.reserve_up_to(
          ResourceManager.ledger(state),
          context.arena,
          context.lease,
          kind,
          maximum,
          holder
        )

      case ResourceManager.transition(state, operation) do
        {{:ok, receipt, capacity}, state} -> {{:ok, {receipt, capacity}}, state, receipt}
        {error, state} -> {error, state}
      end
    else
      {{:error, :stale}, state}
    end
  end

  defp operate(state, context, {:commit, ref, bytes}, results) do
    plain(state, Resources.commit(state.resources, resolve(ref, results), context.lease, bytes))
  end

  defp operate(state, context, {:commit_response, ref, bytes, copy}, results) do
    plain(
      state,
      Resources.commit_response(
        state.resources,
        resolve(ref, results),
        context.lease,
        bytes,
        copy
      )
    )
  end

  defp operate(state, context, {:funding, credit}, results),
    do: operate(state, context, {:funding, credit, context.worker}, results)

  defp operate(state, %{work?: true} = context, {:funding, credit, holder}, results) do
    credit = %{
      credit
      | retained: resolve_all(credit.retained, results),
        backing: resolve_all(credit.backing, results),
        overlap: resolve(credit.overlap, results),
        unavailable: unavailable(credit.unavailable, results)
    }

    case Funding.validate(state.resources, credit, context.lease, holder) do
      {:ok, funding} -> {{:ok, funding}, state, nil}
      error -> {error, state}
    end
  end

  defp operate(state, _context, _op, _results), do: {{:error, :stale}, state}

  defp reserve(state, operation) do
    case ResourceManager.transition(state, operation) do
      {{:ok, receipt}, state} -> {{:ok, receipt}, state, receipt}
      {error, state} -> {error, state}
    end
  end

  defp plain(state, operation) do
    case ResourceManager.transition(state, operation) do
      {:ok, state} -> {{:ok, :ok}, state, nil}
      {error, state} -> {error, state}
    end
  end

  defp resolve({:op, index}, results) when is_size(index) do
    case Enum.at(results, index) do
      {receipt, _capacity} -> receipt
      receipt -> receipt
    end
  end

  defp resolve(ref, _results), do: ref

  defp resolve_all(refs, results), do: Enum.map(refs, &resolve(&1, results))

  # `Funding.validate/4` rejects what is not a size.
  defp unavailable({:shortfall, base, maximum, index}, results) do
    {_receipt, capacity} = Enum.at(results, index)
    base + maximum - capacity
  end

  defp unavailable(value, _results), do: value

  defp compensate(state, reserved) do
    Enum.reduce(reserved, state, fn receipt, state ->
      case Resources.receipt(state.resources, receipt) do
        %{holders: holders} ->
          Enum.reduce(Map.keys(holders), state, &release_holder(&2, receipt, &1))

        nil ->
          state
      end
    end)
  end

  defp live?(holder), do: is_pid(holder) and Process.alive?(holder)
end

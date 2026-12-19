defmodule Crawler.Store.SourceManager.Eviction do
  @moduledoc false

  alias Crawler.Frontier.Ring
  alias Crawler.Store.Holds
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Scheduler
  alias Crawler.Store.SourceManager.Core

  # Rows that one relief visits.
  @relief 8
  # Sources that one turn gives up, and that it finds in use, at most.
  @evictions 64
  @misses 8
  # Caches that one turn looks at. It goes on where the last turn ended.
  @look 64
  @staged_host 1_024
  # Sources that one turn looks at when nothing else can help.
  @scan 256

  def relieve(state, run) do
    case state.resources.runs[run] do
      nil -> state
      record -> relieve_run(state, run, record)
    end
  end

  def make_room(state, run, bytes) do
    {domain, missing} = shortage(run, Core.capacity(state, run), bytes, bytes)
    {found, short, state} = relieve_for(state, domain, missing)

    state = if found == :more, do: state, else: elem(evict_sources(state, domain, short), 1)
    more? = found == :more or due(state, domain, missing) > 0
    {if(more?, do: :more, else: :done), state}
  end

  def relieve_wait(state, run) do
    free = Core.capacity(state, run)
    limit = state.resources.limit
    own = with %{limit: own} <- state.resources.runs[run], do: own
    own = own || limit
    domain = if free.run - div(own, 2) < free.global - div(limit, 2), do: run, else: :store

    if 2 * free.global < limit or 2 * free.run < own do
      relieve_wait_in(state, domain, div(limit, 8))
    else
      {false, state}
    end
  end

  def release_unused(state, 0), do: state

  def release_unused(state, remaining) do
    case Scheduler.take_unused(state.scheduler) do
      :empty ->
        state

      {:ok, id, unused?, scheduler} ->
        state = %{state | scheduler: scheduler}
        state = if unused?, do: drop_unused(state, id), else: state
        release_unused(state, remaining - 1)
    end
  end

  def staged_source(
        state,
        %{run: run, operation: operation, head: head} = staged,
        _representation_id \\ nil
      ) do
    with %{failure: nil, epoch: epoch, helper: %{staged: %{^operation => plan}}} <-
           state.exports[run] do
      {:ok, %{epoch: epoch, plan: plan, head: head}, Map.get(staged, :witness)}
    else
      _ -> :error
    end
  end

  def give_up(state, domain, key) do
    case give_up_caches(state, domain) do
      {true, state} -> {:freed, %{state | source_scan: nil}}
      {false, state} -> give_up_sources(state, domain, key)
    end
  end

  # The sources stay while there are caches to give up.
  defp relieve_run(state, run, record) do
    case relieve_caches(state, run, pressure(state, run, record, 2)) do
      {true, state} -> state
      {false, state} -> trim(state, run)
    end
  end

  defp relieve_caches(state, run, pressure) do
    kept = Ring.size(state.source_cache_order)
    state = relieve(state, run, pressure, @relief)
    {Ring.size(state.source_cache_order) < kept, state}
  end

  # Small growth that cannot wait needs room before the budget is full.
  defp trim(state, run) do
    limit = state.resources.limit
    free = Core.capacity(state, run)
    run_limit = state.resources.runs[run].limit
    {domain, missing} = shortage(run, free, div(limit, 4), div(run_limit, 4))

    case relieve_for(state, domain, missing) do
      {:more, _short, state} -> state
      {:done, short, state} -> elem(evict_sources(state, domain, short), 1)
    end
  end

  # What caches that have been given up have still to refund.
  defp due(_state, _domain, short) when short <= 0, do: 0

  defp due(%{source_cache_scheduled?: false, source_cache_refund_scheduled?: false}, _, _),
    do: 0

  defp due(state, domain, _short) do
    rows = for {_id, {run, bytes}} <- state.source_cache_due, in?(run, domain), do: bytes
    runs = for {run, bytes} <- state.source_cache_run_refunds, in?(run, domain), do: bytes

    receipts =
      for {ref, _} <- state.source_cache_releases.members,
          %{run: run} <- [Resources.receipt(state.resources, ref)],
          in?(run, domain),
          do: receipt_refund(state, ref, [])

    common = if domain == :store, do: state.source_cache_refund, else: 0
    Enum.sum(rows) + Enum.sum(runs) + Enum.sum(receipts) + common
  end

  defp in?(run, domain), do: domain == :store or run === domain

  defp relieve_for(state, _domain, missing) when missing <= 0, do: {:done, missing, state}

  defp relieve_for(state, domain, missing) do
    size = Ring.size(state.source_cache_order)
    left = min(Map.get(state.source_cache_looks, domain, size), size)
    looked = min(left, @look)
    short = missing - due(state, domain, missing)
    {short, state} = relieve_for(state, domain, short, looked)
    looks = state.source_cache_looks

    if short > 0 and left > looked,
      do: {:more, short, %{state | source_cache_looks: Map.put(looks, domain, left - looked)}},
      else: {:done, short, %{state | source_cache_looks: Map.delete(looks, domain)}}
  end

  defp relieve_for(state, _domain, short, left) when short <= 0 or left == 0, do: {short, state}

  defp relieve_for(state, domain, short, left) do
    case Ring.take(state.source_cache_order) do
      :empty ->
        {short, state}

      {:ok, id, order} ->
        row = state.source_caches[id]
        state = %{state | source_cache_order: order}

        if Core.idle?(row) and in?(row.run, domain) do
          next_short = short - cache_refund(state, row)
          relieve_for(evict(state, id, row), domain, next_short, left - 1)
        else
          relieve_for(keep_cache(state, id), domain, short, left - 1)
        end
    end
  end

  defp keep_cache(state, id),
    do: %{state | source_cache_order: Ring.put(state.source_cache_order, id)}

  # What a row refunds when it goes: its own charge, and what nothing else holds.
  defp cache_refund(state, row) do
    Enum.reduce(row.receipts, row.charge, fn ref, bytes ->
      bytes + receipt_refund(state, ref, [:source_cache])
    end)
  end

  defp receipt_refund(state, ref, kinds) do
    held = state.holds.receipts |> Map.get(ref, %{}) |> Map.keys()

    case Resources.receipt(state.resources, ref) do
      %{actual: bytes, metadata: metadata, holders: holders}
      when is_integer(bytes) and map_size(holders) == 1 and is_map_key(holders, self()) and
             held == kinds ->
        bytes + metadata + holders[self()].metadata

      _ ->
        0
    end
  end

  # Sources go when all caches have been looked at, and what they refund does not do.
  defp relieve_wait_in(state, domain, bytes) do
    caches = Ring.size(state.source_cache_order)
    {found, short, state} = relieve_for(state, domain, bytes)

    cond do
      Ring.size(state.source_cache_order) < caches -> {true, state}
      found == :more -> {false, state}
      true -> evict_sources(state, domain, short)
    end
  end

  # What the run frees counts for the Store too.
  defp shortage(run, free, global, own) do
    domain = if free.run < own, do: run, else: :store
    {domain, max(global - free.global, own - free.run)}
  end

  defp drop_unused(state, id) do
    case state.scheduler.representations[id] do
      %{status: :ready, source: %{receipt: ref} = source} ->
        %{run: run} = Resources.receipt(state.resources, ref)
        staged = staged(state, run, id, source)
        if staged == :pending, do: state, else: drop_source(state, id, source, staged)

      %{status: :private} ->
        {source, scheduler} = Scheduler.evict_source(state.scheduler, id)
        Core.release_source(%{state | scheduler: scheduler}, source)
    end
  end

  defp evict_sources(state, domain, bytes),
    do: evict_sources(state, domain, bytes, @evictions, @misses, false)

  defp evict_sources(state, _domain, bytes, evictions, misses, evicted?)
       when bytes <= 0 or evictions <= 0 or misses <= 0,
       do: {evicted?, state}

  defp evict_sources(state, domain, bytes, evictions, misses, evicted?) do
    case Scheduler.take_oldest_source(state.scheduler) do
      :empty ->
        {evicted?, state}

      {:ok, id, scheduler} ->
        case evict_source(%{state | scheduler: scheduler}, id, domain) do
          {:ok, freed, state} ->
            evict_sources(state, domain, bytes - freed, evictions - 1, misses, true)

          {:kept, state} ->
            evict_sources(state, domain, bytes, evictions, misses - 1, evicted?)
        end
    end
  end

  # A job that still has a use for it puts it back when it ends. A page that a store
  # keeps holds the body for as long as it stays.
  defp evict_source(state, id, domain) do
    with %{status: status, source: %{receipt: ref} = source} <-
           state.scheduler.representations[id],
         true <- status == :ready or Scheduler.yielded?(state.scheduler, id),
         true <- Scheduler.idle_source?(state.scheduler, id),
         true <- Holds.count(state.holds, ref, :page) == 0,
         %{run: run, actual: bytes} = receipt <- Resources.receipt(state.resources, ref) do
      staged = if status == :ready, do: staged(state, run, id, source)

      if (domain == :store or domain === run) and staged != :pending and
           idle_receipt?(state, source, receipt),
         do: {:ok, bytes, drop_source(state, id, source, staged)},
         else: {:kept, %{state | scheduler: Scheduler.keep_source(state.scheduler, id)}}
    else
      _ -> {:kept, state}
    end
  end

  # Nothing but the representation, and its caches, holds the body.
  defp idle_receipt?(state, source, receipt) do
    Map.keys(receipt.holders) == [self()] and
      state.holds.receipts
      |> Map.get(source.receipt, %{})
      |> Map.keys()
      |> Enum.all?(&(&1 in [:source, :source_cache])) and
      idle_caches?(state, source)
  end

  defp idle_caches?(state, %{lexical: id}) when is_map_key(state.source_caches, id),
    do: Core.idle?(state.source_caches[id])

  defp idle_caches?(_state, _source), do: true

  defp drop_source(state, id, %{receipt: ref} = source, staged) do
    {_source, scheduler} = Scheduler.evict_source(state.scheduler, id, staged)
    state = %{state | scheduler: scheduler, holds: Holds.drop(state.holds, ref, :source)}
    state = state |> Core.retire_source(source) |> ResourceManager.release_owner(ref)
    if staged, do: charge_staged(state, staged), else: state
  end

  defp charge_staged(state, %{run: run, bytes: bytes}) do
    state = %{state | source_cache_bytes: state.source_cache_bytes + bytes}
    Core.account_run(state, run, bytes)
  end

  # What a job needs to read the response from the stage of its archive. An archive
  # has one version of a response, so one that it has staged is not requested again.
  defp staged(state, run, id, source) do
    with %{failure: nil, helper: %{manifest: manifest, staged: plans}} <- state.exports[run],
         %{source_handle: operation} <- manifest.responses[id] do
      case plans[operation] do
        %{} -> staged_response(run, operation, source)
        nil -> :pending
      end
    else
      _ -> nil
    end
  end

  defp staged_response(run, operation, source) do
    head = :erlang.term_to_binary(%{source.value | body: nil})
    witness = raw_witness(source.value)
    bytes = @staged_host + byte_size(head) + witness_bytes(witness)
    %{run: run, operation: operation, head: head, witness: witness, bytes: bytes}
  end

  defp raw_witness(%{private: %{crawler_source_witness: %{} = physical} = private}) do
    %{
      source_revision: Map.get(private, :crawler_source_revision),
      physical_final_url: detach_binary(Map.get(private, :crawler_url)),
      physical_witness: detach_witness(physical)
    }
  end

  defp raw_witness(_response), do: nil

  defp detach_witness(
         %{digest: digest, content_type: content_type, final_url: final_url} = physical
       ) do
    %{
      physical
      | digest: detach_binary(digest),
        content_type: detach_binary(content_type),
        final_url: detach_binary(final_url)
    }
  end

  defp detach_binary(value) when is_binary(value) do
    if :binary.referenced_byte_size(value) > byte_size(value),
      do: :binary.copy(value),
      else: value
  end

  defp detach_binary(value), do: value

  defp witness_bytes(%{
         physical_final_url: raw_url,
         physical_witness: %{digest: digest, content_type: content_type, final_url: final_url}
       }) do
    binary_bytes(raw_url) + binary_bytes(digest) + binary_bytes(content_type) +
      binary_bytes(final_url)
  end

  defp witness_bytes(_witness), do: 0

  defp binary_bytes(value) when is_binary(value), do: byte_size(value)
  defp binary_bytes(_value), do: 0

  defp relieve(state, _run, :none, _left), do: state
  defp relieve(state, _run, _pressure, 0), do: state

  defp relieve(state, run, pressure, left) do
    case Ring.take(state.source_cache_order) do
      :empty ->
        state

      {:ok, id, order} ->
        row = state.source_caches[id]
        state = %{state | source_cache_order: order}

        state =
          if Core.idle?(row) and (pressure == :store or row.run == run),
            do: evict(state, id, row),
            else: %{state | source_cache_order: Ring.put(order, id)}

        relieve(state, run, pressure, left - 1)
    end
  end

  defp give_up_sources(state, domain, key) do
    size = Ring.size(state.scheduler.sources)

    left =
      case state.source_scan do
        {^key, left} -> min(left, size)
        _ -> size
      end

    looked = min(left, @scan)
    limit = state.resources.limit
    {sources?, state} = evict_sources(state, domain, limit, looked, looked, false)

    cond do
      sources? -> {:freed, %{state | source_scan: nil}}
      left > looked -> {:more, %{state | source_scan: {key, left - looked}}}
      true -> {:none, %{state | source_scan: nil}}
    end
  end

  defp give_up_caches(state, domain) do
    idle =
      for {id, row} <- state.source_caches,
          Core.idle?(row) and (domain == :store or row.run === domain),
          do: {id, row}

    state =
      Enum.reduce(idle, state, fn {id, row}, state ->
        order = Ring.delete(state.source_cache_order, id)
        evict(%{state | source_cache_order: order}, id, row)
      end)

    {idle != [], state}
  end

  # Whether less than the `share`th part of a budget is free.
  defp pressure(state, run, record, share) do
    free = Core.capacity(state, run)

    cond do
      share * free.global < state.resources.limit -> :store
      share * free.run < record.limit -> run
      true -> :none
    end
  end

  # The representation forgets the cache first, so a reader that comes while the
  # cache drains works without one.
  defp evict(state, id, row) do
    due = Map.put(state.source_cache_due, id, {row.run, cache_refund(state, row)})
    state = %{state | source_cache_due: due}
    representations = state.scheduler.representations

    representations =
      case representations[row.representation] do
        %{source: %{lexical: ^id} = source} = record ->
          record = %{record | source: Map.delete(source, :lexical)}
          Map.put(representations, row.representation, record)

        _ ->
          representations
      end

    Core.retire_source(
      %{state | scheduler: %{state.scheduler | representations: representations}},
      %{lexical: id}
    )
  end
end

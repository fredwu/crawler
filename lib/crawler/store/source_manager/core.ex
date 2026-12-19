defmodule Crawler.Store.SourceManager.Core do
  @moduledoc false

  alias Crawler.Frontier.Ring
  alias Crawler.Store.Holds
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  @root_host 4096
  @slot_host 16_384
  @waiter_host 1024
  @lease_host 4096

  def root_host, do: @root_host
  def slot_host, do: @slot_host
  def waiter_host, do: @waiter_host
  def lease_host, do: @lease_host

  def decode_context(opts), do: %{content_type: opts[:content_type], headers: opts[:headers]}

  def charge(cache, root, links) do
    root + cache.metadata_bytes +
      :gb_trees.size(cache.slots) * @slot_host + :gb_trees.size(cache.waiters) * @waiter_host +
      Ring.size(links) * @lease_host
  end

  def row_charge(row) do
    charge(row.cache, row.root_charge, row.links) +
      if(row.decoded, do: row.decoded.metadata_bytes, else: 0)
  end

  def update(state, id, callback) do
    case state.source_caches[id] do
      nil -> state
      row -> %{state | source_caches: Map.put(state.source_caches, id, callback.(row))}
    end
  end

  def idle?(row) do
    not row.retired? and Ring.size(row.links) == 0 and Ring.size(row.ended) == 0 and
      :gb_trees.is_empty(row.cache.requests) and idle_decoded?(row.decoded)
  end

  def execution_ended(state, lease) do
    if Map.has_key?(state.source_cache_leases, lease),
      do: enqueue(state, {:lease, lease}),
      else: state
  end

  def retire_source(state, %{lexical: id}) do
    state |> update(id, &%{&1 | retired?: true}) |> schedule(id)
  end

  def retire_source(state, _source), do: state

  def release_source(state, %{receipt: ref} = source) do
    state = %{state | holds: Holds.drop(state.holds, ref, :source)}
    state |> retire_source(source) |> defer_release(ref)
  end

  def release_source(state, %{staged: %{run: run, bytes: bytes}}),
    do: account_run(state, run, -bytes)

  def capacity(state, {scope, generation} = run) do
    options = ResourceManager.options(state, %{scope: scope, generation: generation})
    Resources.capacity(state.resources, run, options)
  end

  def transfer(state, _opts, 0), do: {:ok, state}
  def transfer(_state, nil, _bytes), do: {:error, :cleanup_growth}

  def transfer(state, opts, bytes) do
    case state.executions[opts.execution_lease] do
      %{arena: arena} ->
        case ResourceManager.transition(
               state,
               Resources.transfer_external(
                 ResourceManager.ledger(state),
                 arena,
                 opts.execution_lease,
                 bytes
               )
             ) do
          {:ok, state} ->
            {:ok, %{state | source_cache_bytes: state.source_cache_bytes + bytes}}

          {error, state} ->
            {ResourceManager.credit_reply(state, error, opts.execution_lease), state}
        end

      _ ->
        {:error, :stale}
    end
  end

  def reserve_workspace(state, _opts, 0), do: {:ok, nil, state}
  def reserve_workspace(state, nil, _bytes), do: {{:error, :cleanup_workspace}, state}

  def reserve_workspace(state, opts, bytes) do
    case state.executions[opts.execution_lease] do
      %{arena: arena, worker: worker} ->
        with {{:ok, receipt}, resources, reserved} <-
               Resources.reserve(
                 ResourceManager.ledger(state),
                 arena,
                 opts.execution_lease,
                 :scratch,
                 bytes,
                 self()
               ),
             {:ok, resources, adopted} <- Resources.adopt(resources, receipt, self()) do
          {_, state} = ResourceManager.transition(state, {:ok, resources, reserved ++ adopted})

          state = %{
            state
            | source_cache_workspaces: Map.put(state.source_cache_workspaces, receipt, worker)
          }

          {:ok, receipt, state}
        else
          {error, _virtual, _effects} ->
            {ResourceManager.credit_reply(state, error, opts.execution_lease), state}
        end

      _ ->
        {{:error, :stale}, state}
    end
  end

  def defer_workspace(state, nil), do: state
  def defer_workspace(state, ref), do: defer_release(state, ref)

  def independent(resources, arena, lease, kind, bytes, copy) do
    with {{:ok, ref}, resources, effects} <-
           Resources.reserve(resources, arena, lease, kind, bytes, self()),
         {:ok, resources, committed} <- commit_independent(resources, ref, lease, bytes, copy) do
      {{:ok, ref}, resources, effects ++ committed}
    end
  end

  def account_run(state, run, delta) when delta < 0 do
    state = %{
      state
      | source_cache_run_refunds:
          Map.update(state.source_cache_run_refunds, run, -delta, &(&1 - delta)),
        source_cache_refund_runs: Ring.put(state.source_cache_refund_runs, run)
    }

    defer_refund(state, 0)
  end

  def account_run(state, run, delta) do
    bytes = Map.get(state.source_cache_run_bytes, run, 0) + delta

    runs =
      if bytes == 0,
        do: Map.delete(state.source_cache_run_bytes, run),
        else: Map.put(state.source_cache_run_bytes, run, bytes)

    %{state | source_cache_run_bytes: runs}
  end

  def schedule(state, id), do: enqueue(state, {:cache, id})

  def enqueue(state, item) do
    schedule_pending(%{state | source_cache_pending: Ring.put(state.source_cache_pending, item)})
  end

  def schedule_pending(state) do
    if Ring.size(state.source_cache_pending) > 0 and not state.source_cache_scheduled? do
      send(self(), :source_cache_pending)
      %{state | source_cache_scheduled?: true}
    else
      state
    end
  end

  def defer_release(state, ref) do
    defer_refund(%{state | source_cache_releases: Ring.put(state.source_cache_releases, ref)}, 0)
  end

  def defer_refund(state, bytes) when bytes >= 0 do
    if not state.source_cache_refund_scheduled?, do: send(self(), :source_cache_refund)

    %{
      state
      | source_cache_refund: state.source_cache_refund + bytes,
        source_cache_refund_scheduled?: true
    }
  end

  def obligation?(row, lease) do
    :gb_trees.is_defined(lease, row.cache.leases) or decoded_obligation?(row.decoded, lease)
  end

  def remove_link(state, id, row, lease),
    do: {unlink(state, id, lease), %{row | links: Ring.delete(row.links, lease)}}

  def unlink(state, id, lease) do
    ring = state.source_cache_leases |> Map.get(lease, Ring.new()) |> Ring.delete(id)

    leases =
      if Ring.size(ring) == 0,
        do: Map.delete(state.source_cache_leases, lease),
        else: Map.put(state.source_cache_leases, lease, ring)

    state = %{state | source_cache_leases: leases}

    if not Map.has_key?(state.executions, lease) and Ring.size(ring) > 0,
      do: enqueue(state, {:lease, lease}),
      else: state
  end

  def maybe_unlink(state, id, lease) do
    row = state.source_caches[id]

    if obligation?(row, lease) do
      state
    else
      {state, row} = remove_link(state, id, row, lease)
      next = %{row | charge: row_charge(row)}
      old = state.source_caches[id]
      state = update(state, id, fn _ -> next end)
      account_run(state, row.run, next.charge - old.charge)
    end
  end

  defp idle_decoded?(nil), do: true
  defp idle_decoded?(root), do: is_nil(root.producer) and :gb_trees.is_empty(root.waiters)

  defp commit_independent(resources, ref, lease, bytes, nil),
    do: Resources.commit(resources, ref, lease, bytes)

  defp commit_independent(resources, ref, lease, bytes, copy),
    do: Resources.commit_response(resources, ref, lease, bytes, copy)

  defp decoded_obligation?(nil, _lease), do: false

  defp decoded_obligation?(root, lease) do
    token_lease?(root.producer, lease) or token_lease?(root.published_token, lease) or
      :gb_trees.is_defined(lease, root.waiters)
  end

  defp token_lease?(nil, _lease), do: false
  defp token_lease?({_, _, lease, _}, lease), do: true
  defp token_lease?(_, _), do: false
end

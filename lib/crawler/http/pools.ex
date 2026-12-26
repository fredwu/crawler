defmodule Crawler.HTTP.Pools do
  @moduledoc false

  # Owns the connection pools of `Crawler.HTTP`, one for each origin and set of pool
  # options. A request leases its pool. A pool without a lease stops after its idle time,
  # or when a new pool needs its place. A pool in use never stops for either reason.

  use GenServer

  @finch Crawler.HTTP.Finch
  @supervisor Crawler.HTTP.PoolSupervisor
  @idle_time 60_000

  def finch, do: @finch
  def supervisor, do: @supervisor
  def idle_time, do: @idle_time

  def start_link(options) do
    {name, options} = Keyword.pop(options, :name, __MODULE__)
    GenServer.start_link(__MODULE__, options, name: name)
  end

  @doc """
  Calls `fun` with the leased pool for `pool` and `options`. The tag of the leased pool is
  its own. It is `{:error, reason}` when there is no pool.
  """
  def lease(pool, options, fun, server \\ __MODULE__) do
    case call(server, {:lease, pool, options}) do
      {:ok, lease, pool} ->
        try do
          fun.(pool)
        after
          call(server, {:release, lease})
        end

      {:raise, exception} ->
        raise exception

      {:error, _reason} = error ->
        error
    end
  end

  defp call(server, message) do
    GenServer.call(server, message, :infinity)
  catch
    :exit, _reason -> {:error, :pool_not_available}
  end

  @impl true
  def init(options) do
    {:ok, %{max: Keyword.fetch!(options, :max), pools: %{}, leases: %{}}}
  end

  @impl true
  def handle_call({:lease, pool, options}, {caller, _tag}, state) do
    key = {pool, options}

    case state.pools do
      %{^key => entry} -> grant(state, key, entry, caller)
      _none -> state |> make_place() |> start(key, caller)
    end
  end

  # An earlier server can have granted the lease.
  def handle_call({:release, lease}, _from, state) do
    if is_map_key(state.leases, lease), do: Process.demonitor(lease, [:flush])
    {:reply, :ok, release(state, lease)}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, pid, _reason}, state) do
    if is_map_key(state.leases, monitor) do
      {:noreply, release(state, monitor)}
    else
      pools = Map.reject(state.pools, fn {_key, entry} -> entry.pid == pid end)
      {:noreply, %{state | pools: pools}}
    end
  end

  def handle_info({:idle, key, since}, state) do
    case state.pools do
      %{^key => %{idle: %{since: ^since}}} -> {:noreply, stop(state, key)}
      _used_since -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp start(%{pools: pools, max: max} = state, _key, _caller) when map_size(pools) >= max,
    do: {:reply, {:error, :pool_exhausted}, state}

  # A tag of its own keeps a new pool apart from the registration of a stopped one.
  defp start(state, {pool, options} = key, caller) do
    {idle_time, options} = Keyword.pop(options, :pool_max_idle_time, @idle_time)
    pool = %{pool | tag: make_ref()}
    child = Finch.Pool.child_spec([finch: @finch, pool: pool] ++ options)

    case DynamicSupervisor.start_child(@supervisor, %{child | restart: :temporary}) do
      {:ok, pid} ->
        Process.monitor(pid)
        grant(state, key, %{pool: pool, pid: pid, leases: 0, idle_time: idle_time}, caller)

      _error ->
        {:reply, {:error, :pool_not_available}, state}
    end
  rescue
    exception -> {:reply, {:raise, exception}, state}
  catch
    :exit, _reason -> {:reply, {:error, :pool_not_available}, state}
  end

  defp grant(state, key, entry, caller) do
    lease = Process.monitor(caller)
    entry = entry |> wake() |> Map.update!(:leases, &(&1 + 1))
    leases = Map.put(state.leases, lease, {key, entry.pool})
    pools = Map.put(state.pools, key, entry)
    {:reply, {:ok, lease, entry.pool}, %{state | leases: leases, pools: pools}}
  end

  defp wake(entry) do
    if timer = entry[:idle][:timer], do: Process.cancel_timer(timer)
    Map.put(entry, :idle, nil)
  end

  defp release(state, lease) do
    {released, leases} = Map.pop(state.leases, lease)
    state = %{state | leases: leases}

    with {key, pool} <- released,
         %{^key => %{pool: ^pool} = entry} <- state.pools do
      put_in(state.pools[key], rest(%{entry | leases: entry.leases - 1}, key))
    else
      _gone -> state
    end
  end

  defp rest(%{leases: 0} = entry, key) do
    since = System.unique_integer([:monotonic])

    timer =
      if entry.idle_time != :infinity,
        do: Process.send_after(self(), {:idle, key, since}, entry.idle_time)

    %{entry | idle: %{since: since, timer: timer}}
  end

  defp rest(entry, _key), do: entry

  defp make_place(%{pools: pools, max: max} = state) when map_size(pools) < max, do: state

  defp make_place(state) do
    case for {key, %{idle: %{since: since}}} <- state.pools, do: {since, key} do
      [] -> state
      idle -> stop(state, idle |> Enum.min_by(&elem(&1, 0)) |> elem(1))
    end
  end

  # The end of a TLS connection can wait for its peer, and the other requests must not.
  defp stop(state, key) do
    {entry, pools} = Map.pop!(state.pools, key)
    wake(entry)
    spawn(fn -> stop_pool(entry.pool) end)
    %{state | pools: pools}
  end

  defp stop_pool(pool) do
    Finch.stop_pool(@finch, pool)
  catch
    :exit, _reason -> :ok
  end
end

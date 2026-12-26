defmodule Crawler.HTTP.Pools do
  @moduledoc false

  # Owns the connection pools of `Crawler.HTTP`, one for each origin and set of pool
  # options. A request leases its pool. A pool without a lease stops after its idle time,
  # or when a new pool needs its place. A pool in use never stops for either reason.
  #
  # A pool that stops keeps its place until its supervisor is down, which Finch makes
  # certain: each worker of the pool gets 5 seconds to close its connections. A lease that
  # needs the place waits for it, up to a limit of its own. Open pools and pools that wait
  # to start never exceed `:max` together, so there is a place to come for each of them.

  use GenServer

  @finch Crawler.HTTP.Finch
  @supervisor Crawler.HTTP.PoolSupervisor
  @idle_time 60_000

  # A longer delay can be more than a BEAM timer accepts.
  @max_delay 4_294_967_295

  def finch, do: @finch
  def supervisor, do: @supervisor
  def idle_time, do: @idle_time

  def start_link(options) do
    {name, options} = Keyword.pop(options, :name, __MODULE__)
    GenServer.start_link(__MODULE__, options, name: name)
  end

  @doc """
  Calls `fun` with the leased pool for `pool` and `options`. The tag of the leased pool is
  its own. It is `{:error, reason}` when there is no pool, also when a new one does not
  get a place within `limit` milliseconds.
  """
  def lease(pool, options, limit, fun, server \\ __MODULE__) do
    limit = if is_integer(limit), do: limit |> max(0) |> min(@max_delay), else: :infinity

    case call(server, {:lease, pool, options, limit}) do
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

  # The server ends each wait. If the caller did, it could get a lease that it never gives
  # back.
  defp call(server, message) do
    GenServer.call(server, message, :infinity)
  catch
    :exit, _reason -> {:error, :pool_not_available}
  end

  @impl true
  def init(options) do
    max = Keyword.fetch!(options, :max)
    {:ok, %{max: max, pools: %{}, closing: MapSet.new(), waiting: [], leases: %{}}}
  end

  @impl true
  def handle_call({:lease, pool, options, limit}, from, state) do
    key = {pool, options}

    if is_map_key(state.pools, key) do
      {:noreply, grant(request(from), state, key)}
    else
      case admit(state, key) do
        {:ok, state} -> {:noreply, state |> wait(key, request(from), limit) |> serve()}
        refusal -> {:reply, refusal, state}
      end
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
      state = forget(state, monitor)
      {ended, pools} = Map.split_with(state.pools, fn {_key, entry} -> entry.pid == pid end)
      Enum.each(ended, fn {_key, entry} -> cancel_timer(entry.idle) end)
      {:noreply, serve(%{state | pools: pools, closing: MapSet.delete(state.closing, pid)})}
    end
  end

  def handle_info({:idle, key, since}, state) do
    case state.pools do
      %{^key => %{idle: %{since: ^since}}} -> {:noreply, stop(state, key)}
      _used_since -> {:noreply, state}
    end
  end

  def handle_info({:give_up, monitor}, state) do
    for {_key, _new, requests} <- state.waiting,
        %{monitor: ^monitor} = request <- requests,
        do: refuse(request, :pool_exhausted)

    {:noreply, forget(state, monitor)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Its monitor is the lease that the request gets.
  defp request({caller, _tag} = from),
    do: %{from: from, monitor: Process.monitor(caller), timer: nil}

  # Puts a pool that is to start in the queue, once for all requests that need it.
  defp admit(state, key) do
    if List.keymember?(state.waiting, key, 0) do
      {:ok, state}
    else
      with {:ok, new} <- new_pool(key),
           {:ok, state} <- make_place(state),
           do: {:ok, %{state | waiting: state.waiting ++ [{key, new, []}]}}
    end
  end

  # A tag of its own keeps a new pool apart from the registration of a stopped one.
  defp new_pool({pool, options}) do
    {idle_time, options} = Keyword.pop(options, :pool_max_idle_time, @idle_time)
    idle_time = check_idle_time(idle_time)
    pool = %{pool | tag: make_ref()}
    child = Finch.Pool.child_spec([finch: @finch, pool: pool] ++ options)
    {:ok, %{pool: pool, idle_time: idle_time, child: %{child | restart: :temporary}}}
  rescue
    exception -> {:raise, exception}
  end

  defp check_idle_time(:infinity), do: :infinity
  defp check_idle_time(time) when is_integer(time) and time >= 0, do: min(time, @max_delay)

  defp check_idle_time(other) do
    raise ArgumentError,
          "invalid value for :pool_max_idle_time option: " <>
            "expected non-negative integer or :infinity, got: #{inspect(other)}"
  end

  defp make_place(%{pools: pools, waiting: waiting, max: max} = state)
       when map_size(pools) + length(waiting) < max,
       do: {:ok, state}

  defp make_place(state) do
    case for {key, %{idle: %{since: since}}} <- state.pools, do: {since, key} do
      [] -> {:error, :pool_exhausted}
      idle -> {:ok, stop(state, idle |> Enum.min_by(&elem(&1, 0)) |> elem(1))}
    end
  end

  defp wait(state, key, request, limit) do
    timer =
      if limit != :infinity,
        do: Process.send_after(self(), {:give_up, request.monitor}, limit)

    {key, new, requests} = List.keyfind!(state.waiting, key, 0)
    waiting = {key, new, [%{request | timer: timer} | requests]}
    %{state | waiting: List.keyreplace(state.waiting, key, 0, waiting)}
  end

  defp forget(state, monitor) do
    for {_key, _new, requests} <- state.waiting,
        %{monitor: ^monitor} = request <- requests,
        do: cancel_timer(request)

    waiting =
      for {key, new, requests} <- state.waiting,
          left = Enum.reject(requests, &(&1.monitor == monitor)),
          left != [],
          do: {key, new, left}

    %{state | waiting: waiting}
  end

  defp serve(%{waiting: [{key, new, requests} | waiting]} = state) do
    if map_size(state.pools) + MapSet.size(state.closing) < state.max,
      do: %{state | waiting: waiting} |> start(key, new, Enum.reverse(requests)) |> serve(),
      else: state
  end

  defp serve(state), do: state

  defp start(state, key, new, requests) do
    case start_child(new.child) do
      {:ok, pid} ->
        Process.monitor(pid)
        entry = %{pool: new.pool, pid: pid, leases: 0, idle_time: new.idle_time, idle: nil}
        Enum.reduce(requests, put_in(state.pools[key], entry), &grant(&1, &2, key))

      _error ->
        Enum.each(requests, &refuse(&1, :pool_not_available))
        state
    end
  end

  defp start_child(child) do
    DynamicSupervisor.start_child(@supervisor, child)
  catch
    :exit, reason -> {:error, reason}
  end

  defp grant(request, state, key) do
    entry = state.pools[key]
    cancel_timer(request)
    cancel_timer(entry.idle)
    GenServer.reply(request.from, {:ok, request.monitor, entry.pool})
    leases = Map.put(state.leases, request.monitor, {key, entry.pool})
    pools = Map.put(state.pools, key, %{entry | idle: nil, leases: entry.leases + 1})
    %{state | leases: leases, pools: pools}
  end

  defp refuse(request, reason) do
    cancel_timer(request)
    Process.demonitor(request.monitor, [:flush])
    GenServer.reply(request.from, {:error, reason})
  end

  defp cancel_timer(%{timer: timer}) when is_reference(timer), do: Process.cancel_timer(timer)
  defp cancel_timer(_none), do: false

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

  # The end of a TLS connection can wait for its peer, and the other requests must not.
  defp stop(state, key) do
    {entry, pools} = Map.pop!(state.pools, key)
    cancel_timer(entry.idle)
    spawn(fn -> stop_pool(entry.pool) end)
    %{state | pools: pools, closing: MapSet.put(state.closing, entry.pid)}
  end

  defp stop_pool(pool) do
    Finch.stop_pool(@finch, pool)
  catch
    :exit, _reason -> :ok
  end
end

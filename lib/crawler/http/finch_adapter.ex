defmodule Crawler.HTTP.FinchAdapter do
  @moduledoc false

  # Runs a request with the options of `Req.Finch`. `Req.Finch` itself drops the
  # fields of an interim response, sees no deadline before the body, and warns
  # about each `:finch_request`, which is its only way to a different stream.

  @behaviour GenServer

  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.NetworkPolicy
  alias Crawler.HTTP.Stream

  @build_options [:pool_tag, :unix_socket]
  @request_options [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy]

  @inet6_pool Crawler.HTTP.Finch.Inet6
  @relaxed_pool Crawler.HTTP.Finch.Relaxed
  @relaxed_inet6_pool Crawler.HTTP.Finch.RelaxedInet6
  @dynamic_supervisor Crawler.HTTP.Finch.DynamicSupervisor
  @dynamic_finch Crawler.HTTP.Finch.Dynamic
  @dynamic_manager Crawler.HTTP.Finch.DynamicManager
  @fixed_pool_max_idle_time 60_000
  @max_dynamic_pools 128

  def run(original_request) do
    case maybe_pin(original_request) do
      {:ok, pinned?, transport_request} ->
        transport_request = put_ipv6(transport_request)
        stream_request = if pinned?, do: original_request, else: transport_request
        dispatch(original_request, transport_request, stream_request)

      {:error, reason} ->
        {original_request, Failure.new(reason)}
    end
  end

  def ipv6?(request), do: !request.options[:inet6] and (request.url.host || "") =~ ":"

  @doc false
  def merge_pool_options(base, override) do
    Keyword.merge(base, override, fn
      :conn_opts, base_conn, override_conn when is_list(base_conn) and is_list(override_conn) ->
        merge_conn_opts(base_conn, override_conn)

      _key, _base_val, override_val ->
        override_val
    end)
  end

  defp merge_conn_opts(base_conn, override_conn) do
    Keyword.merge(base_conn, override_conn, fn
      :transport_opts, base_tr, override_tr when is_list(base_tr) and is_list(override_tr) ->
        Keyword.merge(base_tr, override_tr)

      _key, _base_val, override_val ->
        override_val
    end)
  end

  defp dispatch(original_request, transport_request, stream_request) do
    case pool(transport_request) do
      {:ok, {name, build_options, request_options, lease}} ->
        try do
          options = request_options(transport_request, request_options)
          finch_req = build(transport_request, build_options)
          runner = stream(transport_request)
          {returned, outcome} = runner.(stream_request, finch_req, name, options)
          {restore_request(returned, original_request), outcome}
        after
          release_dynamic_pool(lease)
        end

      {:error, :pool_exhausted} ->
        {original_request, %Req.TransportError{reason: :pool_exhausted}}
    end
  end

  defp request_options(request, request_options) do
    request.options
    |> Map.take([:receive_timeout, :pool_timeout, :request_timeout])
    |> Enum.to_list()
    |> Keyword.merge(request_options)
  end

  defp restore_request(%Req.Request{} = returned, original) do
    returned = %{returned | url: original.url, headers: original.headers}

    Enum.reduce([:finch, :connect_options, :inet6], returned, fn key, request ->
      case Map.fetch(original.options, key) do
        {:ok, value} -> Req.Request.put_option(request, key, value)
        :error -> Req.Request.delete_option(request, key)
      end
    end)
  end

  defp restore_request(returned, _original), do: returned

  defp maybe_pin(request) do
    allow_private? =
      Map.get(
        request.options,
        :crawler_allow_private_hosts,
        Application.get_env(:crawler, :allow_private_hosts, false)
      )

    allow_unpinned? =
      Map.get(
        request.options,
        :crawler_allow_unpinned_transport,
        Application.get_env(:crawler, :allow_unpinned_transport, false)
      )

    with :ok <- NetworkPolicy.check_pool_transport(request.options, allow_unpinned?) do
      pin_if_required(request, allow_private?, allow_unpinned?)
    end
  end

  defp pin_if_required(request, true, _allow_unpinned?), do: {:ok, false, request}
  defp pin_if_required(request, _allow_private?, true), do: {:ok, false, request}

  defp pin_if_required(request, false, false) do
    case NetworkPolicy.resolve_and_pin(request) do
      {:ok, pinned_request} -> {:ok, true, pinned_request}
      {:error, reason} -> {:error, reason}
    end
  end

  # A parsed URI has no brackets around an IPv6 host; preserve non-default ports.
  defp put_ipv6(request) do
    if ipv6?(request) do
      host_header =
        NetworkPolicy.format_host_header(request.url.host, request.url.scheme, request.url.port)

      request
      |> Req.Request.put_option(:inet6, true)
      |> Req.Request.put_new_header("host", host_header)
    else
      request
    end
  end

  defp stream(request) do
    case request.options[:finch_request] do
      stream when is_function(stream, 4) -> stream
      _none -> &Stream.stream/4
    end
  end

  defp build(request, options) do
    options =
      case request.options[:unix_socket] do
        nil -> options
        socket -> Keyword.put_new(options, :unix_socket, socket)
      end

    finch_request =
      Finch.build(
        request.method,
        request.url,
        Req.Fields.get_list(request.headers),
        body(request.body),
        options
      )

    Enum.reduce(request.options[:finch_private] || [], finch_request, fn {key, value}, finch ->
      Finch.Request.put_private(finch, key, value)
    end)
  end

  defp body(body) when is_nil(body) or is_binary(body) or is_list(body), do: body
  defp body(enumerable), do: {:stream, enumerable}

  defp pool(request) do
    {name, options} = finch_options(request.options)
    {build_options, options} = Keyword.split(options, @build_options)
    {request_options, pool_options} = Keyword.split(options, @request_options)
    unix_socket = build_options[:unix_socket] || request.options[:unix_socket]

    with {:ok, {pool_name, extra_build, lease}} <-
           pool_target(name, pool_options, request, unix_socket) do
      {:ok, {pool_name, Keyword.merge(build_options, extra_build), request_options, lease}}
    end
  end

  defp finch_options(%{finch: finch, connect_options: _}) when finch not in [nil, false],
    do: raise(ArgumentError, "cannot set both :finch and :connect_options")

  defp finch_options(%{finch: options}) when is_list(options), do: Keyword.pop(options, :name)
  defp finch_options(options), do: {options[:finch], []}

  defp pool_target(name, [], %{options: options} = request, unix_socket)
       when name in [nil, false] do
    if Enum.any?([:connect_options, :inet6, :pool_max_idle_time], &Map.has_key?(options, &1)) do
      options |> Req.Finch.pool_options() |> select_pool(request, unix_socket)
    else
      {:ok, {Req.Finch, [], nil}}
    end
  end

  defp pool_target(name, pool_options, %{options: options} = request, unix_socket)
       when name in [nil, false] do
    options
    |> Req.Finch.pool_options()
    |> merge_pool_options(pool_options)
    |> select_pool(request, unix_socket)
  end

  defp pool_target(name, [], _request, _unix_socket), do: {:ok, {name, [], nil}}

  defp pool_target(name, _pool_options, _request, _unix_socket) do
    raise ArgumentError,
          "cannot set Finch pool options together with :name in :finch, " <>
            "configure the pool when starting #{inspect(name)} instead"
  end

  defp select_pool(options, request, unix_socket) do
    case fixed_pool(options) do
      {:ok, name} ->
        with :ok <- ensure_fixed_finch(name, options) do
          {:ok, {name, [], nil}}
        end

      :dynamic ->
        acquire_dynamic_pool(options, request.url, unix_socket)
    end
  end

  defp fixed_pool(options) do
    conn_opts = Keyword.get(options, :conn_opts, [])
    other_opts = Keyword.delete(options, :conn_opts)

    if other_opts in [[], [protocols: [:http1]]] do
      match_fixed_conn_opts(Enum.sort(conn_opts))
    else
      :dynamic
    end
  end

  defp match_fixed_conn_opts([]), do: {:ok, Req.Finch}
  defp match_fixed_conn_opts(skip_target_validation: true), do: {:ok, @relaxed_pool}
  defp match_fixed_conn_opts(transport_opts: [inet6: true]), do: {:ok, @inet6_pool}

  defp match_fixed_conn_opts(skip_target_validation: true, transport_opts: [inet6: true]),
    do: {:ok, @relaxed_inet6_pool}

  defp match_fixed_conn_opts(_other), do: :dynamic

  defp ensure_fixed_finch(Req.Finch, _options), do: :ok

  defp ensure_fixed_finch(name, options) do
    if fixed_finch_ready?(name) do
      :ok
    else
      default_options = Keyword.put_new(options, :pool_max_idle_time, @fixed_pool_max_idle_time)
      child = {Finch, name: name, pools: %{default: default_options}}

      case DynamicSupervisor.start_child(Req.FinchSupervisor, child) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> await_fixed_finch_ready(name, 20)
      end
    end
  end

  defp fixed_finch_ready?(name) do
    not is_nil(Process.whereis(Finch.Pool.Manager.supervisor_name(name)))
  end

  defp await_fixed_finch_ready(name, 0) do
    if fixed_finch_ready?(name), do: :ok, else: {:error, :pool_exhausted}
  end

  defp await_fixed_finch_ready(name, attempts) do
    if fixed_finch_ready?(name) do
      :ok
    else
      Process.sleep(5)
      await_fixed_finch_ready(name, attempts - 1)
    end
  end

  defp ensure_dynamic_stack do
    if Process.whereis(@dynamic_manager) do
      :ok
    else
      children = [
        {Finch, name: @dynamic_finch, pools: %{default: []}},
        %{
          id: @dynamic_manager,
          start: {GenServer, :start_link, [__MODULE__, :ok, [name: @dynamic_manager]]},
          restart: :permanent
        }
      ]

      child = %{
        id: @dynamic_supervisor,
        start:
          {Supervisor, :start_link,
           [children, [strategy: :one_for_all, name: @dynamic_supervisor]]},
        type: :supervisor,
        restart: :permanent
      }

      case DynamicSupervisor.start_child(Req.FinchSupervisor, child) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end
  end

  # Acquires a leased dynamic Finch pool keyed by a binary tag inside one fixed
  # pre-named Finch instance so zero dynamic atoms are ever created, active
  # pools are never evicted mid-request, and idle expiry stays coordinated.
  defp acquire_dynamic_pool(options, uri, unix_socket) do
    ensure_dynamic_stack()

    tag = :crypto.hash(:sha256, :erlang.term_to_binary(options))
    pool = build_pool(uri, unix_socket, tag)
    call_acquire(pool, options, tag, 20)
  end

  defp call_acquire(pool, options, tag, attempts) do
    case GenServer.call(@dynamic_manager, {:acquire, pool, options}, :infinity) do
      {:ok, lease} ->
        {:ok, {@dynamic_finch, [pool_tag: tag], lease}}

      {:error, :pool_exhausted} ->
        {:error, :pool_exhausted}

      {:exception, exception, stacktrace} ->
        reraise exception, stacktrace
    end
  catch
    :exit, {reason, _call} when attempts > 0 and reason in [:noproc, :shutdown, :killed] ->
      ensure_dynamic_stack()
      Process.sleep(5)
      call_acquire(pool, options, tag, attempts - 1)

    :exit, {reason, _call} when reason in [:noproc, :shutdown, :killed] ->
      {:error, :pool_exhausted}
  end

  defp release_dynamic_pool(nil), do: :ok

  defp release_dynamic_pool(lease) do
    GenServer.call(@dynamic_manager, {:release, lease}, :infinity)
  catch
    :exit, _reason -> :ok
  end

  defp build_pool(%URI{scheme: scheme}, unix_socket, tag) when is_binary(unix_socket) do
    scheme_atom = if scheme == "https", do: :https, else: :http
    Finch.Pool.new({scheme_atom, {:local, unix_socket}}, tag: tag)
  end

  defp build_pool(uri, _unix_socket, tag) do
    Finch.Pool.new(pool_url(uri), tag: tag)
  end

  defp pool_url(%URI{scheme: scheme, host: host, port: port}) do
    host =
      if is_binary(host) and String.contains?(host, ":") and not String.starts_with?(host, "["),
        do: "[#{host}]",
        else: host

    port = port || if(scheme == "https", do: 443, else: 80)
    "#{scheme}://#{host}:#{port}"
  end

  ## Dynamic pool lease manager GenServer callbacks

  @impl true
  def init(:ok) do
    {:ok, %{pools: %{}, leases: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call({:acquire, pool, options}, {caller_pid, _tag}, state) do
    {idle_timeout, finch_options} = split_idle_timeout(options)

    if dynamic_pool_exists?(pool) do
      {lease, state} = grant_lease(state, pool, caller_pid, idle_timeout)
      {:reply, {:ok, lease}, state}
    else
      start_and_lease_pool(state, pool, finch_options, idle_timeout, caller_pid)
    end
  end

  @impl true
  def handle_call({:release, lease}, _from, state) do
    {:reply, :ok, release_lease(state, lease, true)}
  end

  @impl true
  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state) do
    case Map.fetch(state.monitors, mon_ref) do
      {:ok, lease} -> {:noreply, release_lease(state, lease, false)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:idle_expire, key, seq}, state) do
    case Map.get(state.pools, key) do
      %{count: 0, last_used: ^seq} = entry ->
        stop_dynamic_pool(entry.pool)
        {:noreply, %{state | pools: Map.delete(state.pools, key)}}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp split_idle_timeout(options) do
    case Keyword.get(options, :pool_max_idle_time, :infinity) do
      :infinity ->
        {:infinity, options}

      timeout when is_integer(timeout) and timeout >= 0 ->
        {timeout, Keyword.put(options, :pool_max_idle_time, :infinity)}

      _invalid ->
        {:infinity, options}
    end
  end

  defp start_and_lease_pool(state, pool, finch_options, idle_timeout, caller_pid) do
    state = prune_dead_idle_pools(state)
    cap = max_dynamic_pools()
    state = maybe_evict_idle(state, cap)

    if dynamic_pool_count() >= cap do
      {:reply, {:error, :pool_exhausted}, state}
    else
      case safe_start_pool(pool, finch_options) do
        :ok ->
          {lease, state} = grant_lease(state, pool, caller_pid, idle_timeout)
          {:reply, {:ok, lease}, state}

        {:error, :pool_exhausted} ->
          {:reply, {:error, :pool_exhausted}, state}

        {:exception, _exception, _stacktrace} = error ->
          {:reply, error, state}
      end
    end
  end

  defp maybe_evict_idle(state, cap) do
    active = dynamic_pool_count()
    if active >= cap, do: evict_idle_pools(state, active - cap + 1), else: state
  end

  defp grant_lease(state, pool, caller_pid, idle_timeout) do
    key = Finch.Pool.to_name(pool)
    seq = System.unique_integer([:monotonic, :positive])
    lease = make_ref()
    mon_ref = Process.monitor(caller_pid)

    entry =
      case Map.fetch(state.pools, key) do
        {:ok, existing} ->
          cancel_idle_timer(existing.timer_ref)
          %{existing | count: existing.count + 1, last_used: seq, timer_ref: nil}

        :error ->
          %{pool: pool, count: 1, last_used: seq, idle_timeout: idle_timeout, timer_ref: nil}
      end

    next_state = %{
      state
      | pools: Map.put(state.pools, key, entry),
        leases: Map.put(state.leases, lease, {key, mon_ref}),
        monitors: Map.put(state.monitors, mon_ref, lease)
    }

    {lease, next_state}
  end

  defp release_lease(state, lease, demonitor?) do
    case Map.pop(state.leases, lease) do
      {nil, _leases} ->
        state

      {{key, mon_ref}, leases} ->
        if demonitor?, do: Process.demonitor(mon_ref, [:flush])
        seq = System.unique_integer([:monotonic, :positive])
        pools = decrement_pool_lease(state.pools, key, seq)
        %{state | pools: pools, leases: leases, monitors: Map.delete(state.monitors, mon_ref)}
    end
  end

  defp decrement_pool_lease(pools, key, seq) do
    case Map.fetch(pools, key) do
      {:ok, entry} ->
        count = max(entry.count - 1, 0)
        timer_ref = maybe_schedule_idle_expire(key, seq, count, entry.idle_timeout)
        Map.put(pools, key, %{entry | count: count, last_used: seq, timer_ref: timer_ref})

      :error ->
        pools
    end
  end

  defp maybe_schedule_idle_expire(key, seq, 0, timeout)
       when is_integer(timeout) and timeout >= 0,
       do: Process.send_after(self(), {:idle_expire, key, seq}, timeout)

  defp maybe_schedule_idle_expire(_key, _seq, _count, _timeout), do: nil

  defp cancel_idle_timer(nil), do: :ok

  defp cancel_idle_timer(timer_ref) do
    _ = Process.cancel_timer(timer_ref)
    :ok
  end

  defp prune_dead_idle_pools(state) do
    pools =
      Map.reject(state.pools, fn {_key, entry} ->
        dead? = entry.count == 0 and not dynamic_pool_exists?(entry.pool)
        if dead?, do: cancel_idle_timer(entry.timer_ref)
        dead?
      end)

    %{state | pools: pools}
  end

  defp evict_idle_pools(state, needed) do
    idle =
      state.pools
      |> Enum.filter(fn {_key, entry} -> entry.count == 0 end)
      |> Enum.sort_by(fn {_key, entry} -> entry.last_used end)
      |> Enum.take(needed)

    Enum.reduce(idle, state, fn {key, entry}, acc ->
      cancel_idle_timer(entry.timer_ref)
      stop_dynamic_pool(entry.pool)
      %{acc | pools: Map.delete(acc.pools, key)}
    end)
  end

  defp dynamic_pool_exists?(pool) do
    pool_name = Finch.Pool.to_name(pool)
    registry = Finch.Pool.Manager.supervisor_registry_name(@dynamic_finch)

    case Registry.lookup(registry, pool_name) do
      [{pid, _data}] -> Process.alive?(pid)
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  defp dynamic_pool_count do
    sup = Finch.Pool.Manager.supervisor_name(@dynamic_finch)
    DynamicSupervisor.count_children(sup).active
  end

  defp safe_start_pool(pool, options) do
    pool_name = Finch.Pool.to_name(pool)

    with :ok <- await_registry_clear(pool_name, 50),
         :ok <- Finch.start_pool(@dynamic_finch, pool, options),
         true <- dynamic_pool_exists?(pool) do
      :ok
    else
      false -> {:error, :pool_exhausted}
      {:error, :pool_exhausted} -> {:error, :pool_exhausted}
    end
  rescue
    exception -> {:exception, exception, __STACKTRACE__}
  end

  defp stop_dynamic_pool(pool) do
    pool_name = Finch.Pool.to_name(pool)
    registry = Finch.Pool.Manager.supervisor_registry_name(@dynamic_finch)
    sup = Finch.Pool.Manager.supervisor_name(@dynamic_finch)

    case Registry.lookup(registry, pool_name) do
      [{pid, _data}] ->
        _ = DynamicSupervisor.terminate_child(sup, pid)
        Finch.PoolMetrics.delete_pool(@dynamic_finch, pool_name)
        _ = await_registry_clear(pool_name, 50)
        :ok

      [] ->
        :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp await_registry_clear(pool_name, 0) do
    if stale_registry_entries?(pool_name), do: {:error, :pool_exhausted}, else: :ok
  end

  defp await_registry_clear(pool_name, attempts) do
    if stale_registry_entries?(pool_name) do
      Process.sleep(1)
      await_registry_clear(pool_name, attempts - 1)
    else
      :ok
    end
  end

  defp stale_registry_entries?(pool_name) do
    sup_registry = Finch.Pool.Manager.supervisor_registry_name(@dynamic_finch)

    dead_registry_entries?(sup_registry, pool_name) or
      dead_registry_entries?(@dynamic_finch, pool_name)
  end

  defp dead_registry_entries?(registry, pool_name) do
    registry
    |> Registry.lookup(pool_name)
    |> Enum.any?(fn {pid, _value} -> not Process.alive?(pid) end)
  rescue
    ArgumentError -> false
  end

  defp max_dynamic_pools do
    case Application.get_env(:crawler, :max_dynamic_pools, @max_dynamic_pools) do
      cap when is_integer(cap) and cap > 0 -> cap
      _other -> @max_dynamic_pools
    end
  end
end

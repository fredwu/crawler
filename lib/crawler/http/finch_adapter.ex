defmodule Crawler.HTTP.FinchAdapter do
  @moduledoc false

  # Runs a request with the options of `Req.Finch`. `Req.Finch` itself drops the
  # fields of an interim response, sees no deadline before the body, and warns
  # about each `:finch_request`, which is its only way to a different stream.

  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.NetworkPolicy
  alias Crawler.HTTP.Stream

  @build_options [:pool_tag, :unix_socket]
  @request_options [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy]

  @inet6_pool Crawler.HTTP.Finch.Inet6
  @relaxed_pool Crawler.HTTP.Finch.Relaxed
  @relaxed_inet6_pool Crawler.HTTP.Finch.RelaxedInet6
  @dynamic_finch Crawler.HTTP.Finch.Dynamic
  @max_dynamic_pools 128

  def run(request) do
    with {:ok, request} <- maybe_pin(request) do
      request = put_ipv6(request)
      {name, build_options, request_options} = pool(request)

      options =
        request.options
        |> Map.take([:receive_timeout, :pool_timeout, :request_timeout])
        |> Enum.to_list()
        |> Keyword.merge(request_options)

      stream(request).(request, build(request, build_options), name, options)
    else
      {:error, reason} ->
        {request, Failure.new(reason)}
    end
  end

  def ipv6?(request), do: !request.options[:inet6] and (request.url.host || "") =~ ":"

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

    if allow_private? or allow_unpinned? do
      {:ok, request}
    else
      NetworkPolicy.resolve_and_pin(request)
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

    {pool_name, extra_build} = pool_target(name, pool_options, request)
    {pool_name, Keyword.merge(build_options, extra_build), request_options}
  end

  defp finch_options(%{finch: finch, connect_options: _}) when finch not in [nil, false],
    do: raise(ArgumentError, "cannot set both :finch and :connect_options")

  defp finch_options(%{finch: options}) when is_list(options), do: Keyword.pop(options, :name)
  defp finch_options(options), do: {options[:finch], []}

  defp pool_target(name, [], %{options: options} = request) when name in [nil, false] do
    if Enum.any?([:connect_options, :inet6, :pool_max_idle_time], &Map.has_key?(options, &1)) do
      options |> Req.Finch.pool_options() |> select_pool(request)
    else
      {Req.Finch, []}
    end
  end

  defp pool_target(name, pool_options, %{options: options} = request) when name in [nil, false] do
    options |> Req.Finch.pool_options() |> Keyword.merge(pool_options) |> select_pool(request)
  end

  defp pool_target(name, [], _request), do: {name, []}

  defp pool_target(name, _pool_options, _request) do
    raise ArgumentError,
          "cannot set Finch pool options together with :name in :finch, " <>
            "configure the pool when starting #{inspect(name)} instead"
  end

  defp select_pool(options, request) do
    case fixed_pool(options) do
      {:ok, name} ->
        ensure_fixed_finch(name, options)
        {name, []}

      :dynamic ->
        start_dynamic_pool(options, request.url)
    end
  end

  defp fixed_pool(options) do
    conn_opts = Keyword.get(options, :conn_opts, [])
    other_opts = Keyword.delete(options, :conn_opts)

    if other_opts == [] do
      case Enum.sort(conn_opts) do
        [] ->
          {:ok, Req.Finch}

        [skip_target_validation: true] ->
          {:ok, @relaxed_pool}

        [transport_opts: [inet6: true]] ->
          {:ok, @inet6_pool}

        [skip_target_validation: true, transport_opts: [inet6: true]] ->
          {:ok, @relaxed_inet6_pool}

        _ ->
          :dynamic
      end
    else
      :dynamic
    end
  end

  defp ensure_fixed_finch(Req.Finch, _options), do: :ok

  defp ensure_fixed_finch(name, options) do
    if Process.whereis(name) do
      :ok
    else
      child = {Finch, name: name, pools: %{default: options}}

      case DynamicSupervisor.start_child(Req.FinchSupervisor, child) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end
  end

  # Starts a dynamic Finch pool keyed by a binary tag inside one fixed pre-named
  # Finch instance so zero dynamic atoms are ever created and pool count stays bounded.
  defp start_dynamic_pool(options, uri) do
    ensure_fixed_finch(@dynamic_finch, [])
    enforce_dynamic_pool_cap()

    tag = :crypto.hash(:sha256, :erlang.term_to_binary(options))
    pool = Finch.Pool.new(pool_url(uri), tag: tag)
    :ok = Finch.start_pool(@dynamic_finch, pool, options)
    {@dynamic_finch, [pool_tag: tag]}
  end

  defp pool_url(%URI{scheme: scheme, host: host, port: port}) do
    host =
      if is_binary(host) and String.contains?(host, ":") and not String.starts_with?(host, "["),
        do: "[#{host}]",
        else: host

    port = port || if(scheme == "https", do: 443, else: 80)
    "#{scheme}://#{host}:#{port}"
  end

  defp enforce_dynamic_pool_cap do
    sup = Finch.Pool.Manager.supervisor_name(@dynamic_finch)

    case DynamicSupervisor.count_children(sup) do
      %{active: active} when active >= @max_dynamic_pools ->
        sup
        |> DynamicSupervisor.which_children()
        |> Enum.take(active - @max_dynamic_pools + 1)
        |> Enum.each(fn
          {_, pid, _, _} when is_pid(pid) -> DynamicSupervisor.terminate_child(sup, pid)
          _ -> :ok
        end)

      _ ->
        :ok
    end
  end
end

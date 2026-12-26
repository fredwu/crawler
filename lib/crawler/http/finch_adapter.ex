defmodule Crawler.HTTP.FinchAdapter do
  @moduledoc false

  # Runs a request with the options of `Req.Finch`. `Req.Finch` itself drops the
  # fields of an interim response, sees no deadline before the body, and warns
  # about each `:finch_request`, which is its only way to a different stream.
  #
  # Unless the caller opted out of pinning, the socket goes to an address that passed
  # the network policy. The URL, the `Host` field, and TLS keep the name.

  alias Crawler.Deadline
  alias Crawler.HTTP.Addresses
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.NetworkPolicy
  alias Crawler.HTTP.PooledRequest
  alias Crawler.HTTP.Pools
  alias Crawler.HTTP.Stream

  @build_options [:pool_tag, :unix_socket]
  @send_options [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy]
  @connect_timeout 5_000

  @doc """
  Runs `request`. With `relaxed?`, Mint does not check the request target. That needs
  a pool of Crawler: a pool of the caller keeps its own options.
  """
  def run(request, relaxed? \\ false) do
    unpinned? = NetworkPolicy.allow_unpinned?(request)

    case NetworkPolicy.check_pool_transport(request.options, unpinned?) do
      :ok ->
        pinned? = not unpinned? and not NetworkPolicy.allow_private?(request)
        {name, options} = finch_options(request.options)
        {build_options, options} = Keyword.split(options, @build_options)
        {send_options, pool_options} = Keyword.split(options, @send_options)
        finch_request = request |> put_host(pinned?) |> build(build_options)
        send_options = send_options(request, send_options)

        if name do
          run_named(request, finch_request, name, pool_options, send_options)
        else
          pool_options = pool_options(request, pool_options, relaxed?)
          run_pooled(request, finch_request, pool_options, send_options, pinned?)
        end

      {:error, reason} ->
        {request, Failure.new(reason)}
    end
  end

  defp finch_options(%{finch: finch, connect_options: _}) when finch not in [nil, false],
    do: raise(ArgumentError, "cannot set both :finch and :connect_options")

  defp finch_options(%{finch: options}) when is_list(options), do: Keyword.pop(options, :name)
  defp finch_options(options), do: {options[:finch], []}

  defp send_options(request, send_options) do
    request.options
    |> Map.take([:receive_timeout, :pool_timeout, :request_timeout])
    |> Enum.to_list()
    |> Keyword.merge(send_options)
  end

  # Mint makes the field from the host that it connects to, and without the brackets
  # that an IPv6 address needs.
  defp put_host(%{url: url} = request, pinned?) do
    if pinned? or ipv6?(url.host) do
      host = NetworkPolicy.format_host_header(url.host || "", url.scheme, url.port)
      Req.Request.put_new_header(request, "host", host)
    else
      request
    end
  end

  # A parsed URI has no brackets around an IPv6 host.
  defp ipv6?(host), do: is_binary(host) and String.contains?(host, ":")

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

  defp callback(request) do
    case request.options[:finch_request] do
      callback when is_function(callback, 4) -> callback
      _none -> nil
    end
  end

  defp run_named(request, finch_request, name, [], send_options) do
    if callback = callback(request),
      do: callback.(request, finch_request, name, send_options),
      else: Stream.stream(request, &Finch.stream_while(finch_request, name, &1, &2, send_options))
  end

  defp run_named(_request, _finch_request, name, _pool_options, _send_options) do
    raise ArgumentError,
          "cannot set Finch pool options together with :name in :finch, " <>
            "configure the pool when starting #{inspect(name)} instead"
  end

  defp run_pooled(request, finch_request, pool_options, send_options, pinned?) do
    {timeout, shared_options} = pop_connect_timeout(pool_options)
    limit = connect_limit(request, timeout)
    callback = callback(request)

    case addresses(request, limit, pinned?) do
      {:ok, addresses, left} ->
        # Only here does the request connect by itself. Elsewhere the pool or the
        # caller connects, so a limit of the caller has to be an option of the pool.
        if is_nil(callback) and :http1 in Keyword.fetch!(pool_options, :protocols) do
          send = {finch_request, shared_options, send_options}
          Stream.stream(request, &send_first(addresses, send, left, &1, &2))
        else
          target = {finch_request, hd(addresses), pool_options, left}
          run_by_pool(request, target, send_options, callback)
        end

      {:error, {:ssrf_blocked, _host} = reason} ->
        {request, Failure.new(reason)}

      {:error, reason} ->
        {request, %Req.TransportError{reason: reason}}
    end
  end

  defp run_by_pool(request, target, send_options, nil) do
    Stream.stream(request, fn acc, fun ->
      with {:error, reason} <-
             lease(target, fn finch_request, _pool, _left ->
               Finch.stream_while(finch_request, Pools.finch(), acc, fun, send_options)
             end),
           do: {:error, %Req.TransportError{reason: reason}, acc}
    end)
  end

  defp run_by_pool(request, target, send_options, callback) do
    with {:error, reason} <-
           lease(target, fn finch_request, _pool, _left ->
             callback.(request, finch_request, Pools.finch(), send_options)
           end),
         do: {request, %Req.TransportError{reason: reason}}
  end

  # The next address gets the request only when nothing was sent to this one.
  defp send_first([address | rest], send, left, acc, fun) do
    {finch_request, pool_options, send_options} = send
    target = {finch_request, address, pool_options, left}

    sent =
      lease(target, fn finch_request, pool, left ->
        name = Pools.finch()
        limit = share(left, rest)

        with {:unreachable, error, spent} <-
               PooledRequest.stream_while(
                 finch_request,
                 pool,
                 name,
                 acc,
                 fun,
                 send_options,
                 limit
               ),
             do: {:unreachable, error, spend(left, spent)}
      end)

    case sent do
      {:unreachable, error, left} ->
        if rest == [] or left == 0,
          do: {:error, error, acc},
          else: send_first(rest, send, left, acc, fun)

      {:error, reason} ->
        {:error, %Req.TransportError{reason: reason}, acc}

      result ->
        result
    end
  end

  # An address that does not answer leaves time for the next one.
  defp share(left, []), do: left
  defp share(left, _rest) when left in [0, :infinity], do: left
  defp share(left, _rest), do: max(div(left, 2), 1)

  defp spend(:infinity, _spent), do: :infinity
  defp spend(left, spent), do: max(left - spent, 0)

  defp addresses(_request, limit, false), do: {:ok, [nil], limit}

  defp addresses(request, limit, true) do
    start = Deadline.now()
    resolver = request.options[:crawler_dns_resolver]

    with {:ok, addresses} <- Addresses.resolve(request.url.host || "", resolver, limit),
         do: {:ok, addresses, spend(limit, Deadline.now() - start)}
  end

  defp connect_limit(request, timeout) do
    limit = timeout || request.options[:crawler_connect_timeout] || @connect_timeout

    # An atom is greater than each integer.
    case request.options[:crawler_deadline] do
      %Deadline{} = deadline -> min(limit, Deadline.remaining(deadline))
      nil -> limit
    end
  end

  # A wait for the pool is a part of the time to connect.
  defp lease({finch_request, address, options, left}, fun) do
    %{scheme: scheme, unix_socket: socket, port: port} = finch_request
    name = finch_request.host
    host = if address, do: address |> :inet.ntoa() |> List.to_string(), else: name

    options =
      options
      |> put_tls_name(scheme, address && name)
      |> put_family(ipv6?(host))

    pool = %Finch.Pool{
      scheme: scheme,
      host: if(socket, do: {:local, socket}, else: host),
      port: if(socket, do: 0, else: port),
      tag: finch_request.pool_tag
    }

    start = Deadline.now()

    Pools.lease(pool, options, left, fn pool ->
      left = spend(left, Deadline.now() - start)
      fun.(%{finch_request | host: host, pool_tag: pool.tag}, pool, left)
    end)
  end

  defp put_tls_name(options, :https, name) when is_binary(name),
    do: merge_options(options, conn_opts: [hostname: NetworkPolicy.hostname(name)])

  defp put_tls_name(options, _scheme, _name), do: options

  # Without `inet4: false`, Mint tries the address again as an IPv4 one and returns only
  # the error of that.
  defp put_family(options, true),
    do: merge_options(options, conn_opts: [transport_opts: [inet6: true, inet4: false]])

  defp put_family(options, false), do: options

  defp pool_options(request, pool_options, relaxed?) do
    options = request.options |> Req.Finch.pool_options() |> merge_options(pool_options)

    if relaxed?,
      do: merge_options(options, conn_opts: [skip_target_validation: true]),
      else: options
  end

  defp merge_options(base, override) do
    Keyword.merge(base, override, fn
      key, base, override
      when key in [:conn_opts, :transport_opts] and is_list(base) and is_list(override) ->
        merge_options(base, override)

      _key, _base, override ->
        override
    end)
  end

  defp pop_connect_timeout(options) do
    case options[:conn_opts][:transport_opts][:timeout] do
      nil ->
        {nil, options}

      timeout ->
        {conn, options} = Keyword.pop!(options, :conn_opts)
        {transport, conn} = Keyword.pop!(conn, :transport_opts)
        conn = put_present(conn, :transport_opts, Keyword.delete(transport, :timeout))
        {timeout, put_present(options, :conn_opts, conn)}
    end
  end

  # Equal options have to give one pool, so an empty list counts as none.
  defp put_present(options, _key, []), do: options
  defp put_present(options, key, value), do: Keyword.put(options, key, value)
end

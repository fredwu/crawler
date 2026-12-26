defmodule Crawler.HTTP.PooledRequest do
  @moduledoc false

  # Runs a request on an HTTP/1 pool of Finch with a connect limit of its own.
  #
  # A Finch pool opens a connection in the process of the request, but takes the connect
  # limit from the options of the pool. So this is `Finch.HTTP1.Pool.request/6` with
  # the limit of the request. It uses these hidden modules of Finch:
  #
  #   * `Finch.HTTP1.Conn`, because no public function connects with another limit
  #   * `Finch.Pool.Manager`, because `Finch.find_pool/2` ignores `:pool_strategy`
  #   * `Finch.Telemetry`, so that these requests emit the events of `Finch.Telemetry`

  alias Finch.HTTP1.Conn
  alias Finch.Pool.Manager
  alias Finch.Telemetry

  # What `:gen_tcp.connect/4` and `:ssl.connect/4` return without a connection. A TLS
  # failure is not here: that address did accept the connection.
  @unreachable [
    :timeout,
    :econnrefused,
    :ehostunreach,
    :ehostdown,
    :enetunreach,
    :enetdown,
    :etimedout,
    :eaddrnotavail,
    :eafnosupport
  ]

  # The longest delay that a BEAM timer accepts.
  @max_limit 4_294_967_295

  @doc """
  Like `Finch.stream_while/5`, with `limit` milliseconds to connect.

  It is `{:unreachable, error, milliseconds}` when no connection was made, which proves
  that nothing of the request was sent.
  """
  def stream_while(finch_request, pool, name, acc, fun, options, limit) do
    case worker(pool, name, options) do
      {:ok, worker} ->
        metadata = %{request: finch_request, name: name}

        Telemetry.span(:request, metadata, fn ->
          result = checkout(worker, finch_request, name, acc, fun, options, limit)
          {result, Map.put(metadata, :result, finch_result(result, acc))}
        end)

      :error ->
        unavailable(:pool_not_available, acc)
    end
  end

  # The registry of Finch is gone while the transport restarts.
  defp worker(pool, name, options) do
    case Manager.get_pool(name, pool, Keyword.put(options, :start_pool?, false)) do
      {worker, _module} -> {:ok, worker}
      _none -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp finch_result({:unreachable, error, _spent}, acc), do: {:error, error, acc}
  defp finch_result(result, _acc), do: result

  defp unavailable(reason, acc), do: {:error, %Req.TransportError{reason: reason}, acc}

  defp checkout(worker, finch_request, name, acc, fun, options, limit) do
    metadata = %{request: finch_request, pool: worker, name: name}
    start = Telemetry.start(:queue, metadata)

    run = fn from, {state, conn, idle_time} ->
      Telemetry.stop(:queue, start, metadata, %{idle_time: idle_time})

      case connect(conn, name, limit) do
        {:ok, conn} ->
          conn
          |> Conn.request(
            finch_request,
            acc,
            fun,
            name,
            Keyword.get(options, :receive_timeout, 15_000),
            Keyword.get(options, :request_timeout, :infinity),
            idle_time
          )
          |> finish(state, from)

        {:error, error, spent} ->
          {unconnected(error, spent, acc), :closed}
      end
    end

    try do
      NimblePool.checkout!(worker, :checkout, run, Keyword.get(options, :pool_timeout, 5_000))
    catch
      :exit, {reason, {NimblePool, :checkout, [^worker]}} = exit ->
        Telemetry.exception(:queue, start, :exit, exit, __STACKTRACE__, metadata)
        unavailable(if(reason == :timeout, do: :pool_timeout, else: :pool_not_available), acc)
    end
  end

  defp connect(%{mint: nil, opts: options} = conn, name, limit) do
    limit = if is_integer(limit), do: min(limit, @max_limit), else: limit
    transport = options |> Keyword.get(:transport_opts, []) |> Keyword.put(:timeout, limit)
    start = System.monotonic_time(:millisecond)

    case Conn.connect(%{conn | opts: Keyword.put(options, :transport_opts, transport)}, name) do
      {:ok, conn} -> {:ok, %{conn | opts: options}}
      {:error, _conn, error} -> {:error, error, System.monotonic_time(:millisecond) - start}
    end
  end

  defp connect(conn, name, _limit), do: Conn.connect(conn, name)

  defp unconnected(%Finch.TransportError{reason: reason} = error, spent, _acc)
       when reason in @unreachable,
       do: {:unreachable, error, spent}

  defp unconnected(error, _spent, acc), do: {:error, error, acc}

  defp finish({:ok, conn, acc}, state, from), do: {{:ok, acc}, give_back(conn, state, from)}

  # The rest of a failed response could reach the next request. The end of a TLS
  # connection can wait for its peer, and the caller must not.
  defp finish({:error, conn, error, acc}, _state, _from) do
    if Conn.open?(conn), do: spawn(fn -> Conn.close(conn) end)
    {{:error, error, acc}, :closed}
  end

  defp give_back(conn, state, {pool, _ref} = from) do
    cond do
      not Conn.open?(conn) ->
        :closed

      state == :reuse ->
        {:ok, conn}

      true ->
        NimblePool.update(from, conn)

        case Conn.transfer(conn, pool) do
          {:ok, conn} -> {:ok, conn}
          {:error, _conn, _error} -> :closed
        end
    end
  end
end

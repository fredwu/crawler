defmodule Crawler.StubNetwork do
  @moduledoc """
  Decides what happens when a request connects to an address, so a test can use public
  addresses without a network. It is a `:tcp_module` of `:gen_tcp`, which calls it in the
  process that connects.
  """

  @doc """
  Req options that connect through `connect`. It gets the address and the time that is
  left, and returns `{:ok, port}` for that port on loopback, `{:error, reason}`, or
  `:silent` for an address that never answers.
  """
  def req_options(connect, connect_options \\ []) when is_function(connect, 2) do
    transport = [tcp_module: __MODULE__, stub_network: connect]
    [connect_options: Keyword.put(connect_options, :transport_opts, transport)]
  end

  def getaddrs(address, _timer) do
    {:ok, ip} = :inet.parse_address(address)
    {:ok, [ip]}
  end

  def getserv(port), do: {:ok, port}

  def connect(address, _port, options, timeout) do
    {{:stub_network, connect}, options} = List.keytake(options, :stub_network, 0)

    case connect.(address, timeout) do
      {:ok, port} ->
        :inet_tcp.connect({127, 0, 0, 1}, port, options, timeout)

      {:error, _reason} = error ->
        error

      :silent ->
        receive do
        after
          timeout -> {:error, :timeout}
        end
    end
  end
end

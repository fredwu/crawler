defmodule Crawler.HTTP.Addresses do
  @moduledoc false

  # Resolves a host to the addresses that a request may connect to.
  #
  # Requests for one host share a lookup. It runs in a process of its own, so each of
  # them stops to wait at its own limit. The server keeps an answer for a short time, and
  # only an answer with public addresses alone: no failure and no blocked address enters.
  # A caller's own resolver uses neither the shared lookups nor the kept answers.

  use GenServer

  alias Crawler.HTTP.NetworkPolicy

  # A name can have thousands of addresses, and the server keeps them.
  @max_addresses 8
  @max_hosts 1_024
  @proof_timeout 2_000

  def start_link(options) do
    {name, options} = Keyword.pop(options, :name, __MODULE__)
    GenServer.start_link(__MODULE__, options, name: name)
  end

  @doc """
  The addresses of `host`, or why there are none: `{:ssrf_blocked, host}`, `:nxdomain`
  for a name that does not exist, `:dns_failure`, or `:dns_timeout` when the shared
  lookup takes longer than `timeout`.
  """
  def resolve(host, resolver, timeout, server \\ __MODULE__) do
    with :ok <- NetworkPolicy.check_host(host) do
      name = NetworkPolicy.hostname(host)

      result =
        case NetworkPolicy.parse_ip(name) do
          {:ok, address} -> {:ok, [address]}
          :error when is_function(resolver, 1) -> answer(resolver.(name))
          :error -> shared(server, String.downcase(name), timeout)
        end

      with {:error, :blocked} <- result, do: {:error, {:ssrf_blocked, name}}
    end
  end

  defp shared(server, name, timeout) do
    GenServer.call(server, {:resolve, name}, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :dns_timeout}
    :exit, _reason -> {:error, :dns_failure}
  end

  defp answer({:ok, addresses}) when is_list(addresses), do: answer(addresses)

  defp answer([_ | _] = addresses) do
    if Enum.all?(addresses, &NetworkPolicy.public_ip?/1),
      do: {:ok, Enum.take(addresses, @max_addresses)},
      else: {:error, :blocked}
  end

  defp answer({:error, :nxdomain}), do: {:error, :nxdomain}
  defp answer(_other), do: {:error, :dns_failure}

  @doc "Asks the resolver of the operating system."
  def lookup(name) do
    host = String.to_charlist(name)

    addresses =
      for family <- [:inet, :inet6],
          {:ok, found} <- [:inet.getaddrs(host, family)],
          address <- found,
          do: address

    if addresses == [], do: {:error, missing(host)}, else: addresses
  end

  # `:inet` reports each failure of the system resolver as `:nxdomain`. Only a name
  # server's own answer proves that the name does not exist.
  defp missing(host) do
    case :inet_res.getbyname(host ++ ~c".", :a, @proof_timeout) do
      {:error, :nxdomain} -> :nxdomain
      _other -> :dns_failure
    end
  end

  @impl true
  def init(options) do
    {:ok,
     %{
       lookup: Keyword.get(options, :lookup, &__MODULE__.lookup/1),
       ttl: Keyword.fetch!(options, :ttl),
       max_hosts: Keyword.get(options, :max_hosts, @max_hosts),
       kept: %{},
       running: %{}
     }}
  end

  @impl true
  def handle_call({:resolve, name}, from, state) do
    case state do
      %{kept: %{^name => {addresses, expires_at}}} ->
        if now() < expires_at,
          do: {:reply, {:ok, addresses}, state},
          else: {:noreply, wait(state, name, from)}

      _state ->
        {:noreply, wait(state, name, from)}
    end
  end

  defp wait(%{running: running} = state, name, from) do
    case running do
      %{^name => run} -> put_in(state.running[name], %{run | waiters: [from | run.waiters]})
      _running -> start(state, name, %{waiters: [from], again?: true})
    end
  end

  defp start(state, name, run) do
    {_pid, monitor} = spawn_monitor(__MODULE__, :query, [state.lookup, name])
    put_in(state.running[name], Map.put(run, :monitor, monitor))
  end

  # The exit reason has the answer, so the server gets either that or the death.
  @doc false
  @spec query((String.t() -> term), String.t()) :: no_return
  def query(lookup, name), do: exit({:answer, answer(lookup.(name))})

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    {name, run} = Enum.find(state.running, fn {_name, run} -> run.monitor == monitor end)

    case reason do
      {:answer, answer} -> {:noreply, state |> finish(name, run, answer) |> keep(name, answer)}
      _died when run.again? -> {:noreply, start(state, name, %{run | again?: false})}
      _died -> {:noreply, finish(state, name, run, {:error, :dns_failure})}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp finish(state, name, run, answer) do
    Enum.each(run.waiters, &GenServer.reply(&1, answer))
    %{state | running: Map.delete(state.running, name)}
  end

  defp keep(%{ttl: ttl} = state, name, {:ok, addresses}) when ttl > 0 do
    kept = Map.delete(state.kept, name)

    kept =
      if map_size(kept) < state.max_hosts do
        kept
      else
        {oldest, _entry} = Enum.min_by(kept, fn {_name, {_addresses, expiry}} -> expiry end)
        Map.delete(kept, oldest)
      end

    %{state | kept: Map.put(kept, name, {addresses, now() + ttl})}
  end

  defp keep(state, _name, _answer), do: state

  defp now, do: System.monotonic_time(:millisecond)
end

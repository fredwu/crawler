defmodule Crawler.HTTP.Supervisor do
  @moduledoc false

  # Owns the connection pools and the address lookups. `:rest_for_one` keeps `Pools` and
  # the pools that it counts together: when `Pools` ends, its pools end too.

  use Supervisor

  alias Crawler.HTTP.Addresses
  alias Crawler.HTTP.Pools

  @max_pools 512
  @dns_cache_ttl 30_000

  def start_link(_options), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_options) do
    await_ends()

    children = [
      # Finch starts a pool by itself only when the leased one just ended.
      {Finch, name: Pools.finch(), pools: %{default: [pool_max_idle_time: Pools.idle_time()]}},
      {Pools, max: setting(:max_pools, @max_pools, 1)},
      {DynamicSupervisor, name: Pools.supervisor()},
      {Addresses, ttl: setting(:dns_cache_ttl, @dns_cache_ttl, 0)}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  # The children of a killed supervisor end by themselves, and keep their names until then.
  # To start without them would fail, and a few such failures stop the application.
  defp await_ends do
    for name <- [Module.concat(Pools.finch(), Supervisor), Pools, Pools.supervisor(), Addresses] do
      monitor = Process.monitor(name)

      receive do
        {:DOWN, ^monitor, :process, _name, _reason} -> :ok
      end
    end
  end

  defp setting(key, default, minimum) do
    case Application.get_env(:crawler, key, default) do
      value when is_integer(value) and value >= minimum -> value
      value -> raise ArgumentError, "invalid :crawler setting #{key}: #{inspect(value)}"
    end
  end
end

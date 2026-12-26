defmodule Crawler.HTTP.PoolsTest do
  use ExUnit.Case, async: true

  alias Crawler.HTTP.Pools

  test "leases of one origin and one set of options share a pool" do
    pools = start(10)
    first = lease(pools, "http://one.example")

    assert lease(pools, "http://one.example") == first
    assert lease(pools, "http://two.example").tag != first.tag
    assert lease(pools, "https://one.example").tag != first.tag
    assert lease(pools, "http://one.example", size: 7).tag != first.tag
    assert map_size(:sys.get_state(pools).pools) == 4
  end

  test "a new pool takes the place of the one that is idle the longest" do
    pools = start(2)
    first = lease(pools, "http://one.example")
    second = lease(pools, "http://two.example")
    assert lease(pools, "http://one.example") == first

    monitor = monitor(second)
    lease(pools, "http://three.example")
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    assert running?(first)
    assert map_size(:sys.get_state(pools).pools) == 2
  end

  test "at the limit, a pool in use stays and a new one is refused" do
    pools = start(2)
    {first, holder} = hold(pools, "http://one.example")
    {second, _holder} = hold(pools, "http://two.example")

    assert Pools.lease(pool("http://three.example"), [], & &1, pools) ==
             {:error, :pool_exhausted}

    assert running?(first)
    assert running?(second)
    assert lease(pools, "http://one.example") == first

    monitor = monitor(first)
    send(holder, :release)
    assert_receive {:released, ^holder}
    assert %Finch.Pool{} = lease(pools, "http://three.example")
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    assert running?(second)
  end

  test "a request that dies gives its lease back" do
    pools = start(1)
    {first, holder} = hold(pools, "http://one.example")
    monitor = monitor(first)

    Process.exit(holder, :kill)
    assert_receive {:DOWN, _holder, :process, ^holder, :killed}
    Crawler.TestHelpers.wait(fn -> assert :sys.get_state(pools).leases == %{} end)

    assert %Finch.Pool{} = lease(pools, "http://two.example")
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
  end

  test "a pool stops after its idle time, and not while it is in use" do
    pools = start(10)
    {held, holder} = hold(pools, "http://one.example", pool_max_idle_time: 0)
    assert lease(pools, "http://one.example", pool_max_idle_time: 0) == held
    idle = lease(pools, "http://two.example", pool_max_idle_time: 0)
    assert_stopped(pools, idle)
    assert running?(held)

    monitor = monitor(held)
    send(holder, :release)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}

    again = lease(pools, "http://one.example", pool_max_idle_time: 0)
    assert again.tag != held.tag
  end

  test "a pool gets a finite idle time by default" do
    pools = start(10)
    lease(pools, "http://one.example")
    assert [%{idle_time: 60_000, idle: %{timer: timer}}] = Map.values(state(pools))
    assert is_integer(Process.read_timer(timer))
  end

  test "a pool that ends by itself is replaced" do
    pools = start(1)
    first = lease(pools, "http://one.example")
    monitor = monitor(first)
    [%{pid: pid}] = Map.values(state(pools))
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    Crawler.TestHelpers.wait(fn -> assert state(pools) == %{} end)

    assert lease(pools, "http://one.example").tag != first.tag
  end

  test "invalid pool options raise in the request and leave the pools running" do
    pools = start(1)

    assert_raise ArgumentError, ~r/unknown options/, fn ->
      lease(pools, "http://one.example", no_such_option: true)
    end

    assert %Finch.Pool{} = lease(pools, "http://one.example")
  end

  test "without the owner of the pools there is no pool" do
    assert Pools.lease(pool("http://one.example"), [], & &1, :no_such_server) ==
             {:error, :pool_not_available}
  end

  defp start(max), do: start_supervised!({Pools, name: nil, max: max})
  defp state(pools), do: :sys.get_state(pools).pools
  defp pool(url), do: Finch.Pool.new(url)

  defp lease(pools, url, options \\ []), do: Pools.lease(pool(url), options, & &1, pools)

  defp hold(pools, url, options \\ []) do
    owner = self()

    {holder, _monitor} =
      spawn_monitor(fn ->
        Pools.lease(
          pool(url),
          options,
          fn pool ->
            send(owner, {:held, self(), pool})

            receive do
              :release -> :ok
            end
          end,
          pools
        )

        send(owner, {:released, self()})
      end)

    assert_receive {:held, ^holder, pool}
    {pool, holder}
  end

  defp running?(pool), do: match?({:ok, _pid}, Finch.find_pool(Pools.finch(), pool))

  defp monitor(pool) do
    {:ok, pid} = Finch.find_pool(Pools.finch(), pool)
    Process.monitor(pid)
  end

  defp assert_stopped(pools, pool) do
    Crawler.TestHelpers.wait(fn ->
      refute Enum.any?(state(pools), fn {_key, entry} -> entry.pool == pool end)
      refute running?(pool)
    end)
  end
end

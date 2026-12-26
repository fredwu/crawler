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

    assert lease(pools, "http://three.example") == {:error, :pool_exhausted}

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

    Process.monitor(holder)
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

  test "an invalid idle time raises in the request and leaves the pools running" do
    pools = start(1)
    first = lease(pools, "http://one.example")

    for time <- [-1, 1.5, nil, "1", :never] do
      assert_raise ArgumentError, ~r/:pool_max_idle_time/, fn ->
        lease(pools, "http://two.example", pool_max_idle_time: time)
      end
    end

    # It did not take the place of the idle pool either.
    assert lease(pools, "http://one.example") == first

    for time <- [:infinity, 10_000_000_000_000] do
      pools = start(1)

      assert %Finch.Pool{} = lease(pools, "http://one.example", pool_max_idle_time: time)
      assert [%{idle: %{}}] = Map.values(state(pools))
    end
  end

  test "without the owner of the pools there is no pool" do
    assert lease(:no_such_server, "http://one.example") == {:error, :pool_not_available}
  end

  describe "a pool that closes" do
    test "to make place keeps it, and the request that needs it waits" do
      pools = start(2)
      {held, _holder} = hold(pools, "http://held.example")
      lease(pools, "http://one.example")
      [closing] = for {_key, %{leases: 0, pid: pid}} <- state(pools), do: pid
      :ok = :sys.suspend(closing)

      waiting = ask(pools, "http://two.example")
      await_waiting(pools, 1)
      assert closing(pools) == 1

      # The server still serves the pools that are open.
      assert lease(pools, "http://held.example") == held

      monitor = Process.monitor(closing)
      :sys.resume(closing)
      assert %Finch.Pool{} = Task.await(waiting, :infinity)
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    end

    test "after its idle time also keeps its place, without a second one that ends" do
      pools = start(2)
      idle = lease(pools, "http://idle.example")
      closing = suspend(pools, "http://one.example")

      waiting = ask(pools, "http://two.example")
      await_waiting(pools, 1)
      assert running?(idle)

      :sys.resume(closing)
      assert %Finch.Pool{} = Task.await(waiting, :infinity)
      assert running?(idle)
    end

    test "gives its place to the first that waits, and equal ones share a pool" do
      pools = start(2)
      first = suspend(pools, "http://one.example")
      second = suspend(pools, "http://two.example")

      third = hold_later(pools, "http://three.example")
      await_waiting(pools, 1)
      fourth = hold_later(pools, "http://four.example")
      await_waiting(pools, 2)
      again = hold_later(pools, "http://three.example")
      await_waiting(pools, 3)
      assert closing(pools) == 2

      # Each place to come is taken.
      assert lease(pools, "http://five.example") == {:error, :pool_exhausted}

      :sys.resume(second)
      assert_receive {:held, ^third, pool}
      assert_receive {:held, ^again, ^pool}

      assert %{waiting: [{{%{host: "four.example"}, _options}, _new, [_request]}]} =
               :sys.get_state(pools)

      :sys.resume(first)
      assert_receive {:held, ^fourth, other}
      assert other != pool
    end

    test "is not waited for longer than the limit of a request" do
      pools = start(1)
      closing = suspend(pools, "http://one.example")

      assert lease(pools, "http://two.example", [], 0) == {:error, :pool_exhausted}
      assert lease(pools, "http://two.example", [], 5) == {:error, :pool_exhausted}
      assert %{waiting: [], leases: leases} = :sys.get_state(pools)
      assert leases == %{}

      waiting = ask(pools, "http://two.example")
      await_waiting(pools, 1)
      :sys.resume(closing)
      assert %Finch.Pool{} = Task.await(waiting, :infinity)
    end

    test "does not start a pool for a request that died" do
      pools = start(1)
      closing = suspend(pools, "http://one.example")
      dead = hold_later(pools, "http://two.example")
      await_waiting(pools, 1)
      Process.exit(dead, :kill)
      await_waiting(pools, 0)

      waiting = hold_later(pools, "http://three.example")
      await_waiting(pools, 1)
      :sys.resume(closing)
      assert_receive {:held, ^waiting, _pool}
      assert [%{leases: 1, pool: %{host: "three.example"}}] = Map.values(state(pools))
    end
  end

  defp start(max), do: start_supervised!({Pools, name: nil, max: max}, id: make_ref())
  defp state(pools), do: :sys.get_state(pools).pools
  defp closing(pools), do: MapSet.size(:sys.get_state(pools).closing)
  defp pool(url), do: Finch.Pool.new(url)

  defp lease(pools, url, options \\ [], limit \\ :infinity),
    do: Pools.lease(pool(url), options, limit, & &1, pools)

  defp ask(pools, url), do: Task.async(fn -> lease(pools, url) end)

  defp await_waiting(pools, count) do
    Crawler.TestHelpers.wait(fn ->
      waiting = :sys.get_state(pools).waiting
      assert Enum.sum(for {_key, _new, requests} <- waiting, do: length(requests)) == count
    end)
  end

  # A suspended supervisor does not end, like one whose connections wait for their peer.
  defp suspend(pools, url) do
    {pool, holder} = hold(pools, url, pool_max_idle_time: 0)
    closing = closing(pools)
    [pid] = for {_key, %{pool: ^pool, pid: pid}} <- state(pools), do: pid
    :ok = :sys.suspend(pid)
    send(holder, :release)
    Crawler.TestHelpers.wait(fn -> assert closing(pools) == closing + 1 end)
    pid
  end

  defp hold(pools, url, options \\ []) do
    holder = hold_later(pools, url, options)
    assert_receive {:held, ^holder, pool}
    {pool, holder}
  end

  defp hold_later(pools, url, options \\ []) do
    owner = self()

    spawn(fn ->
      Pools.lease(
        pool(url),
        options,
        :infinity,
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

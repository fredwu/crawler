defmodule Crawler.HTTP.AddressesTest do
  use ExUnit.Case, async: true

  alias Crawler.HTTP.Addresses

  @public {93, 184, 216, 34}
  @other {93, 184, 216, 35}

  test "requests for one host share one lookup, and its answer stays" do
    server = start(held_lookup(self()))
    waiting = for _request <- 1..20, do: Task.async(fn -> resolve(server, "One.example") end)

    assert_receive {:lookup, "one.example", lookup}
    await_waiters(server, "one.example", 20)
    send(lookup, {:answer, [@public]})

    assert Enum.uniq(Task.await_many(waiting)) == [{:ok, [@public]}]
    assert resolve(server, "one.example") == {:ok, [@public]}
    assert resolve(server, "one.example.") == {:ok, [@public]}
    refute_received {:lookup, _name, _pid}
  end

  test "an old answer is looked up again, and a private one is blocked" do
    server = start(held_lookup(self()))
    first = Task.async(fn -> resolve(server, "moves.example") end)
    assert_receive {:lookup, "moves.example", lookup}
    send(lookup, {:answer, [@public]})
    assert Task.await(first) == {:ok, [@public]}

    :sys.replace_state(server, fn state ->
      put_in(state.kept["moves.example"], {[@public], System.monotonic_time(:millisecond)})
    end)

    for addresses <- [[{127, 0, 0, 1}], [@public, {10, 0, 0, 1}]] do
      again = Task.async(fn -> resolve(server, "moves.example") end)
      assert_receive {:lookup, "moves.example", lookup}
      send(lookup, {:answer, addresses})
      assert Task.await(again) == {:error, {:ssrf_blocked, "moves.example"}}
    end
  end

  test "failures are told apart and none is kept" do
    owner = self()

    server =
      start(fn name ->
        send(owner, {:lookup, name})
        if name == "none.example", do: {:error, :nxdomain}, else: {:error, :dns_failure}
      end)

    for {name, reason} <- [{"none.example", :nxdomain}, {"broken.example", :dns_failure}],
        _time <- 1..2 do
      assert resolve(server, name) == {:error, reason}
      assert_received {:lookup, ^name}
    end

    assert :sys.get_state(server).kept == %{}
  end

  test "the number of kept answers has a limit, and the oldest one goes first" do
    owner = self()

    lookup = fn name ->
      send(owner, {:lookup, name})
      [@public]
    end

    server = start(lookup, max_hosts: 3)

    for number <- 1..10 do
      assert resolve(server, "#{number}.example") == {:ok, [@public]}
      assert map_size(:sys.get_state(server).kept) <= 3
      assert_received {:lookup, _name}
    end

    assert resolve(server, "10.example") == {:ok, [@public]}
    refute_received {:lookup, _name}
    assert resolve(server, "1.example") == {:ok, [@public]}
    assert_received {:lookup, "1.example"}
  end

  test "a lifetime of 0 keeps nothing" do
    owner = self()

    lookup = fn name ->
      send(owner, {:lookup, name})
      [@public]
    end

    server = start(lookup, ttl: 0)

    for _time <- 1..2 do
      assert resolve(server, "one.example") == {:ok, [@public]}
      assert_received {:lookup, "one.example"}
    end

    assert :sys.get_state(server).kept == %{}
  end

  test "a request stops to wait at its own limit, and the others go on" do
    server = start(held_lookup(self()))
    patient = Task.async(fn -> resolve(server, "slow.example") end)
    assert_receive {:lookup, "slow.example", lookup}

    assert Addresses.resolve("slow.example", nil, 1, server) == {:error, :dns_timeout}

    send(lookup, {:answer, [@public]})
    assert Task.await(patient) == {:ok, [@public]}
    refute_received _late_answer
  end

  test "the requests outlive a process that does their lookup" do
    server = start(held_lookup(self()))
    waiting = for _request <- 1..3, do: Task.async(fn -> resolve(server, "dies.example") end)
    assert_receive {:lookup, "dies.example", lookup}
    await_waiters(server, "dies.example", 3)

    Process.exit(lookup, :kill)
    assert_receive {:lookup, "dies.example", next}
    send(next, {:answer, [@public]})
    assert Enum.uniq(Task.await_many(waiting)) == [{:ok, [@public]}]
  end

  test "a lookup that always dies is a failure" do
    server = start(fn _name -> exit(:broken) end)
    assert resolve(server, "dies.example") == {:error, :dns_failure}
    assert :sys.get_state(server).running == %{}
  end

  test "a resolver of the caller uses neither the shared lookups nor their answers" do
    server = start(fn _name -> [@public] end)
    assert resolve(server, "both.example") == {:ok, [@public]}

    for resolver <- [fn "both.example" -> [@other] end, fn "both.example" -> {:ok, [@other]} end] do
      assert Addresses.resolve("both.example", resolver, 5_000, server) == {:ok, [@other]}
    end

    assert Addresses.resolve("own.example", fn _ -> [@other] end, 5_000, server) ==
             {:ok, [@other]}

    assert resolve(server, "both.example") == {:ok, [@public]}
    refute is_map_key(:sys.get_state(server).kept, "own.example")

    for {answer, reason} <- [
          {{:error, :nxdomain}, :nxdomain},
          {{:error, :timeout}, :dns_failure},
          {[], :dns_failure},
          {[{127, 0, 0, 1}], {:ssrf_blocked, "own.example"}}
        ] do
      assert Addresses.resolve("own.example", fn _ -> answer end, 5_000, server) ==
               {:error, reason}
    end
  end

  test "an address needs no lookup, and a local name is blocked before one" do
    resolver = fn _name -> flunk("looked up") end
    assert Addresses.resolve("93.184.216.34", resolver, 0) == {:ok, [@public]}
    assert Addresses.resolve("127.1", resolver, 0) == {:error, {:ssrf_blocked, "127.1"}}

    assert Addresses.resolve("printer.local", resolver, 0) ==
             {:error, {:ssrf_blocked, "printer.local"}}
  end

  test "a server that is not running is a failure" do
    assert Addresses.resolve("one.example", nil, 5_000, :no_such_server) ==
             {:error, :dns_failure}
  end

  defp start(lookup, options \\ []) do
    options = Keyword.merge([name: nil, ttl: 60_000, lookup: lookup], options)
    start_supervised!({Addresses, options})
  end

  defp resolve(server, host), do: Addresses.resolve(host, nil, 5_000, server)

  defp held_lookup(owner) do
    fn name ->
      send(owner, {:lookup, name, self()})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  defp await_waiters(server, name, count) do
    Crawler.TestHelpers.wait(fn ->
      assert length(:sys.get_state(server).running[name].waiters) == count
    end)
  end
end

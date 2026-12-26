defmodule Crawler.HTTP.LifetimeTest do
  # In a VM of its own because the tests kill supervised processes, count all processes, and
  # replace the resolver of the VM.
  use Crawler.OwnVM

  import Crawler.TestHelpers

  alias Crawler.Deadline
  alias Crawler.DirectRequest
  alias Crawler.HTTP.Addresses
  alias Crawler.HTTP.Pools
  alias Crawler.LoopbackDNS
  alias Crawler.LoopbackServer
  alias Crawler.Store
  alias Crawler.StubNetwork

  @ip {93, 184, 216, 34}

  test "a crawl of 52 pages of one host makes one lookup" do
    LoopbackDNS.start(%{"example.com" => @ip})

    links = for page <- 1..51, into: "", do: ~s|<a href="/page/#{page}">page</a>|
    port = LoopbackServer.start(fn path -> if path == "/hub", do: links, else: "page" end)

    {:ok, opts} =
      start_crawl("http://example.com/hub",
        allow_private_hosts: false,
        allow_unpinned_transport: false,
        respect_robots: false,
        workers: 10,
        interval: 0,
        max_depths: 2,
        req_options: StubNetwork.req_options(fn @ip, _left -> {:ok, port} end)
      )

    wait(fn ->
      for page <- 1..51,
          do: assert(Store.find_processed({"http://example.com/page/#{page}", opts.scope}))
    end)

    # Each lookup asks for the IPv4 addresses once.
    assert Enum.count(queries(), &(&1 == {"example.com", 1})) == 1
  end

  test "the resolver of the system tells a missing name from a failure" do
    LoopbackDNS.start(%{"broken.example" => :servfail})
    assert Addresses.lookup("missing.example") == {:error, :nxdomain}
    assert Addresses.lookup("broken.example") == {:error, :dns_failure}
  end

  test "the end of the transport leaves a running crawl and its Store alone" do
    test = self()

    port =
      LoopbackServer.start(fn
        "/hub" ->
          ~s|<a href="/held">held</a><a href="/later">later</a>|

        "/held" ->
          send(test, {:held, self()})

          receive do
            :answer -> "held"
          end

        "/later" ->
          "later"
      end)

    url = "http://127.0.0.1:#{port}"
    store = Process.whereis(Store)

    {:ok, opts} =
      start_crawl(url <> "/hub",
        respect_robots: false,
        workers: 1,
        interval: 0,
        max_depths: 2,
        retry_sleep: fn _delay ->
          send(test, {:retrying, self()})
          receive do: (:retry -> :ok)
        end
      )

    assert_receive {:held, server}
    assert Store.find_processed({url <> "/hub", opts.scope})

    for name <- [Pools.supervisor(), Pools, Crawler.HTTP.Supervisor], do: kill(name)

    # It answers once all of its children run, and a retry before that can fail again.
    Supervisor.which_children(Crawler.HTTP.Supervisor)
    send(server, :answer)
    answer_all(url, opts.scope)
    assert Store.find_processed({url <> "/hub", opts.scope})
    assert Process.whereis(Store) == store
  end

  test "the end of the Store leaves the pools and their connections open" do
    owner = self()
    port = LoopbackServer.start(fn _path -> inspect(self()) end)
    url = "http://127.0.0.1:#{port}/"

    connect = fn {127, 0, 0, 1}, _left ->
      send(owner, :connected)
      {:ok, port}
    end

    options = [url: url, req_options: StubNetwork.req_options(connect)]
    assert {:ok, %{body: connection}} = DirectRequest.make(options)
    pools = Process.whereis(Pools)

    kill(Store)
    assert {:ok, %{body: ^connection}} = DirectRequest.make(options)
    assert Process.whereis(Pools) == pools
    assert_received :connected
    refute_received :connected
  end

  test "the pools of 121 origins end after their idle time, with all their processes" do
    test = self()
    {pools, processes} = count()

    connect = fn _address, _left ->
      send(test, {:connecting, self()})

      receive do
        :refuse -> {:error, :econnrefused}
      end
    end

    options = [
      conn_opts: StubNetwork.req_options(connect)[:connect_options],
      pool_max_idle_time: 0
    ]

    requests =
      for port <- 1..121 do
        url = "http://127.0.0.1:#{port}/"

        Task.async(fn ->
          DirectRequest.make(url: url, timeout: :infinity, req_options: [finch: options])
        end)
      end

    connecting =
      for _request <- requests do
        assert_receive {:connecting, pid}
        pid
      end

    {open_pools, open_processes} = count()
    assert open_pools == pools + 121
    assert open_processes >= processes + 2 * 121

    for pid <- connecting, do: send(pid, :refuse)

    for result <- Task.await_many(requests),
        do: assert({:error, {:transport, %{reason: :econnrefused}}} = result)

    wait(fn ->
      {left_pools, left_processes} = count()
      assert left_pools == pools
      assert left_processes <= processes
    end)
  end

  test "a wait for the place of a pool that closes is a part of the time to connect" do
    Application.put_env(:crawler, :max_pools, 1)
    restart_transport()

    on_exit(fn ->
      Application.delete_env(:crawler, :max_pools)
      restart_transport()
    end)

    [first, second] = for _ <- 1..2, do: LoopbackServer.start(fn _path -> "ok" end)

    get = fn port, options ->
      DirectRequest.make([url: "http://127.0.0.1:#{port}/"] ++ options)
    end

    assert {:ok, %{body: "ok"}} = get.(first, [])
    [%{pid: closing}] = Map.values(:sys.get_state(Pools).pools)
    :ok = :sys.suspend(closing)

    for options <- [[], [req_options: [finch: [protocols: [:http2]]]]] do
      assert {:error, {:transport, %{reason: :pool_exhausted}}} =
               get.(second, [timeout: 20] ++ options)
    end

    assert get.(second, timeout: :infinity, deadline: Deadline.after_ms(20)) ==
             {:error, {:deadline, :attempt}}

    waiting = Task.async(fn -> get.(second, timeout: :infinity) end)
    wait(fn -> assert [_waiting] = :sys.get_state(Pools).waiting end)
    :sys.resume(closing)
    assert {:ok, %{body: "ok"}} = Task.await(waiting, :infinity)
  end

  test "an invalid idle time fails its request alone" do
    pools = Process.whereis(Pools)
    port = LoopbackServer.start(fn _path -> "ok" end)
    url = "http://127.0.0.1:#{port}/"

    assert_raise ArgumentError, ~r/:pool_max_idle_time/, fn ->
      DirectRequest.make(url: url, req_options: [finch: [pool_max_idle_time: -1]])
    end

    assert {:ok, %{body: "ok"}} = DirectRequest.make(url: url)
    assert Process.whereis(Pools) == pools
  end

  defp answer_all(url, scope) do
    wait(fn ->
      receive do
        {:held, server} -> send(server, :answer)
        {:retrying, worker} -> send(worker, :retry)
      after
        0 -> :ok
      end

      assert Store.find_processed({url <> "/held", scope})
      assert Store.find_processed({url <> "/later", scope})
    end)
  end

  defp count, do: {map_size(:sys.get_state(Pools).pools), length(Process.list())}

  # The settings of the transport are read when it starts.
  defp restart_transport do
    :ok = Supervisor.terminate_child(Crawler.Supervisor, Crawler.HTTP.Supervisor)
    {:ok, _pid} = Supervisor.restart_child(Crawler.Supervisor, Crawler.HTTP.Supervisor)
  end

  # Waits for the next process, so that a later kill cannot use up the restarts at once.
  defp kill(name) do
    pid = Process.whereis(name)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    wait(fn -> assert Process.whereis(name) not in [nil, pid] end)
  end

  defp queries do
    receive do
      {:dns_query, name, type} -> [{name, type} | queries()]
    after
      0 -> []
    end
  end
end

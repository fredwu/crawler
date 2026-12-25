defmodule Crawler.SharedScopeQueueTest do
  use Crawler.TestCase, async: true

  alias Crawler.Store

  alias Crawler.StoreInspection

  for event <- [:stop, :feeder_failure] do
    test "#{event} retires only one queue's work in a shared scope", context do
      exercise_retirement(unquote(event), context)
    end
  end

  # The worker that the stop frees is there while the owner of the queue has not ended yet.
  test "a stop frees no worker for the job of another scope", context do
    %{site: site, url: url, req_options: req_options} = context
    parent = self()
    {:ok, requests} = Agent.start_link(fn -> %{} end)

    for {path, blocked} <- [{"/retire/owner", :owner}, {"/retire/kept", nil}],
        do:
          ReqTestSite.stub(
            site,
            "GET",
            path,
            &route_response(&1, parent, requests, path, blocked)
          )

    owner = start_crawl(url <> "/retire/owner", unique_scope("stop"), req_options)
    assert_receive {:blocked, :owner, handler}
    on_exit(fn -> send(handler, :release) end)
    scope = unique_scope("stop-other")
    start_crawl(url <> "/retire/kept", scope, req_options, queue: owner[:queue])

    stopping =
      Task.async(fn ->
        true = :erlang.suspend_process(owner[:queue_owner])
        spawn_link(fn -> Crawler.stop(owner) end)
        wait(fn -> refute Store.current?(owner[:scope], owner[:generation], owner[:queue]) end)
        Process.sleep(40)
        true = :erlang.resume_process(owner[:queue_owner])
      end)

    monitor = Process.monitor(owner[:queue_owner])
    assert Task.await(stopping, 10_000)
    assert_receive {:DOWN, ^monitor, :process, _, _}
    refute is_map_key(Agent.get(requests, & &1), "/retire/kept")
  end

  test "a registered external queue uses one PID ownership identity", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    parent = self()
    scope = unique_scope("named-queue")
    name = :crawler_test_external_queue
    queue = external_queue(name)
    on_exit(fn -> Store.drop_scope(scope) end)

    ReqTestSite.expect_once(site, "GET", "/named-queue", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "named")
    end)

    ReqTestSite.expect_once(site, "GET", "/named-queue/resumed", fn conn ->
      send(parent, :resumed_fetch)

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "resumed")
    end)

    opts = start_crawl(url <> "/named-queue", scope, req_options, queue: name)
    assert opts[:queue] == queue
    assert opts[:queue_name] == name
    assert opts[:queue_owner] == nil
    assert Store.queue_record(queue) == nil

    await_idle(opts)
    assert Store.find_processed({url <> "/named-queue", scope})
    assert Store.ops_count(scope) == 1
    assert StoreInspection.pending_count(scope) == 0
    assert StoreInspection.inflight_count(scope) == 0
    assert StoreInspection.queue_scopes(queue) == [scope]

    Crawler.pause(opts)
    assert {:paused, _, _} = OPQ.info(name)
    assert {:ok, paused} = start_crawl(url <> "/named-queue/resumed", opts)
    assert paused[:queue] == queue
    assert paused[:queue_name] == name
    assert paused[:queue_owner] == nil
    assert StoreInspection.pending_count(scope) == 1
    assert StoreInspection.inflight_count(scope) == 0

    wait(fn ->
      assert {:paused, %OPQ.Queue{data: data}, _} = OPQ.info(name)
      assert :queue.len(data) == 1
    end)

    refute Crawler.running?(paused)
    refute_receive :resumed_fetch

    Crawler.resume(paused)
    assert_receive :resumed_fetch
    await_idle(paused)
    assert Store.find_processed({url <> "/named-queue/resumed", scope})
    assert Store.ops_count(scope) == 2
    assert StoreInspection.pending_count(scope) == 0
    assert StoreInspection.inflight_count(scope) == 0
    assert StoreInspection.queue_scopes(queue) == [scope]
    assert Store.queue_record(queue) == nil

    assert :ok = Crawler.stop(paused)
    assert Process.alive?(queue)
    refute Store.find({url <> "/named-queue", scope})
    refute Store.find({url <> "/named-queue/resumed", scope})
    assert Process.whereis(name) == queue
    assert StoreInspection.queue_scopes(queue) == []
  end

  test "a rebound queue name cannot redirect controls or status for old crawl options", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    parent = self()
    scope = unique_scope("rebound-old-queue")
    replacement_scope = unique_scope("rebound-new-queue")
    name = :crawler_test_rebound_queue
    old_queue = external_queue(name)
    on_exit(fn -> Store.drop_scope(scope) end)
    on_exit(fn -> Store.drop_scope(replacement_scope) end)

    ReqTestSite.expect_once(site, "GET", "/rebound/initial", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "initial")
    end)

    ReqTestSite.expect_once(site, "GET", "/rebound/old", fn conn ->
      send(parent, {:old_queue_fetch, self()})

      receive do
        :release ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "text/html")
          |> Plug.Conn.resp(200, "old")
      end
    end)

    ReqTestSite.expect_once(site, "GET", "/rebound/new", fn conn ->
      send(parent, :new_queue_fetch)
      conn |> Plug.Conn.put_resp_header("content-type", "text/html") |> Plug.Conn.resp(200, "new")
    end)

    old = start_crawl(url <> "/rebound/initial", scope, req_options, queue: name)
    await_idle(old)
    assert old[:queue] == old_queue
    assert old[:queue_name] == name
    assert Process.unregister(name)
    replacement_queue = external_queue(name)
    assert Process.whereis(name) == replacement_queue

    Crawler.pause(old)
    assert {:paused, _, _} = GenStage.call(old_queue, :info)
    assert {:normal, _, _} = OPQ.info(name)
    assert {:ok, pending_old} = start_crawl(url <> "/rebound/old", old)
    assert pending_old[:queue] == old_queue
    refute pending_old[:queue_name]
    assert StoreInspection.pending_count(scope) == 1
    refute Crawler.running?(old)
    refute Crawler.running?(pending_old)
    assert {:normal, _, _} = OPQ.info(name)

    OPQ.pause(replacement_queue)
    assert {:paused, _, _} = OPQ.info(name)
    replacement = start_crawl(url <> "/rebound/new", replacement_scope, req_options, queue: name)
    assert replacement[:queue] == replacement_queue
    assert StoreInspection.pending_count(replacement_scope) == 1

    Crawler.resume(old)
    assert_receive {:old_queue_fetch, handler}
    on_exit(fn -> send(handler, :release) end)
    assert Crawler.running?(old)
    assert {:paused, _, _} = OPQ.info(name)
    refute_receive :new_queue_fetch

    send(handler, :release)
    await_idle(pending_old)
    assert Store.find_processed({url <> "/rebound/old", scope})
    assert :ok = Crawler.stop(old)
    assert Process.alive?(old_queue)
    assert Process.alive?(replacement_queue)
    assert Store.queue_record(old_queue) == nil
    assert Store.queue_record(replacement_queue) == nil
    assert StoreInspection.queue_scopes(old_queue) == []
    assert StoreInspection.queue_scopes(replacement_queue) == [replacement_scope]
    assert StoreInspection.pending_count(replacement_scope) == 1

    Crawler.resume(replacement)
    assert_receive :new_queue_fetch
    await_idle(replacement)
    assert Store.find_processed({url <> "/rebound/new", replacement_scope})
    assert :ok = Crawler.stop(replacement)
    assert Process.alive?(old_queue)
    assert Process.alive?(replacement_queue)
    assert Process.whereis(name) == replacement_queue
    assert StoreInspection.queue_scopes(replacement_queue) == []
  end

  defp external_queue(name) do
    {:links, before} = Process.info(self(), :links)
    {:ok, queue} = OPQ.init(name: name, worker: Crawler.Dispatcher.Worker, workers: 1)
    {:links, after_start} = Process.info(self(), :links)
    children = after_start -- before
    Enum.each(children, &Process.unlink/1)
    on_exit(fn -> Enum.each(children, &stop_external_process/1) end)
    queue
  end

  defp stop_external_process(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :shutdown)
  catch
    :exit, _ -> :ok
  end

  defp exercise_retirement(event, %{site: site, url: url, req_options: req_options}) do
    parent = self()
    owner_scope = unique_scope("retire-owner")
    shared_scope = unique_scope("retire-shared")
    {:ok, requests} = Agent.start_link(fn -> %{} end)

    install_routes(site, parent, requests)

    owner = start_crawl(url <> "/retire/owner", owner_scope, req_options, workers: 2)
    on_exit(fn -> Crawler.stop(owner) end)
    assert_receive {:blocked, :owner, owner_handler}
    on_exit(fn -> send(owner_handler, :release) end)

    lost = start_crawl(url <> "/retire/lost", shared_scope, req_options, queue: owner[:queue])
    assert_receive {:blocked, :lost, lost_handler}
    on_exit(fn -> send(lost_handler, :release) end)

    start_crawl(url <> "/retire/lost-queued", shared_scope, req_options, queue: owner[:queue])

    survivor = start_crawl(url <> "/retire/kept", shared_scope, req_options)
    on_exit(fn -> Crawler.stop(survivor) end)

    wait(fn ->
      assert Store.find_processed({url <> "/retire/kept", shared_scope})
      assert StoreInspection.pending_count(shared_scope) == 2
      assert StoreInspection.inflight_count(shared_scope) == 1
    end)

    live = start_crawl(url <> "/retire/live", shared_scope, req_options, queue: survivor[:queue])
    assert_receive {:blocked, :live, live_handler}
    on_exit(fn -> send(live_handler, :release) end)

    start_crawl(url <> "/retire/live-queued", shared_scope, req_options, queue: survivor[:queue])

    assert StoreInspection.pending_count(shared_scope) == 4
    assert StoreInspection.inflight_count(shared_scope) == 2
    assert Store.ops_count(shared_scope) == 1

    monitors = monitor_owned_processes(owner, [owner_handler, lost_handler])
    retire(owner, event)
    await_down(monitors)

    assert Process.alive?(survivor[:queue_owner])
    assert Process.alive?(survivor[:queue])
    assert Process.alive?(live_handler)
    assert Store.generation(shared_scope) == survivor[:generation]
    assert StoreInspection.pending_count(shared_scope) == 2
    assert StoreInspection.inflight_count(shared_scope) == 1
    assert Store.ops_count(shared_scope) == 1
    assert Store.find_processed({url <> "/retire/kept", shared_scope})
    state = :sys.get_state(Store)
    target = live.target_handle
    generation = live.generation
    queue = live.queue

    assert %{
             status: {:running, claim},
             job: %{id: ^target, authority: {^shared_scope, ^generation, ^queue}}
           } =
             state.scheduler.frontier.jobs[target]

    assert state.scheduler.claims[claim].job == target
    assert state.scheduler.claims[claim].run == {shared_scope, generation}
    refute Store.find({url <> "/retire/lost", shared_scope})
    refute Crawler.running?(owner)
    refute Crawler.running?(lost)
    assert Crawler.running?(survivor)
    assert Map.get(Agent.get(requests, & &1), "/retire/lost-queued", 0) == 0

    assert {:error, :stale} =
             Store.complete_page(
               {url <> "/retire/lost", shared_scope},
               lost[:generation],
               owner[:queue],
               nil,
               true
             )

    assert StoreInspection.pending_count(shared_scope) == 2
    assert StoreInspection.inflight_count(shared_scope) == 1

    retry_abandoned_work(survivor, shared_scope, url, req_options, requests, live_handler)
  end

  defp install_routes(site, parent, requests) do
    routes = [
      {"/retire/owner", :owner},
      {"/retire/lost", :lost},
      {"/retire/live", :live},
      {"/retire/kept", nil},
      {"/retire/live-queued", nil},
      {"/retire/lost-queued", nil}
    ]

    Enum.each(routes, fn {path, blocked} ->
      ReqTestSite.expect(site, "GET", path, &route_response(&1, parent, requests, path, blocked))
    end)
  end

  defp route_response(conn, parent, requests, path, blocked) do
    count =
      Agent.get_and_update(requests, fn counts ->
        count = Map.get(counts, path, 0)
        {count, Map.put(counts, path, count + 1)}
      end)

    if blocked && count == 0 do
      send(parent, {:blocked, blocked, self()})

      receive do
        :release ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "text/html")
          |> Plug.Conn.resp(200, path)
      end
    else
      conn |> Plug.Conn.put_resp_header("content-type", "text/html") |> Plug.Conn.resp(200, path)
    end
  end

  defp retry_abandoned_work(survivor, shared_scope, url, req_options, requests, live_handler) do
    retry =
      start_crawl(url <> "/retire/lost", shared_scope, req_options,
        queue: survivor[:queue],
        max_pages: 4
      )

    send(live_handler, :release)
    await_idle(retry)

    for path <- ["kept", "live", "live-queued", "lost"] do
      assert Store.find_processed({url <> "/retire/" <> path, shared_scope}),
             inspect(
               for {_id, row} <- :sys.get_state(Store).scheduler.frontier.jobs,
                   elem(row.job.authority, 0) == shared_scope,
                   do: {row.job.logical_key, row.status, row.outcome}
             )
    end

    assert Store.ops_count(shared_scope) == 4
    assert StoreInspection.pending_count(shared_scope) == 0
    assert StoreInspection.inflight_count(shared_scope) == 0

    queued_retry =
      start_crawl(url <> "/retire/lost-queued", shared_scope, req_options,
        queue: survivor[:queue],
        max_pages: 5
      )

    await_idle(queued_retry)
    assert Store.find_processed({url <> "/retire/lost-queued", shared_scope})
    assert Store.ops_count(shared_scope) == 5
    assert StoreInspection.pending_count(shared_scope) == 0
    assert StoreInspection.inflight_count(shared_scope) == 0

    assert Agent.get(requests, & &1) == %{
             "/retire/owner" => 1,
             "/retire/lost" => 2,
             "/retire/live" => 1,
             "/retire/kept" => 1,
             "/retire/live-queued" => 1,
             "/retire/lost-queued" => 1
           }
  end

  defp start_crawl(page, scope, req_options, extra \\ []) do
    opts = [
      scope: scope,
      workers: 1,
      max_body: 1_048_576,
      max_analysis_bytes: 16_000_000,
      timeout: 10_000,
      retries: 0,
      store: Store,
      req_options: req_options
    ]

    {:ok, opts} = start_crawl(page, Keyword.merge(opts, extra))
    opts
  end

  defp monitor_owned_processes(opts, handlers) do
    {:links, links} = Process.info(opts[:queue_owner], :links)
    supervisor = Process.whereis(Crawler.QueueSupervisor)

    [opts[:queue_owner] | links -- [supervisor]]
    |> Kernel.++(handlers)
    |> Enum.uniq()
    |> Enum.map(fn pid -> {pid, Process.monitor(pid)} end)
  end

  defp retire(opts, :stop), do: Crawler.stop(opts)
  defp retire(opts, :feeder_failure), do: Process.exit(opts[:queue], :kill)

  defp await_down(monitors) do
    Enum.each(monitors, fn {pid, ref} ->
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end)
  end
end

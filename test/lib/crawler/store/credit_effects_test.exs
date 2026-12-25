defmodule Crawler.Store.CreditEffectsTest do
  # What a job has done when it gives way for credit is not done again. Sync because
  # the tests take the Store-wide retained budget away.
  use Crawler.TestCase, async: false

  alias Crawler.Store
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Scheduler
  alias Crawler.StoreCookieHelpers
  alias Crawler.StoreInspection

  defmodule Stubborn do
    def perform(fetch, opts) do
      send(:persistent_term.get(__MODULE__), {:perform, opts[:retries], opts[:retries_made]})
      first = fetch.()
      if first == {:error, :representation_deferred}, do: fetch.()
      if match?({:error, _}, first), do: {:error, :gave_up}, else: first
    end
  end

  setup do
    empty_store()
    :persistent_term.put(Stubborn, self())
    limit = :sys.get_state(Store).resources.limit

    on_exit(fn ->
      :persistent_term.erase(__MODULE__)
      give_room(%{limit: limit})
    end)

    %{limit: limit}
  end

  @cookie "id=one; Max-Age=3600"

  describe "a response that set a cookie" do
    for {name, private?} <- [shared: false, private: true] do
      @tag private?: private?
      test "is used again, and not requested again (#{name})", c do
        serve(fn conn -> html(Plug.Conn.put_resp_header(conn, "set-cookie", @cookie), "x") end)
        task = interrupted_fetch(c, c.private?, [], &publishes?/1)
        before = cookies(task)

        # The Store holds it for the job, once.
        holds = :sys.get_state(Store).holds
        assert [1] = for({_, %{source: count}} <- holds.receipts, do: count)
        assert %Store.Page{body: "x"} = finish(task)
        assert requests() == ["/a"]
        assert cookies(task) == before
        assert map_size(before.entries) == 1
        assert scheduler().kept == MapSet.new()
        wait(fn -> assert held_sources(task) == [] end)
      end
    end

    test "is what the job runs again with though others changed the cookies", c do
      serve(fn conn -> html(Plug.Conn.put_resp_header(conn, "set-cookie", @cookie), "x") end)
      task = interrupted_fetch(c, false, [], &publishes?/1)
      generation = Store.generation(task.scope)
      :ok = StoreCookieHelpers.save_cookies(task.scope, url("/a"), ["id=two"], generation)
      assert %Store.Page{body: "x"} = finish(task)
      assert requests() == ["/a"]
    end

    # The next hop waits for its body.
    test "is not requested again when it redirects", c do
      serve(fn
        %{request_path: "/a"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", @cookie)
          |> Plug.Conn.put_resp_header("location", "/b")
          |> Plug.Conn.send_resp(302, "")

        conn ->
          html(conn, "x")
      end)

      older = start_job(:older, :start)
      hook = arm(&saves_cookies?/1)
      task = start_fetch(false, [])
      worker = suspended(hook)
      take_room(older)
      resume(worker)
      assert_receive {:grown, {:error, :representation_deferred}}
      give_room(c)
      assert %Store.Page{body: "x"} = finish(task)
      assert requests() == ["/a", "/b"]
    end
  end

  # It would fill the memory with more responses that stay.
  test "no other job of the run begins before one whose response stays", c do
    serve(fn conn -> html(Plug.Conn.put_resp_header(conn, "set-cookie", @cookie), "x") end)
    older = start_job(:older, nil)
    opts = [workers: 1, retries: 0] ++ options(false, [])
    hook = arm(&publishes?/1)
    {:ok, crawl} = start_crawl(url("/a"), opts)
    worker = suspended(hook)
    take_room(older)

    # The one worker gets this one first, and gives its claim up.
    {:ok, _} = Crawler.crawl_reference(url("/b"), crawl)
    resume(worker)
    assert_receive {:grown, {:error, {:limit, _}}}
    give_room(c)
    await_idle(crawl)
    assert {:ok, %{state: :succeeded}} = Crawler.run_status(crawl)
    assert requests() == ["/a", "/b"]
    state = :sys.get_state(Store)
    run = {crawl.scope, crawl.generation}
    refute Scheduler.pinned?(state.scheduler, run)

    # Held back as long as there is one, and not for want of memory.
    pinned = %{run => MapSet.new([make_ref()])}
    update(&put_in(&1.scheduler.pinned, pinned))
    {:ok, _} = Crawler.crawl_reference(url("/c"), crawl)
    wait(fn -> assert Enum.any?(:sys.get_state(Store).scheduler_workers, &blocked?/1) end)
    assert requests() == []
    state = :sys.get_state(Store)
    [{claim, %{job: job, worker: worker}}] = Enum.filter(state.scheduler_workers, &blocked?/1)
    opts = Store.Server.Completion.claimed_options(state.scheduler, job, claim, :fetch)
    late = Crawler.Deadline.after_ms(opts.attempt_timeout - 25_000)

    begin = fn state, opts, deadline ->
      request = {:begin_execution, Map.put(opts, :execution_reserve, []), deadline}
      {:reply, reply, _} = Store.Server.Executions.handle(request, {worker, nil}, state, nil)
      reply
    end

    assert begin.(state, opts, Crawler.Deadline.after_ms(30_000)) == {:error, :credit_busy}
    assert begin.(state, opts, late) == {:error, :representation_deferred}

    # One whose request was under way has no more time after that.
    resumed = %{deadline: late, retries: 0, order: 0}
    again = Map.put(opts, :credit_resumed, resumed)
    assert begin.(state, again, late) == {:error, :credit_busy}

    # The job that comes first is to be claimed.
    place = {crawl[:queue], true}
    first = %{place => Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), make_ref())}
    state = put_in(state.scheduler.first, first)

    for opts <- [opts, again],
        do: assert(begin.(state, opts, late) == {:error, :representation_deferred})

    update(&put_in(&1.scheduler.pinned, %{}))
    await_idle(crawl)
    assert requests() == ["/c"]
  end

  defp blocked?({_claim, record}), do: is_map_key(record, :blocked)

  test "a response that set no cookie can give way, and is requested again", c do
    serve(&html(&1, "x"))
    task = interrupted_fetch(c, false, [], &publishes?/1)
    assert MapSet.size(scheduler().yielded) == 1
    evict()
    assert %Store.Page{body: "x"} = finish(task)
    assert requests() == ["/a", "/a"]
  end

  test "so can one that no other job could use", c do
    serve(&html(&1, "x"))
    task = interrupted_fetch(c, true, [], &publishes?/1)
    evict()
    assert scheduler().kept == MapSet.new()
    assert %Store.Page{body: "x"} = finish(task)
    assert requests() == ["/a", "/a"]
  end

  # The answer of an earlier attempt is not the one that is requested again.
  test "a response that set no cookie can give way after a retry", c do
    count = :counters.new(1, [])

    serve(fn conn ->
      :counters.add(count, 1, 1)

      if :counters.get(count, 1) == 1,
        do:
          conn |> Plug.Conn.put_resp_header("set-cookie", @cookie) |> Plug.Conn.send_resp(503, ""),
        else: html(conn, "x")
    end)

    task = interrupted_fetch(c, false, [retries: 1, retry_base_delay: 0], &publishes?/1)
    assert map_size(scheduler().pinned) == 0
    assert MapSet.size(scheduler().yielded) == 1
    assert %Store.Page{body: "x"} = finish(task)
  end

  test "a wait that the Store decided on while it was asked for ends with that" do
    opts = %{url: url("/a"), scope: make_ref(), html_tag: "img", attempt_timeout: 60_000}
    other = start_job(:other, nil)

    result =
      Crawler.Execution.run_job(opts, fn owned ->
        wait =
          Store.with_credit(owned, fn
            false ->
              {:error, :credit_busy}

            true ->
              [%{ref: ref}] = Map.values(:sys.get_state(Store).credit.waits)
              send(self(), {:crawler_credit, ref, :restart})
              {:error, :stale}
          end)

        {:ok, {wait, Crawler.Execution.gave_way?()} == {{:error, :representation_deferred}, true}}
      end)

    assert result == {:ok, true}
    stop(other)
  end

  test "a job does not give way once a stylesheet is registered", c do
    shadow = "<div><template shadowrootmode=open><style>.b{color:red}</style></template></div>"
    serve(&html(&1, "<style>.a{color:red}</style>" <> shadow))
    older = start_job(:older, nil)
    hook = arm(&schedules?/1)
    task = start_fetch(false, [])
    worker = suspended(hook)
    take_room(older)
    watch_waits()
    resume(worker)
    assert_receive {:waits, nil}
    give_room(c)
    Task.await(task.task, 20_000)
    refute_received {:waits, :source}
    stop(older)
  end

  # It registers nothing before it has the credit for that.
  test "a job gives way before its first stylesheet is registered, and is not limited", c do
    serve(&html(&1, "<style>.a{color:red}</style><style>.b{color:red}</style>"))
    task = interrupted_fetch(c, false, [], &commits?/1)
    assert %Store.Page{} = finish(task)
    assert requests() == ["/a"]
  end

  test "a direct fetch pays for its place with what it drops", c do
    serve(&html(&1, "x"))
    older = start_job(:older, nil)
    hook = arm(&publishes?/1)
    task = start_fetch(false, [])
    worker = suspended(hook)
    take_room(older)
    resume(worker)

    # Nothing more is free than that. It would otherwise wait with all that it holds.
    wait(fn -> assert map_size(scheduler().resumed) == 1 end)
    wait(fn -> assert fetches(task) == [] end)
    give_room(c)
    assert %Store.Page{} = finish(task)
    stop(older)
  end

  test "a direct fetch has its place however many wait", c do
    serve(&html(&1, "x"))
    older = start_job(:older, nil)
    hook = arm(&publishes?/1)
    task = start_fetch(false, max_pending: 1)
    worker = suspended(hook)

    # It waits for the same job, and is all that may wait.
    other = Task.async(fn -> Crawler.Fetcher.fetch(task.opts) end)
    wait(fn -> assert map_size(:sys.get_state(Store).direct_waiters) == 1 end)
    take_room(older)
    resume(worker)
    assert_receive {:grown, {:error, {:limit, _}}}
    give_room(c)
    assert %Store.Page{} = finish(task)
    assert {:warn, :already_completed} = Task.await(other)
  end

  describe "an attempt that gave way" do
    test "has the retries that were left" do
      c = %{limit: :sys.get_state(Store).resources.limit}
      serve(&Plug.Conn.send_resp(&1, 503, ""))
      task = interrupted_fetch(c, false, [retries: 1, retry_base_delay: 0], &attempts?(&1, 2))
      assert {:error, _} = finish(task)
      assert requests() == ["/a", "/a"]
    end

    test "tells a retrier what was left", c do
      serve(fn conn -> html(Plug.Conn.put_resp_header(conn, "set-cookie", @cookie), "x") end)
      opts = [retries: 4, retrier: Stubborn]
      task = interrupted_fetch(c, false, opts, &publishes?/1)
      assert %Store.Page{} = finish(task)
      assert_received {:perform, 4, 0}
      assert_received {:perform, 4, 0}
      refute_received {:perform, _, _}
      assert requests() == ["/a"]
    end

    for {name, point, kept?} <- [
          {"keeps its deadline", :response, true},
          {"that sent no request has a new deadline", :start, false}
        ] do
      @tag point: point, kept?: kept?
      test name, c do
        serve(&html(&1, "x"))
        gate = if c.point == :start, do: &attempts?(&1, 1), else: &publishes?/1
        older = start_job(:older, nil)
        hook = arm(gate)
        {:ok, crawl} = start_crawl(url("/a"), [workers: 1, retries: 0] ++ options(false, []))
        worker = suspended(hook)
        first = execution(crawl)
        take_room(older)
        hook = arm(&attempts?(&1, 1))
        resume(worker)
        assert_receive {:grown, {:error, {:limit, _}}}
        give_room(c)
        worker = suspended(hook)
        second = execution(crawl)
        assert second.arena != first.arena
        assert MapSet.size(scheduler().yielded) == 0
        assert second.order == first.order
        assert second.deadline == first.deadline == c.kept?
        resume(worker)
        await_idle(crawl)
        assert {:ok, %{state: :succeeded}} = Crawler.run_status(crawl)
      end
    end

    # It must not go on beside the job that runs again.
    test "has lost its authority", c do
      serve(&html(&1, "x"))
      older = start_job(:older, nil)
      hook = arm(&publishes?/1)
      task = start_fetch(false, retrier: Stubborn)
      worker = suspended(hook)
      [{lease, %{worker: ^worker}}] = fetches(task)
      assert Store.Authority.execution_current?(lease, worker)
      take_room(older)
      resume(worker)
      assert_receive {:grown, {:error, {:limit, _}}}
      refute Store.Authority.execution_current?(lease, worker)
      give_room(c)
      assert %Store.Page{} = finish(task)
    end
  end

  # What the callback did before is not known.
  test "a fetch does not give way once its callback has had another page", c do
    serve(&html(&1, "x"))
    test = self()
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    opts = Map.merge(Map.new(options(false, [])), %{url: url("/a"), scope: scope})

    task =
      Task.async(fn ->
        Crawler.Execution.run_job(opts, fn owned ->
          %Store.Page{} = Crawler.Fetcher.fetch(owned)
          send(test, {:fetched, self()})

          receive do
            :again -> Crawler.Fetcher.fetch(owned)
          end
        end)
      end)

    assert_receive {:fetched, worker}

    watch_waits()
    ledger = ResourceManager.ledger(:sys.get_state(Store))
    update(&put_in(&1.resources.limit, ledger.used + ledger.budget.global))
    send(worker, :again)
    assert {:error, {:limit, :max_retained_bytes}} = Task.await(task)
    assert_received {:waits, nil}
    refute_received {:waits, :start}
    refute_received {:waits, :response}
    give_room(c)
  end

  # ---- the harness

  # Fetches /a, and takes the room away when the worker sends what `gate` matches. The
  # next reservation then waits beside an older one, and the fetch gives way.
  defp interrupted_fetch(c, private?, opts, gate) do
    older = start_job(:older, nil)
    hook = arm(gate)
    task = start_fetch(private?, opts)
    worker = suspended(hook)
    take_room(older)
    resume(worker)

    # It has given way when the older one waits alone, and gets the limit.
    assert_receive {:grown, {:error, {:limit, _}}}
    assert map_size(scheduler().resumed) == 1
    Map.put(task, :restore, c)
  end

  defp start_fetch(private?, opts) do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    opts = private? |> options(opts) |> Map.new() |> Map.merge(%{url: url("/a"), scope: scope})
    %{scope: scope, opts: opts, task: Task.async(fn -> Crawler.Fetcher.fetch(opts) end)}
  end

  defp options(private?, opts) do
    Keyword.merge(
      [
        html_tag: "a",
        assets: ["css"],
        respect_robots: false,
        retries: 0,
        max_body: 100_000,
        req_options: [plug: &__MODULE__.respond/1] ++ if(private?, do: [private_step()], else: [])
      ],
      opts
    )
  end

  # Nothing else can use what a step of the caller may have changed.
  defp private_step, do: {:plugins, [&Req.Request.append_response_steps(&1, own: fn r -> r end)]}

  def respond(conn) do
    {test, plug} = :persistent_term.get(__MODULE__)
    send(test, {:request, conn.request_path})
    plug.(conn)
  end

  # What gave way can, once its execution has ended.
  defp evict do
    wait(fn ->
      update(&StoreInspection.evict_oldest(&1, {:none, :none}, 67_108_864))
      assert MapSet.size(scheduler().yielded) == 1
      values = Map.values(scheduler().representations)
      refute Enum.any?(values, &match?(%{source: %{receipt: _}}, &1))
    end)
  end

  defp serve(plug), do: :persistent_term.put(__MODULE__, {self(), plug})

  defp html(conn, body),
    do: conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(200, body)

  defp url(path), do: "http://effects.test" <> path

  defp requests do
    receive do
      {:request, path} -> [path | requests()]
    after
      0 -> []
    end
  end

  # Tells from which point the job of each wait could run again.
  defp watch_waits do
    test = self()

    watch = fn
      nil, {:in, {:"$gen_call", _from, {:await_credit, _, _, %{restart: point}}}}, _name ->
        send(test, {:waits, point})
        nil

      nil, _event, _name ->
        nil
    end

    :ok = :sys.install(Store, {watch, nil})
    on_exit(fn -> :sys.remove(Store, watch) end)
  end

  # Suspends the process that sends what `gate` matches, while the Store handles it.
  defp arm(gate) do
    test = self()
    hook = make_ref()

    callback = fn
      {:armed, gate}, {:in, {:"$gen_call", {worker, _}, request}}, _name ->
        case gate.(request) do
          true ->
            :erlang.suspend_process(worker)
            send(test, {:suspended, hook, worker})
            :done

          false ->
            {:armed, gate}

          next ->
            {:armed, next}
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(Store, {hook, callback, {:armed, gate}})
    on_exit(fn -> :sys.remove(Store, hook) end)
    hook
  end

  defp suspended(hook) do
    assert_receive {:suspended, ^hook, worker}
    :sys.get_state(Store)
    worker
  end

  defp resume(worker) do
    update(fn state ->
      :erlang.resume_process(worker)
      state
    end)
  end

  defp publishes?({:execution, _, request}), do: elem(request, 0) == :publish_source
  defp publishes?(_request), do: false

  defp saves_cookies?({:execution, _, request}),
    do: is_tuple(request) and elem(request, 0) == :save_cookies_with_proof

  defp saves_cookies?(_request), do: false

  defp schedules?({:execution, _, request}),
    do: is_tuple(request) and elem(request, 0) == :schedule_css

  defp schedules?(_request), do: false
  defp commits?(request), do: is_tuple(request) and elem(request, 0) == :commit_resource

  defp attempts?({:execution, _, {:note_response, _, :attempt}}, count),
    do: if(count == 1, do: true, else: &attempts?(&1, count - 1))

  defp attempts?(_request, _count), do: false
  # An older execution asks for more than there will ever be.
  defp take_room(older) do
    ledger = ResourceManager.ledger(:sys.get_state(Store))
    update(&put_in(&1.resources.limit, ledger.used + ledger.budget.global))
    send(older, {:grow, 8_000_000})
    wait(fn -> assert map_size(:sys.get_state(Store).credit.waits) == 1 end)
  end

  # The older one goes, so others can begin.
  defp give_room(%{limit: limit}) do
    update(&put_in(&1.resources.limit, limit))
    for pid <- Process.get(:older, []), do: stop(pid)
  end

  defp finish(%{task: task} = started) do
    if c = started[:restore], do: give_room(c)
    Task.await(task, 20_000)
  end

  defp start_job(name, restart) do
    test = self()

    opts = %{
      url: url("/#{name}"),
      scope: make_ref(),
      html_tag: "img",
      attempt_timeout: 120_000,
      max_analysis_bytes: 67_108_864
    }

    spawn_link(fn ->
      Crawler.Execution.run_job(opts, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :scratch, 2_000_000)
        :ok = Store.commit_resource(receipt, 2_000_000)
        send(test, {:begun, self()})
        serve_job(Map.put(owned, :credit_restart, restart), test)
      end)
    end)

    assert_receive {:begun, executor}
    Process.put(:older, [executor | Process.get(:older, [])])
    on_exit(fn -> Process.exit(executor, :kill) end)
    executor
  end

  defp serve_job(owned, test) do
    receive do
      {:grow, bytes} ->
        result = Store.reserve_resource(owned, :scratch, bytes)
        send(test, {:grown, result})

        # While it is there, nothing that gave way begins again.
        if result == {:error, :representation_deferred},
          do: result,
          else: serve_job(owned, test)

      :stop ->
        :done
    end
  end

  defp stop(pid), do: send(pid, :stop)

  defp update(callback) do
    :sys.replace_state(Store, callback)
    :ok
  end

  defp scheduler, do: :sys.get_state(Store).scheduler
  defp cookies(%{scope: scope}), do: :sys.get_state(Store).cookies[scope] || %{entries: %{}}

  defp held_sources(%{scope: scope}) do
    for {_, value} <- scheduler().representations,
        %{receipt: receipt} <- [value.source],
        value.status == :private,
        do: {scope, receipt}
  end

  defp fetches(%{scope: scope}) do
    for {lease, record} <- :sys.get_state(Store).executions, record.opts.scope == scope do
      {lease, record}
    end
  end

  defp execution(crawl) do
    state = :sys.get_state(Store)

    Enum.find_value(state.executions, fn {_, %{opts: opts, arena: arena, deadline: deadline}} ->
      if opts.scope == crawl.scope and state.resources.arenas[arena].open?,
        do: %{arena: arena, order: state.resources.arenas[arena].order, deadline: deadline}
    end)
  end
end

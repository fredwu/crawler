defmodule Crawler.Store.CreditWaitsTest do
  # Sync because the tests hold almost all of the Store-wide retained budget.
  use Crawler.TestCase, async: false

  alias Crawler.Store
  alias Crawler.Store.CreditWaits
  alias Crawler.Store.ResourceManager

  @long 120_000

  # The waits of these tests never ask on their own, so each step is the Store's.
  setup do
    empty_store()
    :ok
  end

  test "a wait is not ended while one execution works, and asked again when all wait" do
    {first, second} = start_pair()

    assert wait_for(first, 20_000_000) == :credit_busy
    refute_credit([first, second])

    assert wait_for(second, 20_000_000) == :credit_busy
    assert_receive {:credit, ^first, :retry}
    assert_receive {:credit, ^second, :retry}

    # Both have to be refused before one of them gives way.
    assert wait_for(first, 20_000_000) == :credit_busy
    refute_credit([first, second])
    assert wait_for(second, 20_000_000) == :credit_busy
    assert_receive {:credit, ^second, :limit}
    refute_credit([first, second])

    stop(second)
    assert_receive {:credit, ^first, :retry}
    assert wait_for(first, 20_000_000) == :ok
  end

  test "a refusal does not count when another execution held credit meanwhile" do
    {first, second} = start_pair()
    for pid <- [first, second], do: wait_for(pid, 20_000_000)
    assert_receive {:credit, ^first, :retry}
    assert_receive {:credit, ^second, :retry}

    # The second changes the ledger while the first asks.
    run(second, fn owned ->
      {:ok, receipt} = Store.reserve_resource(owned, :scratch, 10_000)
      :ok = Store.release_resource(receipt)
    end)

    for pid <- [first, second], do: assert(wait_for(pid, 20_000_000) == :credit_busy)

    # Only the first has to ask again, and nobody else does so meanwhile.
    assert_receive {:credit, ^first, :retry}
    refute_credit([first, second])
    assert wait_for(first, 20_000_000) == :credit_busy
    assert_receive {:credit, ^second, :limit}
    refute_credit([first, second])
  end

  test "a wait that asks on its own starts the decision again" do
    {first, second} = start_pair()
    for pid <- [first, second], do: wait_for(pid, 20_000_000)
    assert_receive {:credit, ^first, :retry}
    assert_receive {:credit, ^second, :retry}
    assert wait_for(first, 20_000_000) == :credit_busy
    assert wait_for(first, 19_000_000) == :credit_busy
    assert wait_for(second, 20_000_000) == :credit_busy
    assert_receive {:credit, ^first, :retry}
    refute_credit([first, second])
  end

  test "a waiting execution that is killed is waited for, and its release helps" do
    {first, second} = start_pair()
    assert wait_for(first, 20_000_000) == :credit_busy
    Process.exit(executor(second), :kill)
    assert_receive {:credit, ^first, :retry}
    assert wait_for(first, 20_000_000) == :ok
  end

  test "a waiting execution that lost its authority is waited for" do
    {first, second} = start_pair()
    assert wait_for(second, 20_000_000) == :credit_busy
    Store.expire_execution(executor(second))
    assert wait_for(first, 20_000_000) == :credit_busy
    refute_credit([first])

    stop(second)
    assert_receive {:credit, ^first, :retry}
    assert wait_for(first, 20_000_000) == :ok
  end

  test "a wait that the deadline ends leaves nothing behind" do
    {first, second} = start_pair()
    assert wait_for(first, 20_000_000) == :credit_busy
    run(first, fn owned -> GenServer.call(Store, {:end_credit_wait, owned.execution_lease}) end)

    state = :sys.get_state(Store)
    assert state.resources.tally.waiting == 0
    assert state.credit.waits == %{}

    # It is at work now, so the other one waits for it.
    assert wait_for(second, 20_000_000) == :credit_busy
    refute_credit([first, second])
  end

  test "two waits that their own run limits are decided beside another run's work" do
    scope = unique_scope("capped")
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    limits = %{scope: scope, generation: generation, max_retained_bytes: 20_000_000}
    worker = start(1_000_000)
    [first, second] = for _ <- 1..2, do: start(8_000_000, limits)

    for pid <- [first, second], do: assert(wait_for(pid, 6_000_000) == :credit_busy)
    for pid <- [first, second], do: assert_receive({:credit, ^pid, :retry})
    assert wait_for(first, 6_000_000) == :credit_busy

    # Another run's work does not disturb what the run's cap decides.
    run(worker, fn owned -> {:ok, _} = Store.reserve_resource(owned, :scratch, 10_000) end)
    assert wait_for(second, 6_000_000) == :credit_busy
    assert_receive {:credit, ^second, :limit}
    refute_credit([first, second])
    assert :sys.get_state(Store).credit.capped == %{{scope, generation} => 1}
  end

  test "an execution whose callback runs another one counts as waiting for it" do
    scope = unique_scope("inner")
    inner = Map.merge(opts(), %{scope: scope, generation: Store.generation(scope)})
    on_exit(fn -> Store.dispose_scope(scope) end)
    share = div(free_credit(), 2) - 4_000_000
    outer = start(share)

    result =
      start_run(outer, fn _owned ->
        Crawler.Execution.run(inner, fn owned ->
          hold(owned, share)
          Store.reserve_resource(owned, :scratch, 12_000_000)
        end)
      end)

    assert_receive {^result, {:error, {:limit, :max_retained_bytes}}}
    assert :sys.get_state(Store).resources.tally.waiting == 0
  end

  test "an execution that only its own callback's execution could help to begin is refused" do
    scope = unique_scope("inner")
    inner = Map.merge(opts(), %{scope: scope, generation: Store.generation(scope)})
    on_exit(fn -> Store.dispose_scope(scope) end)
    outer = start(free_credit() - 600_000)
    fill(outer)
    result = start_run(outer, fn _owned -> Crawler.Execution.run(inner, fn _ -> :began end) end)
    assert_receive {^result, {:error, {:limit, :production_headroom}}}
  end

  test "an execution that its run's cap keeps from beginning does not wait for another run" do
    scope = unique_scope("capped")
    on_exit(fn -> Store.dispose_scope(scope) end)
    authority = %{scope: scope, generation: Store.generation(scope)}
    limits = Map.put(authority, :max_retained_bytes, 20_000_000)
    _other = start(1_000_000)
    outer = start(19_000_000, limits)
    fill(outer)
    inner = Map.merge(opts(), limits)
    result = start_run(outer, fn _owned -> Crawler.Execution.run(inner, fn _ -> :began end) end)
    assert_receive {^result, {:error, {:limit, :production_headroom}}}
  end

  test "an execution that waits for a process without one is not taken for stuck" do
    scope = unique_scope("robots")
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    origin = "https://owner.test"
    :owner = Store.claim_robots(scope, origin, generation, nil, "Crawler", %{})
    {first, second} = start_pair(%{scope: scope, generation: generation})

    answer =
      start_run(first, fn owned ->
        Store.claim_robots(scope, origin, generation, nil, "Crawler", owned)
      end)

    wait(fn -> assert length(robots_waiters(scope, origin)) == 1 end)
    assert wait_for(second, 20_000_000) == :credit_busy
    refute_credit([second])
    :ok = Store.forget_robots(scope, origin, Crawler.Robots.Rules.disallow_all(), generation)
    assert_receive {^answer, {:ready, _rules}}
  end

  test "the caches that no execution uses are given up before a wait is" do
    crawl = crawl_body(8_000_000)
    assert map_size(:sys.get_state(Store).source_caches) == 1

    worker = start(free_credit() - 6_000_000)
    assert {:ok, _receipt} = run(worker, &Store.reserve_resource(&1, :scratch, 8_000_000))
    assert :sys.get_state(Store).source_caches == %{}
    assert Crawler.run_status(crawl) |> elem(1) |> Map.fetch!(:state) == :succeeded
  end

  for end? <- [false, true] do
    @tag end?: end?
    test "what a #{if end?, do: "cancelled", else: "paused"} crawl holds", %{end?: end?} do
      crawl = crawl_body(8_000_000)
      Crawler.pause(crawl)
      held = run_bytes(crawl)
      assert held > 8_000_000
      other = start(1_000_000)
      worker = start(free_credit() - 4_000_000)
      CreditWaits.quiet?(:sys.get_state(Store), :store) |> assert()

      # Its caches go first; what it stored is only released when it is cancelled.
      assert wait_for(worker, 20_000_000) == :credit_busy
      refute_received {:credit, ^worker, :limit}

      if end? do
        Crawler.stop(crawl)
        assert_receive {:credit, ^worker, :retry}
        refute_received {:credit, ^worker, :limit}
      else
        assert wait_for(other, 20_000_000) == :credit_busy
        refuse_until_limit([worker, other], 20_000_000)
        assert run_bytes(crawl) >= 8_000_000
      end
    end
  end

  test "a worker that waits to begin holds nothing up", context do
    ReqTestSite.stub(context.site, "GET", "/begin", &Plug.Conn.resp(&1, 200, "<p>"))
    other = start(1_000_000)
    worker = start(free_credit() - 600_000)
    fill(worker)
    req = [respect_robots: false, req_options: context.req_options]
    {:ok, crawl} = start_crawl(context.url <> "/begin", req)

    wait(fn ->
      assert [%{blocked?: true}] = Map.values(:sys.get_state(Store).scheduler_workers)
    end)

    assert CreditWaits.quiet?(:sys.get_state(Store), :store)
    for pid <- [worker, other], do: assert(wait_for(pid, 8_000_000) == :credit_busy)
    refuse_until_limit([worker, other], 8_000_000)
    stop(worker)
    await_idle(crawl)
    assert {:ok, %{state: :succeeded}} = Crawler.run_status(crawl)
  end

  test "credit that something can still release is not given up on" do
    state = :sys.get_state(Store)
    assert CreditWaits.quiet?(state, :store)
    run = {:scope, :generation}
    ring = Crawler.Frontier.Ring.put(Crawler.Frontier.Ring.new(), run)
    job = %{authority: {:scope, :generation, nil}}
    claim = make_ref()

    for changes <- [
          %{source_cache_scheduled?: true},
          %{source_cache_refund_scheduled?: true},
          %{scheduler_scheduled?: true},
          %{export_scheduled?: true},
          %{retiring_scheduled?: true},
          %{disposal_scheduled?: true},
          %{draining_holders: MapSet.new([self()])},
          %{retiring_runs: ring},
          %{retiring_queues: ring},
          %{resources: %{state.resources | tally: %{state.resources.tally | pending: 1}}},
          %{exports: %{run => %{custody: %{operation: %{}}}}},
          # A worker before or after the execution of its claim.
          %{scheduler_workers: %{claim => %{worker: self(), job: job}}}
        ] do
      refute CreditWaits.quiet?(Map.merge(state, changes), :store), inspect(changes)
    end

    blocked = %{claim => %{worker: self(), job: job, blocked?: true}}
    assert CreditWaits.quiet?(%{state | scheduler_workers: blocked}, :store)

    # Another run's work does not release what this run's cap limits.
    working = %{claim => %{worker: self(), job: job}}
    assert CreditWaits.quiet?(%{state | scheduler_workers: working}, {:other, :generation})
    refute CreditWaits.quiet?(%{state | scheduler_workers: working}, run)
  end

  # Five bodies and what their analysis works in exceed the budget at once, but not
  # in turn.
  test "a crawl that fits the budget in turn is never limited" do
    crawl = crawl_images(5, 8_000_000)
    assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)
  end

  test "a crawl that exceeds the budget stores what fits and gives the rest up" do
    crawl = crawl_images(20, 8_000_000)

    assert {:ok, %{state: :limited, reason: {:limit, :max_retained_bytes}}} =
             Crawler.run_status(crawl)

    stored =
      Enum.count(1..20, &Store.find_processed({"http://localhost/#{&1}.png", crawl.scope}))

    assert stored >= 3
    credit = :sys.get_state(Store).credit
    assert {credit.waits, credit.asked, credit.tried} == {%{}, %{}, %{}}
  end

  # Two executions that hold almost everything and leave 20 MB to neither.
  defp start_pair(limits \\ %{}) do
    share = div(free_credit(), 2) - 4_000_000
    {start(share, limits), start(share, limits)}
  end

  defp start(bytes, limits \\ %{}) do
    test = self()

    pid =
      spawn_link(fn ->
        Process.flag(:trap_exit, true)

        try do
          Crawler.Execution.run(Map.merge(opts(), limits), fn owned ->
            hold(owned, bytes)
            send(test, {:started, self()})
            serve(owned, test)
          end)
        catch
          :exit, _ -> :ok
        end
      end)

    assert_receive {:started, executor}
    Process.put({:executor, pid}, executor)
    on_exit(fn -> Process.exit(executor, :kill) end)
    pid
  end

  defp opts,
    do: %{scope: make_ref(), max_analysis_bytes: 67_108_864, attempt_timeout: @long}

  defp executor(pid), do: Process.get({:executor, pid})

  defp hold(owned, bytes) do
    for _ <- 1..16 do
      {:ok, receipt} = Store.reserve_resource(owned, :scratch, div(bytes, 16))
      :ok = Store.commit_resource(receipt, div(bytes, 16))
    end
  end

  # Leaves less than an execution needs to begin.
  defp fill(pid) do
    run(pid, fn %{execution_lease: lease} = owned ->
      {:ok, receipt} = Store.reserve_resource(owned, :scratch, 0)

      extend = &GenServer.call(Store, {:extend_resource, lease, receipt, &1})
      replies = 1_024 |> Stream.iterate(&(&1 + 1_024)) |> Stream.map(extend)
      refused = Enum.find(replies, &(&1 != :ok))
      assert refused == {:error, :credit_busy}
    end)
  end

  # Only the wait that holds `ref` gets its messages; the test sees them all.
  defp serve(owned, test) do
    pid = hd(Process.get(:"$callers"))

    receive do
      {:run, ref, callback} ->
        send(test, {ref, callback.(owned)})
        serve(owned, test)

      {:crawler_credit, _ref, reply} ->
        send(test, {:credit, pid, reply})
        serve(owned, test)

      :stop ->
        :ok
    end
  end

  defp start_run(pid, callback) do
    ref = make_ref()
    send(executor(pid), {:run, ref, callback})
    ref
  end

  defp run(pid, callback) do
    ref = start_run(pid, callback)
    assert_receive {^ref, result}
    result
  end

  # Asks once, as `Store.with_credit/2` does, and registers the wait.
  defp wait_for(pid, bytes) do
    run(pid, fn %{execution_lease: lease} ->
      case GenServer.call(Store, {:reserve_resource, lease, :scratch, bytes, self()}) do
        {:ok, _receipt} ->
          :ok

        {:error, :credit_busy} ->
          :ok = GenServer.call(Store, {:await_credit, lease, make_ref(), false})
          :credit_busy
      end
    end)
  end

  defp refuse_until_limit(pids, bytes) do
    receive do
      {:credit, pid, :retry} ->
        assert pid in pids
        assert wait_for(pid, bytes) == :credit_busy
        refuse_until_limit(pids, bytes)

      {:credit, pid, :limit} ->
        assert pid in pids
        pid
    after
      5_000 -> flunk("no wait was ended")
    end
  end

  # What the Store sent before this call has reached the test after it.
  defp refute_credit(pids) do
    for _ <- 1..4, do: :sys.get_state(Store)
    for pid <- pids, do: run(pid, fn _owned -> :ok end)
    refute_received {:credit, _pid, _reply}
  end

  defp stop(pid) do
    monitor = Process.monitor(pid)
    send(executor(pid), :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
  end

  defp robots_waiters(scope, origin) do
    {:loading, _ref, _pid, _queue, waiters} = :sys.get_state(Store).robots[scope][origin]
    waiters
  end

  defp run_bytes(crawl) do
    :sys.get_state(Store).resources.runs[{crawl.scope, crawl.generation}].used
  end

  defp free_credit do
    ledger = ResourceManager.ledger(:sys.get_state(Store))
    ledger.limit - ledger.used - ledger.budget.global
  end

  defp crawl_body(bytes) do
    body = :binary.copy("x", bytes)
    crawl("http://localhost/1.png", &image(&1, body))
  end

  defp crawl_images(count, bytes) do
    body = :binary.copy("x", bytes)
    html = Enum.map_join(1..count, &"<img src=\"/#{&1}.png\">")

    crawl("http://localhost/", fn
      %{request_path: "/"} = conn ->
        conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(200, html)

      conn ->
        image(conn, body)
    end)
  end

  defp image(conn, body),
    do: conn |> Plug.Conn.put_resp_content_type("image/png") |> Plug.Conn.send_resp(200, body)

  # The adapter's closure is in the options that every job keeps, so it must not
  # hold the bodies.
  defp crawl(url, plug) do
    :persistent_term.put(__MODULE__, plug)
    on_exit(fn -> :persistent_term.erase(__MODULE__) end)

    {:ok, crawl} =
      start_crawl(url,
        assets: ["images"],
        max_depths: 2,
        workers: 10,
        respect_robots: false,
        req_options: [plug: &__MODULE__.respond/1]
      )

    await_idle(crawl)
    wait(fn -> assert CreditWaits.quiet?(:sys.get_state(Store), :store) end)
    crawl
  end

  def respond(conn), do: :persistent_term.get(__MODULE__).(conn)
end

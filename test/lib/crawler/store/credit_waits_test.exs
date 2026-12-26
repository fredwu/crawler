defmodule Crawler.Store.CreditWaitsTest do
  # Sync because the tests hold almost all of the Store-wide retained budget.
  use Crawler.TestCase, async: false

  alias Crawler.Store
  alias Crawler.Store.CreditWaits
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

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
    assert give_last(first, 20_000_000) == :credit_busy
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
    assert give_last(first, 20_000_000) == :credit_busy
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
    assert give_last(first, 6_000_000) == :credit_busy
    assert_receive {:credit, ^second, :limit}
    refute_credit([first, second])
    assert :sys.get_state(Store).credit.capped == %{{scope, generation} => 1}
  end

  # The parent holds credit of the capped run until its child ends, and the child can
  # still get what another run holds.
  test "a run's own cap decides nothing while one of its executions waits for another run" do
    [capped, inner] = for name <- ["capped", "inner"], do: authority(name)
    limits = Map.put(capped, :max_retained_bytes, 20_000_000)
    [parent, second] = for _ <- 1..2, do: start(8_000_000, limits)
    active = start(free_credit() - 10_000_000)
    test = self()

    start_run(parent, fn _owned ->
      Crawler.Execution.run(Map.merge(opts(), inner), fn owned ->
        send(test, {:child, self()})
        serve(owned, test)
      end)
    end)

    assert_receive {:child, executor}
    Process.put({:executor, :child}, executor)
    parent_executor = executor(parent)
    assert wait_for(:child, 20_000_000) == :credit_busy
    assert wait_for(second, 6_000_000) == :credit_busy
    refute_credit([:child, second])

    # The other run's release lets the child go on, and then the parent.
    stop(active)
    assert_receive {:credit, ^parent_executor, :retry}
    assert wait_for(:child, 20_000_000) == :ok
    send(executor, :stop)
    stop(parent)
    assert ask_until_granted(second, 6_000_000) == :ok
  end

  # Every arena waits, and only the Store's limit keeps the child from going on.
  test "a run that waits for another run does not keep the Store from deciding" do
    [capped, inner] = for name <- ["capped", "inner"], do: authority(name)
    limits = Map.put(capped, :max_retained_bytes, 20_000_000)
    [parent, second] = for _ <- 1..2, do: start(8_000_000, limits)
    other = start(free_credit() - 10_000_000)
    test = self()

    start_run(parent, fn _owned ->
      Crawler.Execution.run(Map.merge(opts(), inner), fn owned ->
        send(test, {:child, self()})
        serve(owned, test)
      end)
    end)

    assert_receive {:child, child}
    Process.put({:executor, :child}, child)
    assert wait_for(:child, 20_000_000) == :credit_busy
    assert wait_for(second, 6_000_000) == :credit_busy
    assert wait_for(other, 20_000_000) == :credit_busy
    wants = %{executor(parent) => {:child, 20_000_000}, second => {second, 6_000_000}}
    assert drive(Map.put(wants, other, {other, 20_000_000})) == other
  end

  # Asks for what each wait wants until one of them gets the limit.
  defp drive(wants) do
    assert_receive {:credit, from, reply}
    {pid, bytes} = Map.fetch!(wants, from)

    if reply == :limit do
      pid
    else
      assert wait_for(pid, bytes) == :credit_busy
      drive(wants)
    end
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
    :ok = Store.forget_robots(scope, origin, Crawler.Robots.Rules.disallow_all(), generation, nil)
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
      crawl = crawl_body(8_000_000, store: Store)
      Crawler.pause(crawl)
      held = run_bytes(crawl)
      assert held > 8_000_000
      other = start(1_000_000)
      worker = start(free_credit() - 8_000_000)
      CreditWaits.quiet?(:sys.get_state(Store), :store) |> assert()

      # Its caches go first; a page that it stored is only released when it is cancelled.
      wanted = if end?, do: 14_000_000, else: 20_000_000
      assert wait_for(worker, wanted) == :credit_busy
      refute_credit([worker])

      if end? do
        Crawler.stop(crawl)
        assert ask_until_granted(worker, wanted) == :ok
        refute_credit([worker])
      else
        assert wait_for(other, wanted) == :credit_busy
        refuse_until_limit([worker, other], wanted)
        assert run_bytes(crawl) >= 8_000_000
      end
    end
  end

  # The first waits for an export source, and is asked about by its state alone.
  test "an execution that an export source has no room for waits for the source's owner" do
    {first, second} = start_pair()
    [run, representation, owner] = for _ <- 1..3, do: make_ref()
    reason = {:source, run, representation, owner}

    %{execution_workers: workers, executions: executions} = :sys.get_state(Store)
    arena = executions[workers[executor(first)]].arena
    :sys.replace_state(Store, &CreditWaits.block(&1, arena, reason))

    # The owner has gone, so the first can ask for the source again.
    assert wait_for(second, 20_000_000) == :credit_busy
    refute_credit([second])

    waiters = Enum.reduce(1..16, Crawler.Frontier.Ring.new(), &Crawler.Frontier.Ring.put(&2, &1))
    owners = %{representation => %{lease: owner, waiters: waiters}}
    export = %{custody: %{}, source_owners: owners}
    :sys.replace_state(Store, &%{&1 | exports: Map.put(&1.exports, run, export)})
    on_exit(fn -> :sys.replace_state(Store, &%{&1 | exports: Map.delete(&1.exports, run)}) end)
    assert wait_for(second, 20_000_000) == :credit_busy
    assert refuse_until_limit([second], 20_000_000) == second
  end

  # The target's execution waits for credit that only the caller of the direct fetch
  # could release.
  test "an execution whose callback fetches another one's target waits for it", context do
    ReqTestSite.stub(context.site, "GET", "/target", &Plug.Conn.resp(&1, 200, "x"))
    test = self()
    scope = unique_scope("target")
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)
    share = div(free_credit(), 2) - 4_000_000

    fetch =
      Map.merge(opts(), %{
        scope: scope,
        generation: generation,
        url: context.url <> "/target",
        html_tag: "img",
        respect_robots: false,
        req_options: context.req_options
      })

    owner =
      spawn_link(fn ->
        Crawler.Execution.run_job(fetch, fn owned ->
          hold(owned, share)
          send(test, {:owns, self()})

          receive do
            :grow -> send(test, {:grown, Store.reserve_resource(owned, :scratch, 20_000_000)})
          end
        end)
      end)

    assert_receive {:owns, executor}
    outer = start(share)
    result = start_run(outer, fn _owned -> Crawler.Fetcher.fetch(fetch) end)
    wait(fn -> assert map_size(:sys.get_state(Store).direct_waiters) == 1 end)
    state = :sys.get_state(Store)
    assert [{:target, _id}] = Map.values(state.credit.blocked)
    assert state.resources.tally.waiting == 1

    # The turn that ends the wait ends the mark.
    [reference] = Map.keys(state.direct_waiters)
    ended = Crawler.Store.Server.Jobs.abandon_direct(state, reference)
    assert {ended.credit.blocked, ended.resources.tally.waiting} == {%{}, 0}

    send(executor, :grow)
    assert_receive {:grown, {:error, {:limit, :max_retained_bytes}}}
    assert_receive {^result, _outcome}
    state = :sys.get_state(Store)
    assert state.credit.blocked == %{}
    assert state.resources.tally.waiting == 0
    monitor = Process.monitor(owner)
    assert_receive {:DOWN, ^monitor, :process, ^owner, _}
  end

  test "a wait for a job ends with what the job waits for" do
    queue = self()
    own = %{queue_owner: self(), workers: 1}
    claim = make_ref()
    run = {:scope, :generation}

    job = fn id, status, opts ->
      authority = {:scope, :generation, queue}
      %{job: %{id: id, authority: authority, opts: opts}, status: status, outcome: nil}
    end

    jobs = %{
      running: job.(:running, {:running, claim}, own),
      unclaimed: job.(:unclaimed, {:running, make_ref()}, own),
      joined: job.(:joined, {:waiting, {:representation, :pending}}, own),
      ready: job.(:ready, {:waiting, {:representation, :ready}}, own),
      parked: job.(:parked, {:waiting, :cookie_proof}, own),
      queued: job.(:queued, :pending, own),
      startable: job.(:startable, :pending, %{own | workers: 2}),
      shared: job.(:shared, :pending, %{own | queue_owner: nil}),
      ended: %{job.(:ended, :settled, own) | outcome: Crawler.Job.Outcome.new(:succeeded)}
    }

    state = :sys.get_state(Store)
    frontier = %{state.scheduler.frontier | jobs: jobs}

    representations = %{
      pending: %{status: :pending, owner: :running},
      ready: %{status: :ready, owner: :running}
    }

    scheduler = %{state.scheduler | frontier: frontier, representations: representations}
    workers = %{claim => %{worker: self(), job: jobs.running.job}}
    state = %{state | scheduler: scheduler, scheduler_workers: workers}

    for domain <- [:store, run] do
      stuck = for {id, _} <- jobs, CreditWaits.stuck?(state, domain, {:target, id}), do: id
      assert Enum.sort(stuck) == [:joined, :queued, :running]
      refute CreditWaits.stuck?(state, domain, {:target, :unknown})
    end

    # A worker that was refused to begin goes on when it could begin now.
    authority = %{scope: :scope, generation: :generation}
    free = ResourceManager.free(state, authority)

    for {refused, stuck} <- [{free, [:joined, :queued, :running]}, {free - 1, []}] do
      record = Map.put(workers[claim], :blocked, {authority, refused})
      state = %{state | scheduler_workers: %{claim => record}}
      ids = for {id, _} <- jobs, CreditWaits.stuck?(state, :store, {:target, id}), do: id
      assert Enum.sort(ids) == stuck
    end

    # Another run goes on whatever this run waits for.
    for reason <- [{:target, :running}, {:child, run}] do
      assert CreditWaits.stuck?(state, run, reason)
      assert CreditWaits.stuck?(state, :store, reason)
      refute CreditWaits.stuck?(state, {:other, :generation}, reason)
    end
  end

  test "a wait for an execution to begin ends when it could, or no longer asks" do
    state = :sys.get_state(Store)
    run = %{scope: :scope, generation: :generation, max_retained_bytes: 67_108_864}
    free = ResourceManager.free(state, run)
    deadline = Crawler.Deadline.after_ms(@long)
    stuck? = &CreditWaits.stuck?(state, :store, {:begin, &1, &2, run, &3})

    assert stuck?.(self(), deadline, free)
    begin = {:begin, self(), deadline, run, free}
    assert CreditWaits.stuck?(state, {:scope, :generation}, begin)
    refute CreditWaits.stuck?(state, {:other, :generation}, begin)
    refute stuck?.(self(), deadline, free - 1)
    refute stuck?.(self(), Crawler.Deadline.after_ms(0), free)
    {pid, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    refute stuck?.(pid, deadline, free)
  end

  # Both callers of the inner executions hold what those and each other need.
  test "executions whose callbacks' executions cannot begin do not hold up a stall" do
    scope = unique_scope("inner")
    inner = Map.merge(opts(), %{scope: scope, generation: Store.generation(scope)})
    on_exit(fn -> Store.dispose_scope(scope) end)
    waiting = start(8_000_000)
    outer = start(free_credit() - 600_000)
    fill(outer)
    result = start_run(outer, fn _owned -> Crawler.Execution.run(inner, fn _ -> :began end) end)
    wait(fn -> assert map_size(:sys.get_state(Store).credit.blocked) == 1 end)

    assert wait_for(waiting, 20_000_000) == :credit_busy
    assert refuse_until_limit([waiting], 20_000_000) == waiting
    stop(waiting)
    assert_receive {^result, :began}
    assert :sys.get_state(Store).credit.blocked == %{}
  end

  test "a worker that waits to begin holds nothing up", context do
    test = self()

    # Its claim is of a worker that works once it has begun.
    ReqTestSite.stub(context.site, "GET", "/begin", fn conn ->
      send(test, {:begun, Map.values(:sys.get_state(Store).scheduler_workers)})
      Plug.Conn.resp(conn, 200, "<p>")
    end)

    other = start(1_000_000)
    worker = start(free_credit() - 600_000)
    fill(worker)
    req = [respect_robots: false, req_options: context.req_options]
    {:ok, crawl} = start_crawl(context.url <> "/begin", req)

    wait(fn ->
      assert [%{blocked: _refused}] = Map.values(:sys.get_state(Store).scheduler_workers)
    end)

    assert CreditWaits.quiet?(:sys.get_state(Store), :store)
    for pid <- [worker, other], do: assert(wait_for(pid, 8_000_000) == :credit_busy)
    refuse_until_limit([worker, other], 8_000_000)
    stop(worker)
    assert_receive {:begun, [claimed]}
    refute is_map_key(claimed, :blocked)
    await_idle(crawl)
    assert {:ok, %{state: :succeeded}} = Crawler.run_status(crawl)
  end

  # What the maker would send next, such as a stylesheet group's facts to their cache.
  test "a grant that only a waiting execution can deliver holds no decision up" do
    holder = spawn_link(fn -> Process.sleep(:infinity) end)
    {first, second} = start_pair()
    receipt = give(first, holder)
    for pid <- [first, second], do: assert(wait_for(pid, 20_000_000) == :credit_busy)
    assert refuse_until_limit([first, second], 20_000_000) == second
    assert %{holders: %{^holder => %{status: :pending}}} = held(receipt)
  end

  test "a grant that its holder has been sent is waited for" do
    {first, second} = start_pair()

    holder =
      spawn_link(fn ->
        receive do
          :settle -> Process.sleep(:infinity)
        end
      end)

    receipt = give(first, holder)
    send(holder, :payload)
    for pid <- [first, second], do: assert(wait_for(pid, 20_000_000) == :credit_busy)
    refute_credit([first, second])

    # It has nothing left to do with it once it has taken the message.
    send(Process.whereis(Store), {:crawler_resource_settled, receipt, holder, :released})
    assert refuse_until_limit([first, second], 20_000_000) == second
  end

  test "a grant of an execution that works, or that gave its own hold up, is waited for" do
    holder =
      spawn_link(fn ->
        receive do
          _delivery -> Process.sleep(:infinity)
        end
      end)

    {first, second} = start_pair()
    receipt = give(first, holder)

    # The Store took the message to its holder, which has not answered for it.
    run(first, fn _owned -> {:ok, _ref} = Store.deliver_resource(receipt, holder, :payload) end)
    wait(fn -> assert {:message_queue_len, 0} = Process.info(holder, :message_queue_len) end)
    for pid <- [first, second], do: assert(wait_for(pid, 20_000_000) == :credit_busy)
    refute_credit([first, second])
    send(Process.whereis(Store), {:crawler_resource_settled, receipt, holder, :retained})

    given = give(first, holder)
    run(first, fn _owned -> :ok = Store.release_resource(given) end)
    for pid <- [first, second], do: assert(wait_for(pid, 20_000_000) == :credit_busy)
    refute_credit([first, second])

    send(Process.whereis(Store), {:crawler_resource_settled, given, holder, :released})
    assert refuse_until_limit([first, second], 20_000_000) == second
  end

  test "a grant whose holder waits for an answer is waited for" do
    {:ok, server} = Agent.start_link(fn -> :ok end)
    :ok = :sys.suspend(server)

    holder =
      spawn_link(fn ->
        receive do
          :payload -> Agent.get(server, & &1, :infinity)
        end

        Process.sleep(:infinity)
      end)

    {first, second} = start_pair()
    give(first, holder)
    send(holder, :payload)

    wait(fn ->
      assert {:current_function, {:gen, _, _}} = Process.info(holder, :current_function)
    end)

    for pid <- [first, second], do: assert(wait_for(pid, 20_000_000) == :credit_busy)
    refute_credit([first, second])
    :ok = :sys.resume(server)
  end

  defp give(pid, holder) do
    run(pid, fn owned ->
      {:ok, receipt} = Store.reserve_resource(owned, :scratch, 10_000, holder)
      receipt
    end)
  end

  defp held(receipt),
    do: Crawler.Store.Resources.receipt(:sys.get_state(Store).resources, receipt)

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

    blocked = %{claim => %{worker: self(), job: job, blocked: {%{}, 0}}}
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

  test "a crawl whose files exceed the budget together goes on without the first ones" do
    crawl = crawl_images(20, 8_000_000)
    assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)
  end

  # What a store keeps for the user does not give way.
  test "a crawl that exceeds the budget stores what fits and gives the rest up" do
    crawl = crawl_images(20, 8_000_000, store: Store)

    assert {:ok, %{state: :limited, reason: {:limit, :max_retained_bytes}}} =
             Crawler.run_status(crawl)

    stored =
      Enum.count(1..20, &Store.find_processed({"http://localhost/#{&1}.png", crawl.scope}))

    assert stored >= 3
    %{credit: credit, holds: holds} = :sys.get_state(Store)

    # Those of the images that were not stored are gone.
    sources = Enum.count(holds.receipts, fn {_receipt, held} -> is_map_key(held, :source) end)
    assert sources in [stored, stored + 1]
    assert {credit.waits, credit.asked, credit.tried} == {%{}, %{}, %{}}
  end

  test "a pre-lease caller wakes promptly when credit is released" do
    holder = start(2_000_000)

    receipt =
      run(holder, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :scratch, 16_384)
        receipt
      end)

    test = self()

    request = fn retry? ->
      send(test, {:attempt, retry?})
      if retry?, do: :granted, else: {:error, :credit_busy}
    end

    task = Task.async(fn -> Store.with_credit(%{}, request) end)

    assert_receive {:attempt, false}
    wait(fn -> assert map_size(:sys.get_state(Store).credit.pre_waiters) == 1 end)

    run(holder, fn _owned -> :ok = Store.release_resource(receipt) end)

    assert_receive {:attempt, true}, 1_000
    assert Task.await(task, 1_000) == :granted
    assert :sys.get_state(Store).credit.pre_waiters == %{}
  end

  test "a pending retry for one caller does not wake an unrelated pre-lease caller" do
    other = spawn_link(fn -> Process.sleep(:infinity) end)

    state =
      :sys.get_state(Store)
      |> CreditWaits.note_retry(other)
      |> CreditWaits.note_reply(other, {:error, :credit_busy})

    # An unrelated caller still registers as a pre-lease waiter.
    ref = make_ref()
    assert {{:ok, :infinity}, state} = CreditWaits.register(state, nil, self(), ref, %{})
    assert map_size(state.credit.pre_waiters) == 1
    state = CreditWaits.finish_pre_waiter(state, ref)

    # The caller that earned the retry gets `:retry` once, and its entry is cleared.
    assert {:retry, state} = CreditWaits.register(state, nil, other, make_ref(), %{})
    refute Map.has_key?(state.credit.refusals, other)

    # A subsequent non-retry `:credit_busy` refusal replaces an unconsumed `:retry`.
    state =
      state
      |> CreditWaits.note_retry(other)
      |> CreditWaits.note_reply(other, {:error, :credit_busy})
      |> CreditWaits.note_reply(other, {:error, :credit_busy})

    last_ref = make_ref()
    assert {{:ok, :infinity}, state} = CreditWaits.register(state, nil, other, last_ref, %{})
    assert map_size(state.credit.pre_waiters) == 1
    _state = CreditWaits.finish_pre_waiter(state, last_ref)
  end

  test "an ended turn is dropped when registering a pre-lease waiter" do
    ended_turn = %{
      arena: make_ref(),
      window: 1,
      full: 4,
      moved: System.monotonic_time(:millisecond) - 5_000
    }

    state = put_in(:sys.get_state(Store).credit.turns, %{store: ended_turn})
    ref = make_ref()

    assert {{:ok, :infinity}, state} = CreditWaits.register(state, nil, self(), ref, %{})
    assert state.credit.turns == %{}
    assert map_size(state.credit.pre_waiters) == 1
    _state = CreditWaits.finish_pre_waiter(state, ref)
  end

  test "a release between credit_busy refusal and await_credit registration returns retry" do
    {first, second} = start_pair()

    receipt =
      run(second, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :scratch, 16_384)
        receipt
      end)

    assert run(first, fn %{execution_lease: lease} ->
             GenServer.call(Store, {:reserve_resource, lease, :scratch, 20_000_000, self()})
           end) == {:error, :credit_busy}

    assert Map.has_key?(:sys.get_state(Store).credit.refusals, executor(first))

    run(second, fn _owned -> :ok = Store.release_resource(receipt) end)

    assert run(first, fn %{execution_lease: lease} ->
             GenServer.call(
               Store,
               {:await_credit, lease, make_ref(), %{press?: false, restart: nil}}
             )
           end) == :retry

    state = :sys.get_state(Store)
    assert state.credit.waits == %{}
    assert state.credit.refusals == %{}
  end

  test "cumulative small refunds below Resources.small/1 wake a waiting execution" do
    {first, second} = start_pair()
    small = Resources.small(:sys.get_state(Store).resources)
    chunk = div(small, 3) + 1
    assert chunk < small

    receipts =
      run(second, fn owned ->
        for _ <- 1..3 do
          {:ok, receipt} = Store.reserve_resource(owned, :scratch, chunk)
          receipt
        end
      end)

    :sys.replace_state(Store, &%{&1 | credit: %{&1.credit | released_since_wake: 0}})

    assert wait_for(first, 20_000_000) == :credit_busy
    refute_credit([first])

    [r1, r2, r3] = receipts

    run(second, fn _owned -> :ok = Store.release_resource(r1) end)
    refute_credit([first])
    assert :sys.get_state(Store).credit.released_since_wake in 1..(small - 1)

    run(second, fn _owned -> :ok = Store.release_resource(r2) end)
    refute_credit([first])
    assert :sys.get_state(Store).credit.released_since_wake in (2 * chunk)..(small - 1)

    run(second, fn _owned -> :ok = Store.release_resource(r3) end)
    assert_receive {:credit, ^first, :retry}, 1_000
    assert :sys.get_state(Store).credit.released_since_wake == 0
  end

  test "pressure escalation transitions an arena to pressed and wakes immediately" do
    margin = div(:sys.get_state(Store).resources.limit, 8)
    _holder = start(free_credit() - 2 * margin)
    requester = start(0)
    needed = free_credit() - div(margin, 2)
    assert needed > margin

    started = System.monotonic_time(:millisecond)

    result =
      run(requester, fn owned ->
        opts = Map.put(owned, :crawler_deadline, Crawler.Deadline.after_ms(5_000, :attempt))
        Store.reserve_resource(opts, :scratch, needed)
      end)

    elapsed = System.monotonic_time(:millisecond) - started
    assert {:ok, _receipt} = result
    assert elapsed < 2_500
  end

  test "first await_credit with press? returns retry once and sleeps on repeat" do
    {first, _second} = start_pair()

    assert run(first, fn %{execution_lease: lease} ->
             flags = %{press?: true, restart: nil}
             first_reply = GenServer.call(Store, {:await_credit, lease, make_ref(), flags})
             second_reply = GenServer.call(Store, {:await_credit, lease, make_ref(), flags})
             {first_reply, second_reply}
           end) == {:retry, :ok}
  end

  test "begin_execution forwards attempt_timeout so pre-lease waits wake at half attempt" do
    test = self()
    fake = spawn_link(fn -> fake_begin_server(test, 1) end)
    deadline = Crawler.Deadline.after_ms(400, :attempt)

    assert Crawler.Store.Protocol.begin_execution(
             fake,
             %{attempt_timeout: 400},
             deadline,
             nil
           ) == {:error, :requeued}

    assert_receive {:begin_attempt, 1, first_rem}
    assert_receive {:begin_attempt, 2, second_rem}
    assert first_rem > 200
    assert second_rem < 200
    assert second_rem > 0
  end

  test "begin_execution retries once immediately if await_credit crosses the half-attempt mark" do
    test = self()
    half = 59_500
    fake = spawn_link(fn -> fake_delayed_register_server(test, half, 1) end)
    deadline = Crawler.Deadline.after_ms(60_000, :attempt)

    assert Crawler.Store.Protocol.begin_execution(
             fake,
             %{attempt_timeout: 2 * half + 1},
             deadline,
             nil
           ) == {:error, {:limit, :max_retained_bytes}}

    assert_receive {:delayed_attempt, 1, first_rem}
    assert_receive {:delayed_attempt, 2, second_rem}
    refute_received {:delayed_attempt, 3, _}
    assert first_rem > half
    assert second_rem <= half
  end

  defp fake_delayed_register_server(test, half, attempt) do
    receive do
      {:"$gen_call", from, {:begin_execution, _opts, deadline}} ->
        remaining = Crawler.Deadline.remaining(deadline)
        send(test, {:delayed_attempt, attempt, remaining})
        GenServer.reply(from, {:error, :credit_busy})
        # Only the wait of the first attempt is registered after the mark.
        if attempt == 1, do: Process.sleep(max(remaining - half, 0))
        fake_delayed_register_server(test, half, attempt + 1)

      {:"$gen_call", {caller, _tag} = from, {:await_credit, nil, ref, _flags}} ->
        # Ends the second wait, which a third attempt would not read.
        if attempt == 3, do: send(caller, {:crawler_credit, ref, :timeout})
        GenServer.reply(from, {:ok, :infinity})
        fake_delayed_register_server(test, half, attempt)

      {:"$gen_call", from, {:end_credit_wait, nil, _ref}} ->
        GenServer.reply(from, :ok)
        fake_delayed_register_server(test, half, attempt)
    end
  end

  defp fake_begin_server(test, attempt) do
    receive do
      {:"$gen_call", from, {:begin_execution, _opts, deadline}} ->
        send(test, {:begin_attempt, attempt, Crawler.Deadline.remaining(deadline)})
        reply = if attempt == 1, do: {:error, :credit_busy}, else: {:error, :requeued}
        GenServer.reply(from, reply)
        fake_begin_server(test, attempt + 1)

      {:"$gen_call", from, {:await_credit, nil, _ref, _flags}} ->
        GenServer.reply(from, {:ok, :infinity})
        fake_begin_server(test, attempt)

      {:"$gen_call", from, {:end_credit_wait, nil, _ref}} ->
        GenServer.reply(from, :ok)
        fake_begin_server(test, attempt)
    end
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

  defp authority(name) do
    scope = unique_scope(name)
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{scope: scope, generation: Store.generation(scope)}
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

  # Asks as `Store.with_credit/2` does, until nothing gives way for it, and registers
  # the wait.
  defp wait_for(pid, bytes) do
    with :retry <- ask(pid, bytes), do: wait_for(pid, bytes)
  end

  defp ask(pid, bytes) do
    run(pid, fn %{execution_lease: lease} ->
      case GenServer.call(Store, {:reserve_resource, lease, :scratch, bytes, self()}) do
        {:ok, _receipt} ->
          :ok

        {:error, :credit_busy} ->
          register(lease)
      end
    end)
  end

  defp register(lease) do
    flags = %{press?: false, restart: nil}
    wait = GenServer.call(Store, {:await_credit, lease, make_ref(), flags})
    if wait == :ok, do: :credit_busy, else: wait
  end

  # Nothing can give way, so the oldest wait asks for what is left.
  defp give_last(pid, bytes) do
    assert_receive {:credit, ^pid, :retry}
    wait_for(pid, bytes)
  end

  # Every wait has to be asked again, and refused, before one of them gets the limit.
  defp refuse_until_limit(pids, bytes, refused \\ MapSet.new()) do
    assert_receive {:credit, pid, reply}
    assert pid in pids

    if reply == :retry do
      assert wait_for(pid, bytes) == :credit_busy
      refuse_until_limit(pids, bytes, MapSet.put(refused, pid))
    else
      assert {reply, refused} == {:limit, MapSet.new(pids)}
      pid
    end
  end

  defp ask_until_granted(pid, bytes) do
    assert_receive {:credit, ^pid, reply}
    assert reply == :retry
    with :credit_busy <- wait_for(pid, bytes), do: ask_until_granted(pid, bytes)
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

  defp crawl_body(bytes, opts \\ []) do
    body = :binary.copy("x", bytes)
    crawl("http://localhost/1.png", opts, &image(&1, body))
  end

  defp crawl_images(count, bytes, opts \\ []) do
    body = :binary.copy("x", bytes)
    html = Enum.map_join(1..count, &"<img src=\"/#{&1}.png\">")

    crawl("http://localhost/", opts, fn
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
  defp crawl(url, opts, plug) do
    :persistent_term.put(__MODULE__, plug)
    on_exit(fn -> :persistent_term.erase(__MODULE__) end)

    defaults = [
      assets: ["images"],
      max_depths: 2,
      workers: 10,
      respect_robots: false,
      req_options: [plug: &__MODULE__.respond/1]
    ]

    {:ok, crawl} = start_crawl(url, Keyword.merge(defaults, opts))
    await_idle(crawl)
    wait(fn -> assert CreditWaits.quiet?(:sys.get_state(Store), :store) end)
    crawl
  end

  def respond(conn), do: :persistent_term.get(__MODULE__).(conn)
end

defmodule Crawler.Store.CreditRestartTest do
  # In a VM of its own because the tests hold almost all of the Store-wide retained budget.
  use Crawler.OwnVM, case: Crawler.TestCase

  alias Crawler.Store
  alias Crawler.Store.CreditWaits
  alias Crawler.Store.ResourceManager

  defmodule Reporter do
    def parse(result), do: send(:persistent_term.get(__MODULE__), {:parsed, result})
  end

  defmodule Deferring do
    def perform(_fetch, _opts), do: {:error, :representation_deferred}
  end

  setup do
    empty_store()
    %{share: div(free_credit(), 2) - 4_000_000}
  end

  describe "a job that can run again" do
    test "gives way to an older one, and begins again when that one has ended", c do
      first = start_job(:first, c.share)
      second = start_job(:second, c.share)
      assert grow(second, 20_000_000) == :waits
      send(first, {:grow, 20_000_000})
      assert_receive {:grown, :first, {:ok, _receipt}}
      assert_receive {:grown, :second, {:error, :representation_deferred}}
      refute_begun(:second)
      assert map_size(scheduler().resumed) == 1

      stop(first)
      assert_receive {:begun, :second, ^second}
      assert map_size(scheduler().resumed) == 1
      send(second, {:grow, 20_000_000})
      assert_receive {:grown, :second, {:ok, _receipt}}
      stop(second)
    end

    test "gives way, though it is the oldest one, when the others cannot", c do
      first = start_job(:first, c.share)
      second = start_job(:second, c.share, nil)
      assert grow(second, 20_000_000) == :waits
      send(first, {:grow, 20_000_000})
      assert_receive {:grown, :first, {:error, :representation_deferred}}
      assert_receive {:grown, :second, {:ok, _receipt}}
      refute_begun(:first)

      stop(second)
      assert_receive {:begun, :first, ^first}
      stop(first)
    end

    test "gets the limit when it waits alone", c do
      pid = start_job(:only, c.share)
      send(pid, {:grow, 40_000_000})
      assert_receive {:grown, :only, {:error, {:limit, :max_retained_bytes}}}
      stop(pid)
    end

    # It would begin again at once, in the place that it gave up.
    test "does not give way when the callback of another one waits for it", c do
      test = self()
      other = start_job(:other, c.share, nil)
      inner = fn -> run_job(:inner, c.share, :start, test) end
      outer = start_job(:outer, 1_000_000, nil, inner)
      assert_receive {:begun, :inner, inner}
      assert grow(inner, 20_000_000) == :waits
      send(other, {:grow, 20_000_000})
      assert_receive {:grown, :inner, {:error, {:limit, :max_retained_bytes}}}
      assert_receive {:grown, :other, {:ok, _receipt}}
      for pid <- [inner, outer, other], do: stop(pid)
    end

    test "runs again when its response gave way before it began" do
      pid = start_job(:only, 1_000_000)
      run(pid, &Store.response_source/1)
      assert_receive {:begun, :only, ^pid}
      stop(pid)
    end

    test "has dropped all that it held when it begins again", c do
      first = start_job(:first, c.share)
      second = start_job(:second, c.share)
      used = used()
      assert grow(second, 20_000_000) == :waits
      send(first, {:grow, 20_000_000})
      assert_receive {:grown, :first, {:ok, _receipt}}
      wait(fn -> assert_in_delta used(), used - c.share + 20_000_000, 400_000 end)
      refute_begun(:second)
      stop(first)
      assert_receive {:begun, :second, ^second}
      stop(second)
    end
  end

  describe "after a stall" do
    test "half as many begin, and one more each time that as many have ended" do
      run = {:scope, :generation}
      [first, second] = for name <- [:first, :second], do: start_job(name, 1_000_000)
      put_turn(%{arena: make_ref(), window: 2, full: 4, moved: now()})
      refute begins?(run)
      stop(first)
      wait(fn -> assert begins?(run) end)
      wait(fn -> assert_in_delta turn().window, 2.5, 0.01 end)
      third = start_job(:third, 1_000_000)
      stop(second)
      wait(fn -> assert_in_delta turn().window, 2.9, 0.01 end)
      for name <- [:fourth, :fifth, :sixth], do: name |> start_job(1_000_000) |> stop()
      wait(fn -> assert_in_delta turn().window, 3.83, 0.01 end)
      :seventh |> start_job(1_000_000) |> stop()
      wait(fn -> assert turn() == nil end)
      stop(third)
    end

    # What a crawl could not hold says nothing about the next one.
    test "any number begins once no work is left" do
      put_turn(%{arena: make_ref(), window: 1, full: 4, moved: now()})
      jobs = for name <- [:first, :second], do: start_job(name, 1_000_000)
      assert turn() == nil
      for pid <- jobs, do: stop(pid)

      # Two that wait to begin are work.
      put_turn(%{arena: make_ref(), window: 1, full: 4, moved: now()})
      job = %{authority: {:scope, :generation, nil}}
      workers = for _ <- 1..2, into: %{}, do: {make_ref(), %{job: job, blocked: {%{}, 0}}}
      state = %{:sys.get_state(Store) | scheduler_workers: workers}
      {true, state} = CreditWaits.begins(state, {:scope, :generation})
      assert map_size(state.credit.turns) == 1
    end

    test "none begins while the one that has its turn waits", c do
      pid = start_job(:only, c.share)
      other = start_job(:other, 1_000_000)
      assert grow(pid, 40_000_000) == :waits
      state = waiting_state()
      [arena] = Map.keys(state.credit.waits)
      turn = %{arena: arena, window: 9, full: 10, moved: now()}
      state = put_in(state.credit.turns, %{store: turn})
      assert {false, _} = CreditWaits.begins(state, {:scope, :generation})
      other_turn = %{turn | arena: make_ref()}
      state = put_in(state.credit.turns, %{store: other_turn})
      assert {true, _} = CreditWaits.begins(state, {:scope, :generation})
      stop(other)
      assert_receive {:grown, :only, {:error, {:limit, :max_retained_bytes}}}
      stop(pid)
    end

    # An open one can wait for it in a way that the Store does not see.
    test "one begins nevertheless when none has ended for a while" do
      pid = start_job(:only, 1_000_000)
      put_turn(%{arena: make_ref(), window: 1, full: 4, moved: now() - 5_000})
      {true, state} = CreditWaits.begins(:sys.get_state(Store), {:scope, :generation})
      assert {false, ^state} = CreditWaits.begins(state, {:scope, :generation})
      stop(pid)
    end

    test "a run's own stall keeps no other run from beginning" do
      pid = start_job(:only, 1_000_000)
      state = :sys.get_state(Store)
      %{arena: arena} = state.executions[state.execution_workers[pid]]
      %{run: run} = state.resources.arenas[arena]
      turn = %{arena: make_ref(), window: 1, full: 4, moved: now()}
      state = put_in(state.credit.turns, %{run => turn})
      assert {true, _} = CreditWaits.begins(state, {:other, :generation})
      assert {false, _} = CreditWaits.begins(state, run)
      stop(pid)
    end

    test "one that a callback waits for begins in the place of that one" do
      test = self()
      turn = %{arena: make_ref(), window: 1, full: 4, moved: now() + 60_000}

      inner = fn ->
        :sys.replace_state(Store, &put_in(&1.credit.turns, %{store: turn}))
        run_job(:inner, 1_000_000, nil, test)
      end

      outer = start_job(:outer, 1_000_000, nil, inner)
      assert_receive {:begun, :inner, inner}
      put_turn(turn)
      for pid <- [inner, outer], do: stop(pid)
    end

    # The attempt would end before the worker could begin. This run ends so early that more
    # than half of each attempt is gone at once, but late enough for a slow machine.
    test "a job that waits to begin goes back to its queue" do
      filler = start_job(:filler, 1_000_000)
      put_turn(%{arena: make_ref(), window: 1, full: 4, moved: now() + 60_000})
      :persistent_term.put(__MODULE__, &image(&1, 1_000))
      ends = [attempt_timeout: 600_000, run_deadline: Crawler.Deadline.after_ms(60_000)]
      opts = ends ++ [retries: 0, workers: 1] ++ crawl_options()
      {:ok, crawl} = start_crawl("http://localhost/a.png", opts)

      first =
        wait(fn ->
          assert [claim] = claims(crawl)
          claim
        end)

      wait(fn ->
        assert [claim] = claims(crawl)
        assert claim != first
      end)

      stop(filler)
      await_idle(crawl)
      assert {:ok, %{state: :succeeded}} = Crawler.run_status(crawl)
    end
  end

  describe "a crawl" do
    test "of files that its workers cannot all hold stores them in turn" do
      crawl = crawl_files(100, 50, "png", &image(&1, 8_000_000))
      assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)

      for index <- 1..100,
          do: assert(Store.find_processed({"http://localhost/#{index}.png", crawl.scope}))
    end

    test "of pages whose text its workers cannot all hold analyzes them in turn" do
      page = :binary.copy("some words ", 460_000)
      crawl = crawl_files(30, 30, "html", &html(&1, page))
      assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)
    end

    # Their responses are not requested again, so they stay in memory.
    test "of pages that set cookies and that its workers cannot all hold uses each once" do
      page = :binary.copy("some words ", 460_000)
      counts = :counters.new(1, [])

      crawl =
        crawl_files(30, 30, "html", fn conn ->
          :counters.add(counts, 1, 1)
          cookie = "id=#{System.unique_integer([:positive])}; Max-Age=600"
          conn |> Plug.Conn.put_resp_header("set-cookie", cookie) |> html(page)
        end)

      assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)
      assert :counters.get(counts, 1) == 30
      scheduler = scheduler()
      assert {scheduler.pinned, scheduler.first, scheduler.resumed} == {%{}, %{}, %{}}
      assert MapSet.size(scheduler.kept) == 0
    end

    # Each needs more than the share that an analysis is content with, and all of them
    # together hold what one of them then lacks.
    test "of pages that need much for their styles analyzes them in turn" do
      rules = :binary.copy(".c1 a:hover{color:#fff;margin:0 auto}", 14_000)
      test = self()

      watch = fn
        nil, {:in, {:"$gen_call", _from, {:await_credit, _, _, %{restart: restart}}}}, _name ->
          send(test, {:waits, restart})
          nil

        nil, _event, _name ->
          nil
      end

      :ok = :sys.install(Store, {watch, nil})
      on_exit(fn -> :sys.remove(Store, watch) end)
      crawl = crawl_files(60, 60, "html", &html(&1, "<style>#{rules}</style>"))
      :ok = :sys.remove(Store, watch)
      assert_received {:waits, :source}
      assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)
    end
  end

  test "a job that runs again has no result that its parser sees" do
    :persistent_term.put(Reporter, self())
    :persistent_term.put(__MODULE__, &image(&1, 1_000))
    opts = [parser: Reporter, retrier: Deferring] ++ crawl_options()
    {:ok, crawl} = start_crawl("http://localhost/a.png", opts)
    await_idle(crawl)
    refute_received {:parsed, _result}
  end

  test "a request that runs again says so to its job" do
    failure = Crawler.HTTP.Failure.new(:representation_deferred)
    assert failure.reason == :representation_deferred
    assert Exception.message(failure) == "request runs again"
  end

  test "direct fetches that cannot all hold their bodies have them in turn" do
    :persistent_term.put(__MODULE__, &image(&1, 8_000_000))
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    opts = Map.merge(Map.new(crawl_options()), %{scope: scope, html_tag: "img", retries: 0})

    results =
      1..40
      |> Task.async_stream(
        &Crawler.Fetcher.fetch(Map.put(opts, :url, "http://localhost/#{&1}.png")),
        max_concurrency: 40,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?(%Store.Page{}, &1))
  end

  defp crawl_files(count, workers, type, answer) do
    links =
      Enum.map_join(1..count, fn index ->
        if type == "png",
          do: "<img src='/#{index}.png'>",
          else: "<a href='/#{index}.html'>x</a>"
      end)

    :persistent_term.put(__MODULE__, fn
      %{request_path: "/"} = conn -> html(conn, links)
      conn -> answer.(conn)
    end)

    opts =
      [workers: workers, max_depths: 2] ++ crawl_options()

    {:ok, crawl} = start_crawl("http://localhost/", opts)
    await_idle(crawl)
    crawl
  end

  defp crawl_options do
    on_exit(fn -> :persistent_term.erase(__MODULE__) end)
    [assets: ["images"], respect_robots: false, req_options: [plug: &__MODULE__.respond/1]]
  end

  # The adapter's closure is in the options that every job keeps, so it must not
  # hold the bodies.
  def respond(conn), do: :persistent_term.get(__MODULE__).(conn)

  defp html(conn, body),
    do: conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(200, body)

  defp image(conn, bytes) do
    conn
    |> Plug.Conn.put_resp_content_type("image/png")
    |> Plug.Conn.send_resp(200, :binary.copy("x", bytes))
  end

  # Runs a direct job that holds `bytes` and does what the test asks of it. Answers
  # with the process of its execution, which also runs it again.
  defp start_job(name, bytes, restart \\ :start, callback \\ nil) do
    test = self()

    spawn_link(fn -> send(test, {:ended, name, run_job(name, bytes, restart, test, callback)}) end)

    assert_receive {:begun, ^name, executor}
    on_exit(fn -> Process.exit(executor, :kill) end)
    executor
  end

  defp run_job(name, bytes, restart, test, callback \\ nil) do
    Crawler.Execution.run_job(
      %{
        url: "http://localhost/#{name}",
        scope: make_ref(),
        html_tag: "img",
        attempt_timeout: 120_000,
        max_analysis_bytes: 67_108_864
      },
      fn owned ->
        for _ <- 1..16 do
          {:ok, receipt} = Store.reserve_resource(owned, :scratch, div(bytes, 16))
          :ok = Store.commit_resource(receipt, div(bytes, 16))
        end

        send(test, {:begun, name, self()})
        if callback, do: callback.()
        serve(Map.put(owned, :credit_restart, restart), name, test)
      end
    )
  end

  defp serve(owned, name, test) do
    receive do
      {:grow, bytes} ->
        result = Store.reserve_resource(owned, :scratch, bytes)
        send(test, {:grown, name, result})
        if match?({:ok, _}, result), do: serve(owned, name, test), else: result

      {:run, callback} ->
        callback.(owned)

      :stop ->
        :done
    end
  end

  defp run(pid, callback), do: send(pid, {:run, callback})

  # Answers once the request waits, or with its result. One that will be answered can
  # also wait for a moment, so only a request that waits for another is asked here.
  defp grow(pid, bytes) do
    waits = waits()
    send(pid, {:grow, bytes})
    await_growth(waits)
  end

  defp await_growth(before) do
    receive do
      {:grown, _name, {:ok, _receipt}} -> {:ok, :granted}
      {:grown, _name, {:error, {:limit, _}} = error} -> error
    after
      5 -> if waits() > before, do: :waits, else: await_growth(before)
    end
  end

  defp waits do
    credit = :sys.get_state(Store).credit
    map_size(credit.waits) + map_size(credit.asked)
  end

  # It asks again from time to time, and does not wait meanwhile.
  defp waiting_state do
    state = :sys.get_state(Store)
    if map_size(state.credit.waits) == 1, do: state, else: waiting_state()
  end

  defp refute_begun(name) do
    for _ <- 1..4, do: :sys.get_state(Store)
    refute_received {:begun, ^name, _executor}
  end

  defp stop(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
  end

  defp put_turn(turn) do
    :sys.replace_state(Store, &put_in(&1.credit.turns, %{store: turn}))
    on_exit(fn -> :sys.replace_state(Store, &put_in(&1.credit.turns, %{})) end)
  end

  defp turn, do: :sys.get_state(Store).credit.turns[:store]
  defp begins?(run), do: elem(CreditWaits.begins(:sys.get_state(Store), run), 0)
  defp now, do: System.monotonic_time(:millisecond)

  defp claims(crawl) do
    for {claim, %{run: run}} <- scheduler().claims,
        run == {crawl.scope, crawl.generation},
        do: claim
  end

  defp scheduler, do: :sys.get_state(Store).scheduler
  defp used, do: :sys.get_state(Store).resources.used

  defp free_credit do
    ledger = ResourceManager.ledger(:sys.get_state(Store))
    ledger.limit - ledger.used - ledger.budget.global
  end
end

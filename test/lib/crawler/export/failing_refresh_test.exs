defmodule Crawler.Export.FailingRefreshTest do
  # In a VM of its own because the tests replace the CSS settlement port of the Store.
  use Crawler.OwnVM, case: Crawler.TestCase

  import Crawler.TestHelpers, only: [physical_tmp: 0, wait: 1, wait: 2]

  alias Crawler.Export.Client
  alias Crawler.Export.Plan
  alias Crawler.Store
  alias Crawler.Store.CssState
  alias Crawler.Store.Export

  # A loaded machine gives this VM little time, so its waits and deadlines are long.
  @moduletag timeout: 60_000

  defmodule Site do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {caller, pages, held}) do
      path = conn.request_path
      send(caller, {:requested, path, self()})

      if path in held do
        receive do
          {:respond, ^path} -> :ok
        end
      end

      type =
        case Path.extname(path) do
          ".css" -> "text/css"
          ".png" -> "image/png"
          _ -> "text/html"
        end

      case pages[path] do
        nil ->
          send_resp(conn, 404, "")

        body when is_function(body) ->
          conn |> put_resp_content_type(type) |> send_resp(200, body.())

        body ->
          conn |> put_resp_content_type(type) |> send_resp(200, body)
      end
    end
  end

  defmodule Silent do
    @moduledoc false
    def parse(%Crawler.Store.Page{} = page), do: {:ok, page}
    def parse(other), do: Crawler.Parser.parse(other)
  end

  defmodule Warns do
    @moduledoc false
    def parse(%Crawler.Store.Page{}), do: {:warn, :not_parsed}
    def parse(other), do: Crawler.Parser.parse(other)
  end

  @pages %{
    "/" => ~s|<link rel="stylesheet" href="/a.css"><link rel="stylesheet" href="/b.css">|,
    "/late" =>
      ~s|<link rel="stylesheet" href="/a.css"><link rel="stylesheet" href="/b.css"><img src="/l.png">|,
    "/l.png" => "l",
    "/a.css" => ":root{--p:url(p.png)}",
    "/b.css" => "i{background:var(--p)}",
    "/p.png" => "p"
  }

  # What a refresh of `/a.css` reads, made unusable after the sheet was staged.
  @faults [
    missing_file: {:snapshot, :enoent},
    wrong_digest: {:snapshot, :digest_mismatch},
    too_large: {:limit, :max_retained_bytes},
    raises: {:snapshot, :refresh_raised}
  ]

  setup do
    parent = Path.join(physical_tmp(), "refresh-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    %{parent: parent, root: Path.join(parent, "archive")}
  end

  for {fault, reason} <- @faults do
    test "a refresh that fails by #{fault} in the job of another page ends the export", c do
      opts = run(c, held: ["/b.css", "/l.png"], page: "/late", workers: 4)
      pid = settled(opts, "/b.css", 2)
      break(opts, unquote(fault))
      started = System.monotonic_time(:millisecond)
      send(pid, {:respond, "/b.css"})

      # The picture is still being fetched.
      wait(2_000, fn -> assert export(opts).failure == unquote(Macro.escape(reason)) end)
      assert_receive {:requested, "/l.png", late}
      assert Process.alive?(late)
      send(late, {:respond, "/l.png"})
      assert_ended(c, opts, unquote(Macro.escape(reason)), started)
    end

    test "a refresh that fails by #{fault} in a CSS runner ends the export", c do
      opts = run(c, held: ["/b.css"])
      pid = settled(opts, "/b.css")
      break(opts, unquote(fault))
      started = System.monotonic_time(:millisecond)
      dirty(opts)
      wait(fn -> assert export(opts).failure end)
      send(pid, {:respond, "/b.css"})
      assert_ended(c, opts, unquote(Macro.escape(reason)), started)
    end
  end

  # The attempt of the job that has the refresh ends, or the job does. Another finishes it.
  for ending <- [:killed, :deadline] do
    test "a refresh whose job is #{ending} is finished by a CSS runner", c do
      opts =
        run(c,
          held: ["/b.css"],
          attempt_timeout: if(unquote(ending) == :deadline, do: 5_000, else: 20_000)
        )

      pid = settled(opts, "/b.css")
      hook = hold_refresh()
      send(pid, {:respond, "/b.css"})
      assert_receive {:refreshing, executor}, 20_000
      if unquote(ending) == :killed, do: Process.exit(executor, :kill)

      wait(10_000, fn ->
        assert {:ok, %{state: state}} = Crawler.export_status(opts)
        assert state in [:ready, :limited, :failed]
      end)

      :sys.remove(Store, hook)
      wait(fn -> assert {:ok, %{terminal?: true}} = Crawler.run_status(opts) end)
      status = elem(Crawler.export_status(opts), 1)
      # A stylesheet whose time was up is missing, as without a refresh.
      assert {status.state, status.reason} in [{:ready, nil}, {:limited, {:deadline, :attempt}}]
      assert released(opts) == []
    end
  end

  # The first sheet is stale for good, because the group's last revision has no result.
  for {option, limit} <- [max_css_work: :work, max_css_pictures: :pictures],
      held <- [["/b.css"], []] do
    test "a group over #{option} ends its archive with the limit (held: #{inspect(held)})", c do
      rules = Enum.map_join(1..200, &"x#{&1}{background:var(--v#{&1},url(#{&1}.png))}")
      pages = %{@pages | "/a.css" => "q{background:var(--q,url(p.png))}", "/b.css" => rules}
      opts = run(c, [held: unquote(held), pages: pages] ++ [{unquote(option), 100}])
      if unquote(held) != [], do: send(settled(opts, "/b.css"), {:respond, "/b.css"})
      started = System.monotonic_time(:millisecond)
      assert_ended(c, opts, {:limit, {:css_graph, unquote(limit)}}, started, :limited)
    end
  end

  for parser <- [Silent, Warns] do
    test "a parser that stages nothing ends the archive (#{inspect(parser)})", c do
      started = System.monotonic_time(:millisecond)
      opts = run(c, pages: %{"/" => "<p>x"}, parser: unquote(parser))
      assert_ended(c, opts, {:snapshot, :unstaged_metadata}, started)
    end
  end

  describe "a CSS runner that does not settle" do
    setup do
      settle = :sys.get_state(Store).ports.css_settlement
      on_exit(fn -> port(settle) end)
    end

    for {name, reason} <- [
          raises: {:snapshot, :css_runner_failed},
          exits: {:snapshot, :css_runner_failed}
        ] do
      test "is not started without end when it #{name}", c do
        opts = run(c, held: ["/b.css"])
        pid = settled(opts, "/b.css")
        test = self()

        port(fn _opts, _group, _revision ->
          send(test, :runner)
          if unquote(name) == :raises, do: raise("runner"), else: exit(:runner)
        end)

        started = System.monotonic_time(:millisecond)
        dirty(opts)
        for _ <- 1..3, do: assert_receive(:runner, 2_000)
        wait(fn -> assert Map.get(:sys.get_state(Store).css_unsettled, key(opts), 0) == 0 end)
        refute_received :runner
        # Nothing else refreshes the row, since `/b.css` ends without its page.
        Process.exit(pid, :kill)
        assert_ended(c, opts, unquote(Macro.escape(reason)), started)
      end
    end

    test "reports the limit that refused it", c do
      opts = run(c, held: ["/b.css"], save_to: nil)
      pid = settled(opts, "/b.css")
      port(fn _opts, _group, _revision -> {:error, {:limit, :max_pending}} end)
      assert {:ok, %{reported_limit: nil}} = Crawler.run_status(opts)
      refresh_css(opts)

      wait(fn ->
        assert {:ok, %{reported_limit: {:limit, :max_pending}}} = Crawler.run_status(opts)
      end)

      send(pid, {:respond, "/b.css"})
    end
  end

  describe "a refresh that a CSS runner could not finish" do
    setup do
      settle = :sys.get_state(Store).ports.css_settlement
      on_exit(fn -> port(settle) end)
      %{settle: settle}
    end

    # Each visit of a member makes it dirty, so the rows that are left become more.
    test "goes on from the members that it has visited", c do
      links = for n <- 1..4, do: ~s(<link rel="stylesheet" href="/#{n}.css">)
      sheets = Map.new(1..4, &{"/#{&1}.css", "i#{&1}{background:url(#{&1}.png)}"})
      pages = Map.merge(@pages, Map.put(sheets, "/", [links, ~s(<img src="/l.png">)]))
      opts = run(c, held: ["/l.png"], pages: pages)
      pid = settled(opts, "/l.png")
      run_port(c.settle, [:nothing, :batch, :batch])
      dirty(opts)
      Process.exit(pid, :kill)
      ended(opts, {:ready, nil})
      assert runners() == [:nothing, :batch, :batch, :settle]
    end

    test "ends when it finds no more to do", c do
      opts = run(c, held: ["/b.css"])
      pid = settled(opts, "/b.css")
      run_port(c.settle, List.duplicate(:nothing, 20))
      started = System.monotonic_time(:millisecond)
      dirty(opts)
      Process.exit(pid, :kill)
      assert_ended(c, opts, {:deadline, :attempt}, started)
      assert runners() == [:nothing, :nothing]
    end

    # Without a result, a version only starts the same steps again.
    for ending <- [:fails, :exits] do
      test "ends when each runner starts another version and #{ending}", c do
        opts = run(c, held: ["/b.css"])
        pid = settled(opts, "/b.css")
        run_port(c.settle, List.duplicate({:revise, unquote(ending)}, 200))
        started = System.monotonic_time(:millisecond)
        dirty(opts)
        Process.exit(pid, :kill)
        assert ended(opts).state in [:failed, :limited]
        assert System.monotonic_time(:millisecond) - started < 6_000
        assert length(runners()) <= 12
      end
    end

    test "a runner that ended well starts the count of the others again", c do
      opts = run(c, held: ["/b.css"])
      pid = settled(opts, "/b.css")
      run_port(c.settle, [:exit, :exit, :settle, :exit, :exit, :settle])

      for _ <- 1..2 do
        refresh_css(opts)
        for step <- [:exit, :exit, :settle], do: assert_receive({:runner, ^step}, 2_000)
        wait(fn -> assert Map.get(:sys.get_state(Store).css_unsettled, key(opts), 0) == 0 end)
        state = :sys.get_state(Store)

        assert match?([{:ok, _}], outcomes(state, opts))
      end

      send(pid, {:respond, "/b.css"})
    end
  end

  # The refreshes of the two would replace each other's sheet in the group.
  test "a stylesheet that is fetched twice with other bytes ends its refreshes", c do
    {:ok, fetches} = Agent.start_link(fn -> 0 end)

    sheet = fn ->
      n = Agent.get_and_update(fetches, &{&1 + 1, &1 + 1})
      ":root{--p:url(#{n}.png)}b{background:var(--p)}"
    end

    page =
      ~s|<link rel="stylesheet" href="/a.css">| <>
        ~s|<link rel="stylesheet" href="/a.css" crossorigin="anonymous">| <>
        "<style>i{background:var(--p)}</style>"

    opts = run(c, pages: %{"/" => page, "/a.css" => sheet, "/1.png" => "1", "/2.png" => "2"})
    ended(opts, {:ready, nil})
    assert Agent.get(fetches, & &1) == 2
    manifest = Jason.decode!(File.read!(Path.join(c.root, "manifest.json")))
    urls = Enum.map(manifest["resources"], &URI.parse(&1["url"]).path)
    assert Enum.count(urls, &(&1 == "/a.css")) == 2
    assert export(opts).css_epoch <= 8
    assert export(opts).css_commits > 0
  end

  test "cancelling a run while a refresh is held leaves nothing", c do
    opts = run(c, held: ["/b.css"])
    pid = settled(opts, "/b.css")
    hook = hold_refresh()
    send(pid, {:respond, "/b.css"})
    assert_receive {:refreshing, _executor}, 20_000
    Crawler.stop(opts)
    :sys.remove(Store, hook)

    wait(fn ->
      assert released(opts) == []
      refute is_map_key(:sys.get_state(Store).exports, key(opts))
      assert File.ls!(c.parent) -- [".crawler-fs-claims"] == []
    end)
  end

  # Runners that do what `steps` say, one each, and after them what they are for.
  defp run_port(settle, steps) do
    test = self()
    {:ok, steps} = Agent.start_link(fn -> steps end)

    port(fn opts, group, revision ->
      step = Agent.get_and_update(steps, &{List.first(&1) || :settle, Enum.drop(&1, 1)})
      send(test, {:runner, step})
      runner(step, opts, group, revision, settle)
    end)
  end

  defp runner(:settle, opts, group, revision, settle), do: settle.(opts, group, revision)
  defp runner(:nothing, _opts, _group, _revision, _settle), do: {:error, {:deadline, :attempt}}
  defp runner(:exit, _opts, _group, _revision, _settle), do: exit(:runner)

  defp runner(:batch, opts, _group, _revision, _settle) do
    in_runner(opts, fn owned, epoch ->
      {:ok, {:batch, [], 2}, receipt} = Client.refresh_batch(owned, epoch, 2)
      Store.release_resource(receipt)
    end)
  end

  defp runner({:revise, ending}, opts, group, _revision, _settle) do
    in_runner(opts, fn owned, _epoch ->
      Store.notify_css_revision(owned, group, {make_ref(), 1}, nil)
      :sys.get_state(Store)
    end)
    |> then(&if(ending == :exits, do: exit(:runner), else: &1))
  end

  # Like an attempt whose time is up after `work`.
  defp in_runner(opts, work) do
    opts
    |> Crawler.Options.assign_defaults()
    |> Crawler.Execution.run_css(fn owned ->
      {:ok, export} = Client.context(owned)
      work.(owned, export.epoch)
      {:error, {:deadline, :attempt}}
    end)
  end

  defp runners do
    receive do
      {:runner, step} -> [step | runners()]
    after
      0 -> []
    end
  end

  defp outcomes(state, opts),
    do: for({{run, _}, record} <- state.css_jobs, run == key(opts), do: record.outcome)

  defp ended(opts) do
    wait(10_000, fn ->
      {:ok, status} = Crawler.export_status(opts)
      assert status.state in [:ready, :limited, :failed, :cancelled]
      status
    end)
  end

  defp ended(opts, expected) do
    status = ended(opts)
    assert {status.state, status.reason} == expected
  end

  defp port(settle), do: :sys.replace_state(Store, &put_in(&1.ports.css_settlement, settle))

  defp key(opts), do: {opts.scope, opts.generation}
  defp export(opts), do: :sys.get_state(Store).exports[key(opts)]

  defp run(c, options) do
    {held, options} = Keyword.pop(options, :held, [])
    {pages, options} = Keyword.pop(options, :pages, @pages)
    {page, options} = Keyword.pop(options, :page, "/")

    {:ok, opts} =
      Crawler.crawl(
        "https://refresh.test" <> page,
        Keyword.merge(
          [
            scope: make_ref(),
            save_to: c.root,
            assets: ["css", "images"],
            max_depths: 8,
            workers: 2,
            retries: 0,
            run_timeout: 45_000,
            respect_robots: false,
            req_options: [plug: {Site, {self(), pages, held}}, retry: false]
          ],
          options
        )
      )

    on_exit(fn -> Crawler.stop(opts) end)
    opts
  end

  # All but the held page has ended.
  defp settled(opts, path, held \\ 1) do
    assert_receive {:requested, ^path, pid}, 20_000

    wait(20_000, fn ->
      state = :sys.get_state(Store)
      assert Crawler.Frontier.pending(state.scheduler.frontier, key(opts)) == held
      assert Map.get(state.css_unsettled, key(opts), 0) == 0
      if opts[:save_to], do: assert(state.exports[key(opts)].helper.dirty_count == 0)
    end)

    pid
  end

  defp sheet(record, state) do
    Enum.find(record.helper.targets, fn {id, row} ->
      row.descriptor && state.scheduler.frontier.jobs[id].job.logical_key =~ "/a.css"
    end)
  end

  defp break(opts, fault) do
    key = key(opts)
    stage = export(opts).receipt.stage

    :sys.replace_state(Store, fn state ->
      record = state.exports[key]
      {id, row} = sheet(record, state)
      operation = if row.bound, do: row.bound.operation, else: row.descriptor.lexical_operation
      %Plan{} = plan = record.helper.staged[operation]
      record = broken(fault, record, id, operation, plan, stage)
      put_in(state.exports[key], record)
    end)
  end

  defp broken(:missing_file, record, _id, _operation, plan, stage) do
    File.rm!(Path.join([stage, "metadata", plan.path]))
    record
  end

  defp broken(:wrong_digest, record, _id, operation, _plan, _stage),
    do: put_in(record.helper.staged[operation].digest, :crypto.hash(:sha256, "other"))

  defp broken(:too_large, record, _id, operation, _plan, _stage),
    do: put_in(record.helper.staged[operation].read_capacity, 500_000_000)

  defp broken(:raises, record, id, _operation, _plan, _stage),
    do: update_in(record.target_contexts[id], &%{&1 | dispatch_context: {:not_a_map, 0}})

  # A newer version of the group than the rows have, and a runner that refreshes them.
  defp dirty(opts) do
    key = key(opts)

    :sys.replace_state(Store, fn state ->
      record = state.exports[key]
      [{group, %{version: version}} | _] = Map.to_list(record.helper.groups)
      version = %{version | serial: record.css_epoch + 1}
      {:ok, helper} = Export.invalidate(record.helper, group, version)
      record = %{record | helper: helper, css_epoch: version.serial}
      {:ok, state} = CssState.refresh(put_in(state.exports[key], record), key, [group])
      state
    end)
  end

  defp refresh_css(opts) do
    :sys.replace_state(Store, fn state ->
      groups = for {{run, group}, _record} <- state.css_jobs, run == key(opts), do: group
      {:ok, state} = CssState.refresh(state, key(opts), groups)
      state
    end)
  end

  # Holds the worker that has a refresh when it asks for the row's next version.
  defp hold_refresh do
    test = self()
    hook = make_ref()

    held = fn
      :armed, {:in, {:"$gen_call", {pid, _}, request}}, _process ->
        if refresh?(request) do
          true = :erlang.suspend_process(pid)
          send(test, {:refreshing, pid})
          :held
        else
          :armed
        end

      state, _event, _process ->
        state
    end

    :ok = :sys.install(Store, {hook, held, :armed})
    on_exit(fn -> :sys.remove(Store, hook) end)
    hook
  end

  defp refresh?(request), do: inspect(request, limit: :infinity) =~ ":refresh_candidate"

  defp assert_ended(c, opts, reason, started, run \\ nil) do
    status =
      wait(8_000, fn ->
        {:ok, status} = Crawler.export_status(opts)
        assert status.state in [:ready, :limited, :failed, :cancelled]
        assert {:ok, %{terminal?: true} = ended} = Crawler.run_status(opts)
        if run, do: assert(ended.state == run)
        status
      end)

    assert System.monotonic_time(:millisecond) - started < 6_000
    refute status.ready?

    case reason do
      {kind, _} when kind in [:limit, :deadline] ->
        assert {:limited, ^reason} = {status.state, status.reason}

      {:snapshot, _} ->
        assert {:failed, ^reason} = {status.state, status.reason}
    end

    wait(fn ->
      record = export(opts)
      assert record.filesystem == nil and record.cleanup_failure == nil
      assert record.custody == %{} and record.driver == nil
      assert %{targets: rows, dirty_count: 0, pending_fanouts: 0} = record.helper
      assert rows == %{} and record.helper.staged == %{} and record.helper.pending == %{}
      assert record.helper.descriptor_bytes == 0
      assert released(opts) == []
      refute File.exists?(c.root)
      assert File.ls!(c.parent) -- [".crawler-fs-claims"] == []
    end)

    Crawler.stop(opts)

    wait(fn ->
      state = :sys.get_state(Store)
      refute is_map_key(state.exports, key(opts))
      assert for({_ref, %{run: run}} <- state.resources.receipts, run == key(opts), do: run) == []
      assert for({{run, _group}, _} <- state.css_jobs, run == key(opts), do: run) == []
      assert for({_ref, {run, _group}} <- state.css_runners, run == key(opts), do: run) == []
    end)
  end

  # The receipts of the run that a process of it still holds.
  defp released(opts) do
    state = :sys.get_state(Store)
    kept = [Process.whereis(Store), Process.whereis(Crawler.Parser.CssSheets)]

    for {ref, %{run: run, holders: holders}} <- state.resources.receipts,
        run == key(opts),
        pid <- Map.keys(holders),
        pid not in kept,
        do: {ref, pid}
  end
end

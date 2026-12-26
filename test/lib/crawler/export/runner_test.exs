defmodule Crawler.Export.RunnerTest do
  use ExUnit.Case, async: false

  import Crawler.TestHelpers, only: [wait: 1]

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Execution
  alias Crawler.Export.Plan
  alias Crawler.Export.Runner
  alias Crawler.Export.Runtime
  alias Crawler.Export.StagedIO
  alias Crawler.ExportLifecycleHelpers
  alias Crawler.Fetcher
  alias Crawler.Options
  alias Crawler.StageHelpers
  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.Store.Retained
  alias Crawler.StoreInspection

  @moduletag :tmp_dir
  @html ~s|<meta charset="utf-8"><a href="https://user:secret@example.test/missing#frag">missing</a>|

  setup %{tmp_dir: tmp_dir} do
    root = Path.expand(tmp_dir)
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    scope = make_ref()

    opts = options(root, scope)

    on_exit(fn ->
      Store.dispose_scope(scope)

      wait(fn ->
        refute Enum.any?(:sys.get_state(Store).exports, fn {{owner, _}, _} -> owner === scope end)
      end)
    end)

    %{root: root, opts: opts}
  end

  test "a successful copy publishes exact bytes with response-aware path and public manifest",
       c do
    body = <<0, 255, 13, 10, 239, 187, 191>>
    opts = stage(c.opts, "/misleading.html", "image/png", body, :copy)
    closed = close(opts)
    assert Runner.finalize(opts, closed) == {:ok, :committed}

    wait(fn ->
      assert {:ok, %{state: :ready, ready?: true, running?: false}} =
               Crawler.Export.Client.status(opts)
    end)

    manifest = manifest(c)
    [artifact] = manifest["resources"]
    assert Path.extname(artifact["path"]) == ".png"
    assert File.read!(Path.join([c.root, "archive", artifact["path"]])) == body
    assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
    assert Enum.sort(File.ls!(c.root)) == [".crawler-fs-claims", "archive"]
    assert Crawler.FilesystemHelpers.staging(c.root) == []
    assert_no_run_grants(opts)
  end

  test "a real parsed rewrite preserves bytes and BOM and keeps an absent target safely online",
       c do
    opts = stage(c.opts, "/document", "text/html", @html, :rewrite)
    assert Runner.finalize(opts, close(opts)) == {:ok, :committed}
    [artifact] = manifest(c)["resources"]
    assert artifact["content_type"] == "text/html"
    assert Path.extname(artifact["path"]) == ".html"
    expected = <<239, 187, 191>> <> String.replace(@html, "user:secret@", "")
    assert File.read!(Path.join([c.root, "archive", artifact["path"]])) == expected
    refute File.read!(Path.join([c.root, "archive", "manifest.json"])) =~ "secret"
    assert_no_run_grants(opts)
  end

  test "a manifest ceiling larger than the arena does not reserve the full ceiling", c do
    opts =
      c.opts
      |> Map.merge(%{
        max_body: 65_536,
        max_analysis_bytes: 4_194_304,
        max_manifest_bytes: 16_777_216
      })
      |> stage("/copy", "image/png", "png", :copy)

    closed = close(opts)
    assert Runner.finalize(opts, closed) == {:ok, :committed}

    wait(fn ->
      assert {:ok, %{state: :ready}} = Crawler.Export.Client.status(opts)
    end)

    [artifact] = manifest(c)["resources"]
    assert File.read!(Path.join([c.root, "archive", artifact["path"]])) == "png"
    assert_no_run_grants(opts)
  end

  test "a rejected target is skipped and the archive has no invented artifact", c do
    opts = ended(c.opts, {:warn, :fixture_rejection})
    assert Runner.finalize(opts, close(opts)) == {:ok, :committed}
    assert manifest(c)["resources"] == []
    assert_no_run_grants(opts)
  end

  test "a run whose only target failed publishes no archive", c do
    opts = ended(c.opts, {:error, :fixture_failure})
    closed = close(opts)
    task = Task.async(fn -> Runner.finalize(opts, closed) end)
    assert Task.await(task, 10_000) == {:error, {:snapshot, :no_page}}
    refute File.exists?(Path.join(c.root, "archive"))
    assert_no_run_grants(opts)
  end

  test "a retired parked finalizer cannot run or publish", c do
    opts = stage(c.opts, "/copy", "image/png", "png", :copy)
    closed = close(opts)
    Store.dispose_scope(opts.scope)
    assert {:error, _} = Runner.finalize(opts, closed)
    refute File.exists?(Path.join(c.root, "archive"))
    assert_no_run_grants(opts)
  end

  test "the original manifest cap refuses finalization without publishing ready", c do
    # A cap that the staged page fits and its finalization does not.
    cap = staged_bytes(c) + 512

    opts =
      stage(%{c.opts | max_manifest_bytes: cap}, "/document", "text/html", @html, :rewrite)

    closed = close(opts)
    assert {:error, {:limit, limit}} = Runner.finalize(opts, closed)
    assert limit in [:max_manifest_bytes, :max_retained_bytes]
    refute File.exists?(Path.join(c.root, "archive"))
    assert {:ok, %{ready?: false}} = Crawler.Export.Client.status(opts)
    assert_no_run_grants(opts)
  end

  defp staged_bytes(c) do
    opts = options(c.root, make_ref())

    opts =
      stage(
        %{opts | save_to: opts.save_to <> "-probe"},
        "/document",
        "text/html",
        @html,
        :rewrite
      )

    close(opts)
    helper = :sys.get_state(Store).exports[{opts.scope, opts.generation}].helper
    Store.dispose_scope(opts.scope)
    helper.manifest.metadata_bytes + helper.descriptor_bytes
  end

  test "an archive output cap fails finalization without publishing ready", c do
    opts = stage(%{c.opts | max_file_bytes: 16}, "/copy", "image/png", "png", :copy)
    assert Runner.finalize(opts, close(opts)) == {:error, {:limit, :max_file_bytes}}
    refute File.exists?(Path.join(c.root, "archive"))
    assert {:ok, %{ready?: false}} = Crawler.Export.Client.status(opts)
    assert_no_run_grants(opts)
  end

  # Runs in a child VM from `Crawler.Export.IsolatedOwnerTest`.
  @doc false
  def seal_receipt_retirement_case(c) do
    c = Map.put(c, :opts, options(c.root, c.scope))
    opts = stage(c.opts, "/" <> String.duplicate("long", 256), "image/png", "png", :copy)
    closed = close(opts)
    parent = self()

    {executor, monitor} =
      spawn_monitor(fn ->
        deadline = Crawler.Deadline.after_ms(10_000)

        assert {:ok, _claim, :finalize, admitted} =
                 Crawler.Store.await_finalizer(closed.target_handle, deadline)

        assert {:ok, lease, _reserved} = Store.begin_execution(admitted, deadline, nil, [])
        Process.put(:crawler_execution_lease, lease)
        owned = Map.merge(admitted, %{execution_lease: lease, crawler_deadline: deadline})
        assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, closed.epoch)

        assert {:ok, :done} =
                 Crawler.Export.Client.prepare(owned, closed.epoch, closed.close_token, nil)

        hold_seal(owned, closed, filesystem.filesystem, parent)
        Store.end_execution(lease)
        Process.delete(:crawler_execution_lease)
      end)

    assert_receive {:seal_held, ^executor, filesystem, receipt, structural, complete}, 5000
    assert complete > structural
    run = {opts.scope, opts.generation}
    before = :sys.get_state(Store).exports[run]
    fs_monitor = Process.monitor(filesystem)
    assert {:ok, _} = Crawler.Export.Filesystem.abort(filesystem)
    assert_receive {:DOWN, ^fs_monitor, :process, ^filesystem, _}, 5000
    assert Process.alive?(executor)

    assert [{{:grant, ^receipt, ^executor}, _, _, _}] =
             :ets.lookup(Crawler.Store.Resources, {:grant, receipt, executor})

    send(executor, :verify_held_snapshot)
    assert_receive {:held_snapshot_verified, ^executor}, 5000
    assert Process.alive?(executor)
    Store.dispose_scope(opts.scope)
    assert_receive {:DOWN, ^monitor, :process, ^executor, :killed}, 5000
    assert_no_run_grants(opts)

    wait(fn ->
      state = :sys.get_state(Store)
      recovery = state.exports[run]
      assert recovery.retired?
      assert recovery.phase == :cleanup_failed
      assert recovery.filesystem == nil
      refute Enum.any?(state.executions, fn {_lease, row} -> row.opts.scope == opts.scope end)
      assert recovery.custody == %{}
    end)

    state = :sys.get_state(Store)
    recovery = state.exports[run]
    assert recovery.cleanup_failure == {:snapshot, :cleanup_failed}
    assert recovery.receipt == before.receipt
    assert recovery.reserved_bytes == before.reserved_bytes
    StoreInspection.assert_totals(state)
    refute Enum.any?(state.export_actors, fn {_pid, owner} -> owner == run end)
    refute Enum.any?(state.export_monitors, fn {_ref, {owner, _pid}} -> owner == run end)
    refute File.exists?(recovery.receipt.stage)
    refute File.exists?(recovery.receipt.claim)
    refute File.exists?(Path.join(c.root, "archive"))

    assert {:ok, %{state: :failed, reason: {:snapshot, :cleanup_failed}, ready?: false}} =
             Crawler.Export.Client.status(opts)

    :ok
  end

  for order <- [["a", "b"], ["b", "a"]] do
    test "cyclic pages and a bound failed target finalize in order #{Enum.join(order, " then ")}",
         c do
      with_cycle(c, unquote(order), 1_048_576, fn opts, base, failed ->
        closed = close(opts)
        assert Runner.finalize(opts, closed) == {:ok, :committed}

        wait(fn ->
          assert {:ok, %{state: :ready, ready?: true, running?: false}} =
                   Crawler.Export.Client.status(opts)
        end)

        public = manifest(c)
        assert public["format"] == 1
        assert length(public["resources"]) == 2
        assert length(public["references"]) == 4

        for {name, child} <- [{"a", "b"}, {"b", "a"}] do
          artifact = Enum.find(public["resources"], &(&1["url"] == base <> "/" <> name))
          other = Enum.find(public["resources"], &(&1["url"] == base <> "/" <> child))
          assert artifact["content_type"] == "text/html"
          assert Path.extname(artifact["path"]) == ".html"

          expected =
            <<239, 187, 191>> <>
              ~s|<meta charset="utf-8"><a href="./#{Path.basename(other["path"])}#part">other</a><a href="#{base}/failed#lost">failed</a>|

          assert File.read!(Path.join([c.root, "archive", artifact["path"]])) == expected
          references = Enum.filter(public["references"], &(&1["from"] == artifact["id"]))

          assert Enum.any?(
                   references,
                   &(&1["target"] == other["id"] and &1["outcome"] == "succeeded")
                 )

          assert Enum.any?(
                   references,
                   &(&1["target"] == nil and &1["outcome"] == "failed" and
                       &1["url"] == base <> "/failed")
                 )
        end

        assert StoreInspection.target_outcome(failed).status == :failed
        assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
        assert_no_run_grants(opts)
      end)
    end
  end

  test "a render that outgrows its sized workspace retries once under the full budget", c do
    # Resolving a link holds 512 bytes per byte of its fragment, which the
    # sized workspace does not foresee.
    fragment = String.duplicate("f", 1536)
    html = ~s|<meta charset="utf-8"><a href="https://example.test/away##{fragment}">away</a>|
    opts = stage(c.opts, "/document", "text/html", html, :rewrite)
    closed = close(opts)
    test = self()

    watch = fn
      nil, {:in, {:"$gen_call", {executor, _}, {:resources, _, ops, _}}}, _name ->
        with [{:reserve, :snapshot, _copy, helper}, {:reserve, :snapshot, bytes, helper} | _]
             when helper != executor <- ops,
             true <- Enum.any?(ops, &match?({:funding, _, ^helper}, &1)),
             do: send(test, {:render_reserved, bytes})

        nil

      nil, _event, _name ->
        nil
    end

    :ok = :sys.install(Store, {watch, nil})
    on_exit(fn -> :sys.remove(Store, watch) end)
    assert Runner.finalize(opts, closed) == {:ok, :committed}
    :ok = :sys.remove(Store, watch)

    assert_receive {:render_reserved, sized}
    assert_receive {:render_reserved, full}
    refute_receive {:render_reserved, _}, 0
    # The retry reserves the whole analysis budget above the unavailable lineage.
    assert sized * 10 < full
    assert full <= opts.max_analysis_bytes and full > div(opts.max_analysis_bytes, 2)

    [artifact] = manifest(c)["resources"]
    output = File.read!(Path.join([c.root, "archive", artifact["path"]]))
    assert output == <<239, 187, 191>> <> html
    assert_no_run_grants(opts)
  end

  test "two renders run at once, each with its own hold, and both release their credit", c do
    with_cycle(c, ["a", "b"], 1_048_576, fn opts, base, _failed ->
      closed = close(opts)
      watch = hold_renders(self())
      :ok = :sys.install(Store, {watch, nil})
      on_exit(fn -> :sys.remove(Store, watch) end)
      task = Task.async(fn -> Runner.finalize(opts, closed) end)

      # Each render helper is suspended before its workspace is reserved.
      first = suspend_render()
      # The first render cannot finish, so the second can only start beside it.
      second = suspend_render()
      :ok = :sys.remove(Store, watch)
      executor = held_executor(first)

      for helper <- [first, second] do
        assert {:status, :suspended} = Process.info(helper, :status)
        assert [_workspace, _slice] = receipts = held(helper)
        # The helper's hold is a second holder of the executor's receipt.
        assert Enum.all?(receipts, &(&1 in held(executor)))
      end

      assert held(first) -- held(second) == held(first)
      Enum.each([first, second], &:erlang.resume_process/1)

      assert Task.await(task, 10_000) == {:ok, :committed}
      wait(fn -> assert held(first) == [] and held(second) == [] end)
      refute Process.alive?(first) or Process.alive?(second)
      urls = Enum.map(manifest(c)["resources"], & &1["url"])
      assert Enum.sort(urls) == [base <> "/a", base <> "/b"]
      assert_no_run_grants(opts)
    end)
  end

  test "a killed render helper is caught as :render_exit, cancels siblings, and releases credit",
       c do
    with_cycle(c, ["a", "b"], 1_048_576, fn opts, _base, _failed ->
      closed = close(opts)
      watch = hold_renders(self())
      :ok = :sys.install(Store, {watch, nil})
      on_exit(fn -> :sys.remove(Store, watch) end)
      task = Task.async(fn -> Runner.finalize(opts, closed) end)

      first = suspend_render()
      second = suspend_render()
      :ok = :sys.remove(Store, watch)

      first_mon = Process.monitor(first)
      second_mon = Process.monitor(second)
      Process.exit(first, :kill)

      assert_receive {:DOWN, ^first_mon, :process, ^first, :killed}, 5000
      assert_receive {:DOWN, ^second_mon, :process, ^second, :killed}, 5000
      assert Task.await(task, 10_000) == {:error, :render_exit}

      wait(fn -> assert held(first) == [] and held(second) == [] end)
      refute File.exists?(Path.join(c.root, "archive"))
      assert_no_run_grants(opts)
    end)
  end

  test "killing the executor mid-render terminates active helpers and releases their credit", c do
    with_cycle(c, ["a", "b"], 1_048_576, fn opts, _base, _failed ->
      closed = close(opts)
      watch = hold_renders(self())
      :ok = :sys.install(Store, {watch, nil})
      on_exit(fn -> :sys.remove(Store, watch) end)
      {runner, runner_mon} = spawn_monitor(fn -> Runner.finalize(opts, closed) end)

      first = suspend_render()
      second = suspend_render()
      :ok = :sys.remove(Store, watch)
      executor = held_executor(first)

      assert [_workspace, _slice] = held(first)
      assert [_workspace, _slice] = held(second)

      first_mon = Process.monitor(first)
      second_mon = Process.monitor(second)
      exec_mon = Process.monitor(executor)

      Process.exit(executor, :kill)
      assert_receive {:DOWN, ^exec_mon, :process, ^executor, :killed}, 5000

      for helper <- [first, second] do
        try do
          :erlang.resume_process(helper)
        rescue
          ArgumentError -> :ok
        end
      end

      assert_receive {:DOWN, ^first_mon, :process, ^first, :killed}, 5000
      assert_receive {:DOWN, ^second_mon, :process, ^second, :killed}, 5000
      assert_receive {:DOWN, ^runner_mon, :process, ^runner, :killed}, 5000

      wait(fn -> assert held(first) == [] and held(second) == [] end)
      refute File.exists?(Path.join(c.root, "archive"))
      assert_no_run_grants(opts)
    end)
  end

  test "a copy whose custody does not fit beside a render in flight waits for that render", c do
    c = stage_rewrite_before_copy(c, 8)
    opts = c.opts
    targets = export_targets(opts)
    closed = close(opts)
    watch(hold_renders(self()))
    watch(watch_writes(self()))
    task = Task.async(fn -> Runner.finalize(opts, closed) end)

    assert_receive {:render_held, helper, executor, ref, store}, 5000
    true = :erlang.suspend_process(helper)
    flush_writes()

    # The copy's own reservation of about 1.3 KB fits, but no custody beside it.
    queue_room(store, executor, 1_700, fn -> send(store, {ref, :suspended}) end)
    assert_receive {:write_sent, ^executor, path}, 5000
    assert Path.extname(path) == ".png"
    true = :erlang.resume_process(helper)

    assert Task.await(task, 10_000) == {:ok, :committed}
    assert_received {:write_sent, ^executor, ^path}
    assert length(manifest(c)["resources"]) == length(targets)
    assert_no_run_grants(opts)
  end

  for pressure <- [:first, :both] do
    test "a finished render whose write does not fit is staged later (#{pressure})", c do
      with_cycle(c, ["a", "b"], 1_048_576, fn opts, base, _failed ->
        closed = close(opts)
        renders = watch(hold_renders(self()))
        task = Task.async(fn -> Runner.finalize(opts, closed) end)
        first = suspend_render()
        second = suspend_render()
        :ok = :sys.remove(Store, renders)
        executor = held_executor(first)
        watch(watch_writes(self()))
        watch(hold_requests(self()))

        # The first output has no room for its custody once it is narrowed.
        true = :erlang.resume_process(first)
        assert_receive {:request_held, :commit, ^executor, ref, store}, 5000
        queue_room(store, executor, 1_000, fn -> send(store, {ref, :continue}) end)
        assert_receive {:write_sent, ^executor, path}, 5000
        true = :erlang.resume_process(second)
        assert_receive {:request_held, :commit, ^executor, ref, store}, 5000

        case unquote(pressure) do
          # The second render's credit is enough for the first output.
          :first ->
            send(store, {ref, :continue})

          # It is not, so the second output is given up and rendered again.
          :both ->
            queue_room(store, executor, 1_000, fn -> send(store, {ref, :continue}) end)
            assert_receive {:request_held, :written, ^executor, ref, store}, 5000
            queue_room(store, executor, 4_194_304, fn -> send(store, {ref, :continue}) end)
            assert_receive {:request_held, :commit, ^executor, ref, store}, 5000
            send(store, {ref, :continue})
        end

        continue_requests(task)
        assert Task.await(task, 10_000) == {:ok, :committed}
        assert_received {:write_sent, ^executor, ^path}

        public = manifest(c)

        assert Enum.sort(Enum.map(public["resources"], & &1["url"])) == [
                 base <> "/a",
                 base <> "/b"
               ]

        for %{"path" => path} <- public["resources"] do
          assert File.read!(Path.join([c.root, "archive", path])) =~ "#part"
        end

        assert_no_run_grants(opts)
      end)
    end
  end

  # The write that is in the filesystem's custody finishes while the other
  # finished render holds credit that only this executor can release. No credit
  # is left to confirm the write with.
  for cap <- [:global, :run] do
    test "a finished write is confirmed while other finished renders hold the #{cap} credit", c do
      with_cycle(c, ["a", "b"], 1_048_576, fn opts, _base, _failed ->
        closed = close(opts)
        renders = watch(hold_renders(self()))
        task = Task.async(fn -> Runner.finalize(opts, closed) end)
        first = suspend_render()
        second = suspend_render()
        :ok = :sys.remove(Store, renders)
        executor = held_executor(first)
        run = {opts.scope, opts.generation}
        filesystem = :sys.get_state(Store).exports[run].filesystem
        hook = hold_archive_write(filesystem)
        watch(hold_requests(self()))

        true = :erlang.resume_process(first)
        assert_receive {:request_held, :commit, ^executor, ref, store}, 5000
        send(store, {ref, :continue})
        assert_receive {:archive_write_held, ^hook}, 5000

        # The second render ends; its result waits in the executor's mailbox.
        monitor = Process.monitor(second)
        true = :erlang.resume_process(second)
        assert_receive {:DOWN, ^monitor, :process, ^second, _}, 5000
        true = :erlang.suspend_process(executor)
        send(filesystem, {hook, :continue})
        wait(fn -> assert :sys.get_state(Store).exports[run].custody == %{} end)
        limits = exhaust_credit(run, unquote(cap))
        true = :erlang.resume_process(executor)

        assert_receive {:request_held, :written, ^executor, ref, store}, 5000
        send(store, {ref, :continue})

        # The executor goes on to the second output, which releases credit.
        assert_receive {:request_held, :commit, ^executor, ref, store}, 5000
        restore_credit(store, run, limits, fn -> send(store, {ref, :continue}) end)
        continue_requests(task)
        assert Task.await(task, 10_000) == {:ok, :committed}
        assert length(manifest(c)["resources"]) == 2
        assert_no_run_grants(opts)
      end)
    end
  end

  # A filesystem debug hook that holds the first archive file it stages.
  defp hold_archive_write(filesystem) do
    test = self()
    hook = make_ref()

    hold = fn
      :armed, {:in, {:"$gen_call", _from, {:stage, _, :archive, _, _}}}, _name ->
        send(test, {:archive_write_held, hook})

        receive do
          {^hook, :continue} -> :held
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(filesystem, {hook, hold, :armed})
    hook
  end

  # Leaves no credit under one retained cap, and answers both caps.
  defp exhaust_credit(run, cap) do
    test = self()
    tag = make_ref()

    :sys.replace_state(Store, fn state ->
      ledger = Crawler.Store.ResourceManager.ledger(state)
      record = state.resources.runs[run]
      send(test, {tag, {state.resources.limit, record.limit}})

      case cap do
        :global ->
          put_in(state.resources.limit, ledger.used + ledger.budget.global)

        :run ->
          record = %{record | limit: record.used + ledger.budget.run.(run)}
          put_in(state.resources.runs, Map.put(state.resources.runs, run, record))
      end
    end)

    assert_receive {^tag, {global, _run} = limits}
    on_exit(fn -> :sys.replace_state(Store, &put_in(&1.resources.limit, global)) end)
    limits
  end

  defp restore_credit(store, run, {global, limit}, continue) do
    queue_change(
      store,
      fn state ->
        record = %{state.resources.runs[run] | limit: limit}
        state = put_in(state.resources.limit, global)
        put_in(state.resources.runs, Map.put(state.resources.runs, run, record))
      end,
      continue
    )
  end

  # A copy whose handle sorts after the rewrite's renders after it starts. The
  # order depends on where the Store runs, so each attempt draws new handles.
  defp stage_rewrite_before_copy(c, attempts) when attempts > 0 do
    root = Path.join(c.root, "attempt#{attempts}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    opts = root |> options(scope) |> Map.put(:workers, 2)
    stage(opts, "/document", "text/html", @html, :rewrite)
    [rewrite] = export_targets(opts)

    if Enum.any?(1..4, fn number ->
         stage(opts, "/copy#{number}", "image/png", "png", :copy)
         List.last(export_targets(opts)) != rewrite
       end),
       do: %{c | root: root, opts: opts},
       else: stage_rewrite_before_copy(c, attempts - 1)
  end

  defp export_targets(opts),
    do: Map.keys(:sys.get_state(Store).exports[{opts.scope, opts.generation}].helper.targets)

  defp watch(callback) do
    :ok = :sys.install(Store, {callback, nil})
    on_exit(fn -> :sys.remove(Store, callback) end)
    callback
  end

  defp watch_writes(test) do
    fn
      nil, {:in, {:"$gen_call", {executor, _}, request}}, _name ->
        case request do
          {:execution, _, {:export, _, {:write, _, _, plan, _, _}}} ->
            send(test, {:write_sent, executor, plan.path})

          _ ->
            nil
        end

        nil

      nil, _event, _name ->
        nil
    end
  end

  defp flush_writes do
    receive do
      {:write_sent, _executor, _path} -> flush_writes()
    after
      0 -> :ok
    end
  end

  # A Store debug hook that holds each narrowing of a finished render and each
  # confirmed write until the test continues it.
  defp hold_requests(test) do
    fn
      nil, {:in, {:"$gen_call", {executor, _}, request}}, _name ->
        case request do
          {:resources, _, [{:commit, _, _}], _} ->
            hold_request(test, :commit, executor)

          {:execution, _, {:export, _, {:written, _, _, _, {_, _}}}} ->
            hold_request(test, :written, executor)

          _ ->
            nil
        end

        nil

      nil, _event, _name ->
        nil
    end
  end

  defp hold_request(test, tag, executor) do
    ref = make_ref()
    send(test, {:request_held, tag, executor, ref, self()})

    receive do
      {^ref, :continue} -> :ok
    after
      5000 -> :ok
    end
  end

  defp continue_requests(task) do
    if Process.alive?(task.pid) do
      receive do
        {:request_held, _tag, _executor, ref, store} -> send(store, {ref, :continue})
      after
        20 -> :ok
      end

      continue_requests(task)
    end
  end

  # While the Store is held, queues a change that leaves `executor`'s arena
  # `room` bytes to grow once the held request is done, then continues it.
  defp queue_room(store, executor, room, continue) do
    queue_change(
      store,
      fn state ->
        %{arena: arena} = state.executions[state.execution_workers[executor]]
        record = state.resources.arenas[arena]
        record = %{record | cap: record.granted + room}
        put_in(state.resources.arenas, Map.put(state.resources.arenas, arena, record))
      end,
      continue
    )
  end

  # Queues a Store change while the Store is held, then continues it.
  defp queue_change(store, change, continue) do
    task = Task.async(fn -> :sys.replace_state(Store, change) end)

    wait(fn ->
      {:messages, messages} = Process.info(store, :messages)

      assert Enum.any?(messages, fn
               {:system, {pid, _}, _} -> pid == task.pid
               _ -> false
             end)
    end)

    continue.()
    Task.await(task)
  end

  test "a small body cap permits cyclic rendering with one command workspace", c do
    with_cycle(c, ["a", "b"], 4096, fn opts, base, failed ->
      assert opts.max_body == 4096
      assert opts.max_analysis_bytes == c.opts.max_analysis_bytes
      assert opts.max_manifest_bytes == c.opts.max_manifest_bytes
      closed = close(opts)
      assert Runner.finalize(opts, closed) == {:ok, :committed}

      wait(fn ->
        assert {:ok, %{state: :ready, ready?: true, running?: false}} =
                 Crawler.Export.Client.status(opts)
      end)

      assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
      assert StoreInspection.target_outcome(failed).status == :failed
      public = manifest(c)
      assert length(public["resources"]) == 2
      assert length(public["references"]) == 4

      for {name, child} <- [{"a", "b"}, {"b", "a"}] do
        artifact = Enum.find(public["resources"], &(&1["url"] == base <> "/" <> name))
        other = Enum.find(public["resources"], &(&1["url"] == base <> "/" <> child))

        expected =
          <<239, 187, 191>> <>
            ~s|<meta charset="utf-8"><a href="./#{Path.basename(other["path"])}#part">other</a><a href="#{base}/failed#lost">failed</a>|

        assert File.read!(Path.join([c.root, "archive", artifact["path"]])) == expected
      end

      assert_no_run_grants(opts)
    end)
  end

  defp options(root, scope) do
    %{
      scope: scope,
      save_to: Path.join(root, "archive"),
      respect_robots: false,
      max_body: 4096,
      max_analysis_bytes: 16_000_000,
      max_manifest_bytes: 1_048_576,
      attempt_timeout: 10_000,
      retries: 0
    }
    |> Options.assign_defaults()
    |> Store.bind_run()
  end

  defp with_cycle(c, order, body_cap, callback) do
    routes =
      Map.new([{"a", "b"}, {"b", "a"}], fn {name, child} ->
        body =
          ~s|<meta charset="utf-8"><a href="/#{child}#part">other</a><a href="/failed#lost">failed</a>|

        {"/" <> name, {"text/html", body}}
      end)

    {base, listener, server} = serve_routes(routes)
    parent = self()
    tag = make_ref()
    opts = c.opts |> Map.put(:url, base <> "/failed") |> Map.put(:max_body, body_cap)

    try do
      assert {:error, :fixture_failure} =
               Execution.run_job(opts, fn owned ->
                 send(parent, {tag, :failed, owned.target_handle})
                 {:error, :fixture_failure}
               end)

      assert_receive {^tag, :failed, failed}, 5000

      jobs = Enum.map(order, &admit_cycle_target(opts, &1, failed, tag))
      bind_cycle_targets(jobs)

      for {_, _, _, task} <- jobs, do: assert(Task.await(task, 10_000) == :ok)
      callback.(opts, base, failed)
    after
      stop_server(listener, server)
    end
  end

  defp admit_cycle_target(opts, name, failed, tag) do
    parent = self()

    task =
      Task.async(fn ->
        Execution.run_job(
          %{opts | url: String.replace_suffix(opts.url, "/failed", "/" <> name)},
          fn owned ->
            await_cycle_binding(owned, parent, tag, name, failed)
          end
        )
      end)

    assert_receive {^tag, :admitted, ^name, target, executor}, 5000
    {name, target, executor, task}
  end

  defp await_cycle_binding(owned, parent, tag, name, failed) do
    send(parent, {tag, :admitted, name, owned.target_handle, self()})

    receive do
      {:bind, child_name, child} ->
        produce_owned(owned, :rewrite, &cycle_target(&1, child_name, child, failed))
    after
      5000 -> flunk("fixture did not supply the actual admitted child")
    end
  end

  defp cycle_target(occurrence, child_name, child, failed) do
    cond do
      occurrence.value == "/" <> child_name <> "#part" -> child
      occurrence.value == "/failed#lost" -> failed
      true -> nil
    end
  end

  defp bind_cycle_targets(jobs) do
    for {name, _, executor, _} <- jobs do
      {child_name, child, _, _} = Enum.find(jobs, fn {other, _, _, _} -> other != name end)
      send(executor, {:bind, child_name, child})
    end
  end

  # A Store debug hook: when an executor reserves a workspace for a linked
  # render helper, the Store waits until the test has suspended that helper.
  defp hold_renders(test) do
    fn
      nil, {:in, {:"$gen_call", {executor, _}, {:resources, _, ops, _}}}, _name ->
        with [{:reserve, :snapshot, _, helper}, {:reserve, :snapshot, _, helper} | _]
             when helper != executor <- ops,
             true <- Enum.any?(ops, &match?({:funding, _, ^helper}, &1)) do
          ref = make_ref()
          send(test, {:render_held, helper, executor, ref, self()})

          receive do
            {^ref, :suspended} -> nil
          after
            5000 -> nil
          end
        else
          _ -> nil
        end

      nil, _event, _name ->
        nil
    end
  end

  defp suspend_render do
    assert_receive {:render_held, helper, executor, ref, store}, 5000
    true = :erlang.suspend_process(helper)
    Process.put({:render_executor, helper}, executor)
    send(store, {ref, :suspended})
    helper
  end

  defp held_executor(helper), do: Process.get({:render_executor, helper})

  defp held(holder),
    do:
      Crawler.Store.Resources
      |> :ets.match({{:grant, :"$1", holder}, :_, :_, :_})
      |> List.flatten()

  defp hold_seal(owned, closed, filesystem, parent) do
    assert {:ok, scratch} = Store.reserve_resource(owned, :scratch, 98_304)

    try do
      assert {:ok, payload, receipt} =
               Crawler.Export.Client.seal(owned, closed.epoch, closed.close_token)

      credit = %{retained: [], backing: [], overlap: receipt, unavailable: 0}
      assert {:ok, funding} = Store.resource_funding(owned, credit)
      assert {:ok, complete} = Retained.return_bytes(payload, nil, owned.max_retained_bytes)
      send(parent, {:seal_held, self(), filesystem, receipt, funding.overlap_capacity, complete})

      receive do
        :verify_held_snapshot ->
          assert map_size(payload.snapshot.artifacts) == 1
          assert map_size(payload.staged) == 1

          assert Enum.any?(elem(Process.info(self(), :binary), 1), fn {_, size, _} ->
                   size > 1000
                 end)

          send(parent, {:held_snapshot_verified, self()})

          receive do
            :release_held_snapshot -> :ok
          after
            5000 -> flunk("retirement did not end the actual finalizer")
          end
      after
        5000 -> flunk("retirement test did not release held snapshot")
      end

      Store.release_resource(receipt)
    after
      Store.release_resource(scratch)
    end
  end

  defp stage(opts, path, type, body, mode) do
    {url, listener, server} = serve(path, type, body)
    opts = Map.put(opts, :url, url)

    try do
      assert :ok =
               Execution.run_job(opts, fn owned ->
                 produce_owned(owned, mode, fn _ -> nil end)
               end)

      opts
    after
      stop_server(listener, server)
    end
  end

  defp produce_owned(owned, mode, resolver) do
    source = fetch_source(owned, mode)
    assert {:ok, export} = Crawler.Export.Client.context(owned)
    receipt = export.context_receipt

    try do
      assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)
      assert {:ok, overlap} = Store.reserve_resource(owned, :snapshot, 65_536)

      try do
        runtime = Runtime.new(owned, export.epoch, export.job, filesystem)
        produce_source(owned, export, runtime, source, mode, resolver, overlap)
      after
        Store.release_resource(overlap)
      end
    after
      Store.release_resource(receipt)
    end
  end

  defp fetch_source(owned, :copy) do
    assert {:ok, response} = Fetcher.control_request(owned)
    revision = Req.Response.get_private(response, :crawler_source_revision)
    response_receipt = Req.Response.get_private(response, :crawler_response_receipt)
    assert is_reference(revision)
    assert Authority.resource_current?(response_receipt, owned.execution_lease, self())

    %{
      body: response.body,
      source_revision: revision,
      opts: %{
        url: owned.url,
        content_type: hd(Req.Response.get_header(response, "content-type"))
      },
      credit: %{retained: [], backing: [response_receipt], unavailable: 0}
    }
  end

  defp fetch_source(owned, :rewrite) do
    assert %Crawler.Store.Page{} = page = Fetcher.fetch(Map.put(owned, :save_to, nil))
    assert page.analysis.limits.max_total_bytes == 16_000_000
    assert page.target_handle === owned.target_handle
    page
  end

  defp produce_source(owned, export, runtime, source, mode, resolver, overlap) do
    credit =
      Map.put(Map.take(source.credit, [:retained, :backing, :unavailable]), :overlap, overlap)

    assert {:ok, funding} = Store.resource_funding(owned, credit)

    assert {:ok, source_operation} =
             StageHelpers.stage_source(
               runtime,
               export.assignment.source_path,
               source.body,
               source.source_revision,
               :borrowed,
               funding
             )

    assert is_reference(source_operation)

    assert :ok =
             Crawler.Export.Client.source(
               owned,
               export.epoch,
               source_operation,
               source.opts.content_type,
               source.opts.url
             )

    if mode == :copy do
      descriptor = %{
        source_operation: source_operation,
        source_revision: source.source_revision,
        lexical_operation: nil,
        analysis_revision: nil,
        public_id: export.assignment.public_id,
        render_mode: :copy
      }

      assert {:ok, version} =
               Crawler.Export.Client.candidate(
                 owned,
                 export.epoch,
                 export.assignment.version,
                 descriptor,
                 %{}
               )

      bound = %{
        operation: source_operation,
        source_revision: source.source_revision,
        analysis_revision: nil,
        css_stamp: nil,
        edges_digest: Plan.edge_digest(%{})
      }

      assert :ok =
               Crawler.Export.Client.discovered(
                 owned,
                 export.epoch,
                 version,
                 %{},
                 bound,
                 %{},
                 Plan.empty_edge_digest()
               )

      :ok
    else
      produce_rewrite(owned, export, runtime, source, resolver, overlap, source_operation)
    end
  end

  defp produce_rewrite(owned, export, runtime, page, resolver, overlap, source_operation) do
    assert {:ok, workspace} = Store.reserve_resource(owned, :scratch, 98_304)
    result = binding_frame(owned, export, runtime, page, resolver, overlap, source_operation)
    Store.release_resource(workspace)
    result
  end

  defp binding_frame(owned, export, runtime, page, resolver, overlap, source_operation) do
    original = page.interpretation.collection
    assert {:ok, physical} = Retained.bytes({page.analysis, original}, owned.max_retained_bytes)
    binding_bytes = length(original.occurrences) * Budget.cost(:occurrence)
    capacity = max(physical, original.budget.retained - page.credit.unavailable) + binding_bytes
    assert {:ok, retained} = Store.reserve_resource(owned, :analysis, capacity)

    try do
      stage_bound(
        owned,
        export,
        runtime,
        page,
        resolver,
        overlap,
        source_operation,
        retained,
        capacity
      )
    after
      Store.release_resource(retained)
    end
  end

  defp stage_bound(
         owned,
         export,
         runtime,
         page,
         resolver,
         overlap,
         source_operation,
         retained,
         capacity
       ) do
    original = page.interpretation.collection
    assert {:ok, bound} = Analysis.bind(original, resolver)
    assert :ok = Store.commit_resource(retained, capacity)

    credit = %{
      retained: [retained],
      backing: page.credit.backing,
      overlap: overlap,
      unavailable: page.credit.unavailable
    }

    assert {:ok, funding} = Store.resource_funding(owned, credit)
    css = page.interpretation.css_revision
    assert {:ok, info, info_receipt} = Crawler.Export.Client.source_info(owned, export.epoch)
    Store.release_resource(info_receipt)

    assert {:ok, plan} =
             StageHelpers.plan_metadata(
               export.assignment.lexical_path,
               info.plan,
               page.analysis,
               original,
               bound,
               css,
               %{unavailable: page.credit.unavailable, root: :borrowed}
             )

    assert {:ok, plan, bytes, _budget} =
             StagedIO.encode(plan, page.analysis, original, bound, funding)

    assert {:ok, metadata_operation} = Runtime.stage_metadata(runtime, plan, bytes, funding)

    descriptor = %{
      source_operation: source_operation,
      source_revision: page.source_revision,
      lexical_operation: metadata_operation,
      analysis_revision: page.analysis.revision,
      public_id: export.assignment.public_id,
      render_mode: :rewrite
    }

    assert {:ok, version} =
             Crawler.Export.Client.candidate(
               owned,
               export.epoch,
               export.assignment.version,
               descriptor,
               %{}
             )

    {:ok, edges} = Crawler.Export.Manifest.edges(bound.occurrences, page.analysis.revision)

    frozen = %{
      operation: metadata_operation,
      source_revision: page.source_revision,
      analysis_revision: page.analysis.revision,
      css_stamp: css,
      edges_digest: Plan.edge_digest(edges)
    }

    assert :ok =
             Crawler.Export.Client.discovered(
               owned,
               export.epoch,
               version,
               %{},
               frozen,
               edges,
               Plan.edge_digest(edges)
             )

    :ok
  end

  defp ended(opts, result) do
    opts = Map.put(opts, :url, "http://127.0.0.1/failed")

    assert Execution.run_job(opts, fn _ -> result end) == result
    opts
  end

  defp close(opts, attempts \\ 2000)
  defp close(_opts, 0), do: flunk("export did not become quiescent")

  defp close(opts, attempts) do
    case ExportLifecycleHelpers.close_export(opts) do
      {:ok, closed} ->
        closed

      :busy ->
        receive do
        after
          2 -> close(opts, attempts - 1)
        end

      error ->
        flunk("close failed: #{inspect(error)}")
    end
  end

  defp manifest(c),
    do: Path.join([c.root, "archive", "manifest.json"]) |> File.read!() |> Jason.decode!()

  defp assert_no_run_grants(opts, attempts \\ 1000) do
    if attempts == 1000, do: Store.dispose_scope(opts.scope)

    grants =
      :ets.match_object(
        Crawler.Store.Resources,
        {{:grant, :_, :_}, :_, {opts.scope, opts.generation}, :_}
      )

    if grants != [] and attempts > 0 do
      receive do
      after
        2 -> assert_no_run_grants(opts, attempts - 1)
      end
    else
      assert grants == []
    end
  end

  defp serve(path, type, body) do
    {base, listener, server} = serve_routes(%{path => {type, body}})
    {base <> path, listener, server}
  end

  defp serve_routes(routes) do
    assert {:ok, listener} =
             :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    assert {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    server = spawn(fn -> serve_loop(listener, routes) end)
    {"http://127.0.0.1:#{port}", listener, server}
  end

  defp stop_server(listener, server) do
    :gen_tcp.close(listener)
    monitor = Process.monitor(server)
    assert_receive {:DOWN, ^monitor, :process, ^server, _}
  end

  defp serve_loop(listener, routes) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        request = read_headers(socket, "")
        [line | _] = String.split(request, "\r\n")
        ["GET", path, _] = String.split(line, " ")

        {status, type, body} =
          case routes[path] do
            {type, body} -> {"200 OK", type, body}
            nil -> {"404 Not Found", "text/plain", "not found"}
          end

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 ",
            status,
            "\r\nContent-Type: ",
            type,
            "\r\nContent-Length: ",
            Integer.to_string(byte_size(body)),
            "\r\nConnection: close\r\n\r\n",
            body
          ])

        :gen_tcp.close(socket)
        serve_loop(listener, routes)

      {:error, :closed} ->
        :ok
    end
  end

  defp read_headers(socket, bytes) do
    if String.contains?(bytes, "\r\n\r\n") do
      bytes
    else
      {:ok, next} = :gen_tcp.recv(socket, 0, 5000)
      read_headers(socket, bytes <> next)
    end
  end
end

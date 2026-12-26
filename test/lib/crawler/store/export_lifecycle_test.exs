defmodule Crawler.Store.ExportLifecycleTest do
  use ExUnit.Case, async: false

  import Crawler.TestHelpers, only: [wait: 1]

  import Crawler.ExportLifecycleHelpers

  import Crawler.FilesystemHelpers

  alias Crawler.Execution
  alias Crawler.Export.Filesystem
  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.Store.ExportRun
  alias Crawler.StoreInspection

  setup :lifecycle_fixture

  test "close parks one canonical finalizer and refuses late admission without revoking its run",
       c do
    opts = rejected_target(c.opts)

    assert {:ok, %{state: :admitting, targets: 1, ready?: false}} =
             Crawler.Export.Client.status(opts)

    assert {:ok, %{state: :paused, running?: false}} = Crawler.Export.Client.status(opts, true)
    assert {:ok, closed} = close_export(opts)
    state = :sys.get_state(Store)
    target = state.scheduler.frontier.jobs[closed.target_handle]
    assert target.job.kind == :finalize
    assert target.status == {:waiting, :finalizer_driver}
    assert state.exports[{opts.scope, opts.generation}].helper.finalizer.id == target.job.id
    assert Authority.current?(opts.scope, opts.generation, opts.queue)
    refute Authority.export_writable?(opts.scope, opts.generation, opts.queue)

    assert {:error, :closed_export} =
             Store.admit_job(
               %{opts | url: "https://example.test/late"},
               nil,
               :sitemap,
               :reference
             )

    assert {:error, :closed_export} = close_export(opts)
    assert {:ok, %{state: :finalizing, ready?: false}} = Crawler.Export.Client.status(opts)
  end

  test "close waits for a live executor and no-source terminals reach the manifest before close",
       c do
    parent = self()

    task =
      Task.async(fn ->
        Execution.run_job(c.opts, fn opts ->
          send(parent, {:held, opts, self()})

          receive do
            :finish -> {:warn, :fixture_rejection}
          end
        end)
      end)

    assert_receive {:held, opts, executor}, 5000
    assert :busy = close_export(opts)
    assert Authority.export_writable?(opts.scope, opts.generation, opts.queue)
    send(executor, :finish)
    assert Task.await(task, 5000) == {:warn, :fixture_rejection}
    wait(fn -> assert(idle?(opts)) end)
    assert {:ok, closed} = close_export(opts)
    record = :sys.get_state(Store).exports[{opts.scope, opts.generation}]
    assert record.helper.manifest.targets[opts.target_handle].outcome == :rejected
    assert record.helper.manifest.responses == %{}
    assert closed.target_handle != opts.target_handle
  end

  test "rejected close leaves admission and bounded metadata unchanged", c do
    opts = rejected_target(Map.put(c.opts, :max_interpretations, 1))
    before = StoreInspection.scope_state(opts.scope)
    assert {:error, {:limit, :max_interpretations}} = close_export(opts)
    assert StoreInspection.scope_state(opts.scope) == before
    StoreInspection.assert_totals()
    assert Authority.export_writable?(opts.scope, opts.generation, opts.queue)
  end

  test "waiter capacity refusal keeps the same finalizer parked and retryable", c do
    opts = rejected_target(Map.put(c.opts, :max_pending, 1))
    assert {:ok, closed} = close_export(opts)
    other_scope = make_ref()
    on_exit(fn -> Store.dispose_scope(other_scope) end)
    other = %{Map.delete(c.opts, :save_to) | scope: other_scope}
    parent = self()

    holder =
      Task.async(fn ->
        Execution.run_job(other, fn owned ->
          send(parent, {:observed, owned, self()})

          receive do
            :finish -> {:warn, :fixture_rejection}
          end
        end)
      end)

    assert_receive {:observed, %{target_handle: observed, generation: generation}, executor}, 5000

    waiter =
      Task.async(fn ->
        Execution.run_job(Map.put(other, :generation, generation), fn _owned ->
          flunk("the waiter ran the job that it waits for")
        end)
      end)

    on_exit(fn ->
      for task <- [holder, waiter], Process.alive?(task.pid), do: Process.exit(task.pid, :kill)
    end)

    waiters = fn -> Map.values(:sys.get_state(Store).direct_waiters) end
    wait(fn -> assert [%{owner?: false}] = Enum.filter(waiters.(), &(&1.target == observed)) end)

    assert_capacity_refusal(closed.target_handle, {:limit, :max_pending})
    assert_unrelated_progress(c.opts)
    Task.shutdown(waiter, :brutal_kill)
    wait(fn -> refute Enum.any?(waiters.(), &(&1.target == observed)) end)
    send(executor, :finish)
    assert Task.await(holder, 5000) == {:warn, :fixture_rejection}
    assert {:ok, :committed} = finalize(opts, closed)
    assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
  end

  test "retained capacity refusal keeps the same finalizer parked and retryable", c do
    opts = rejected_target(c.opts)
    assert {:ok, closed} = close_export(opts)
    pressure_scope = make_ref()
    on_exit(fn -> Store.dispose_scope(pressure_scope) end)
    parent = self()
    pressure_opts = %{c.opts | scope: pressure_scope, save_to: nil, max_analysis_bytes: 8_388_608}

    pressure =
      Task.async(fn ->
        Execution.run_job(pressure_opts, fn owned ->
          # Arenas grow on demand, so the pressure takes the credit it holds.
          assert {:ok, receipt} = Store.reserve_resource(owned, :source, 4_190_208)
          assert :ok = Store.commit_resource(receipt, 4_190_208)
          send(parent, {:retained_pressure, self(), receipt})

          receive do
            :release_pressure ->
              Store.release_resource(receipt)
              :ok
          end
        end)
      end)

    on_exit(fn -> if Process.alive?(pressure.pid), do: Process.exit(pressure.pid, :kill) end)
    assert_receive {:retained_pressure, executor, receipt}, 5000
    assert :sys.get_state(Store).resources.receipts[receipt].actual == 4_190_208
    restore = tighten_store_cap(opts)
    on_exit(restore)
    assert retained_headroom(:sys.get_state(Store), opts) < 16_384

    assert_capacity_refusal(closed.target_handle, {:limit, :max_retained_bytes})
    send(executor, :release_pressure)
    assert Task.await(pressure, 5000) == :ok
    restore.()
    assert_unrelated_progress(c.opts)
    wait(fn -> assert(retained_headroom(:sys.get_state(Store), opts) >= 16_384) end)
    assert {:ok, :committed} = finalize(opts, closed)
    assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
  end

  test "the exact finalizer seals, stages a manifest and becomes ready only after cleanup", c do
    opts = rejected_target(c.opts)
    assert {:ok, closed} = close_export(opts)
    assert {:ok, :committed} = finalize(opts, closed)

    wait(fn ->
      assert(
        match?(
          {:ok, %{state: :ready, ready?: true, running?: false}},
          Crawler.Export.Client.status(opts)
        )
      )
    end)

    assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
    assert File.regular?(Path.join([c.root, "archive", "manifest.json"]))
    assert Enum.sort(File.ls!(c.root)) == [".crawler-fs-claims", "archive"]
    assert Crawler.FilesystemHelpers.staging(c.root) == []
    state = :sys.get_state(Store)
    assert state.exports[{opts.scope, opts.generation}].filesystem == nil
    assert filesystem_actors_for_run(state, {opts.scope, opts.generation}) == %{}
  end

  test "a promoted archive stays finalizing while its selected filesystem cleanup is held", c do
    opts = rejected_target(c.opts)
    assert {:ok, closed} = close_export(opts)
    parent = self()

    task =
      Task.async(fn ->
        finalize(opts, closed, fn filesystem, owned ->
          send(parent, {:cleanup_held, filesystem.filesystem, owned, self()})

          receive do
            :start_commit -> :ok
          end
        end)
      end)

    assert_receive {:cleanup_held, filesystem, owned, executor}, 5000
    assert :erlang.suspend_process(filesystem)
    send(executor, :start_commit)

    try do
      wait(fn ->
        assert(:sys.get_state(Store).exports[{opts.scope, opts.generation}].phase == :finishing)
      end)

      assert File.regular?(Path.join([c.root, "archive", "manifest.json"]))

      assert {:ok, %{state: :finalizing, ready?: false, running?: true}} =
               Crawler.Export.Client.status(opts)

      assert Task.await(task, 5000) == {:ok, :committed}
      assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
      wait(fn -> assert(not Authority.execution_current?(owned.execution_lease)) end)
      assert Crawler.running?(opts)
      sibling = make_ref()
      assert :ok = Execution.run_job(%{c.opts | scope: sibling, save_to: nil}, fn _ -> :ok end)
      Store.dispose_scope(sibling)
    after
      if Process.alive?(filesystem), do: :erlang.resume_process(filesystem)
    end

    wait(fn ->
      assert(match?({:ok, %{state: :ready, ready?: true}}, Crawler.Export.Client.status(opts)))
    end)

    assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
  end

  # Runs in a child VM from `Crawler.Export.IsolatedOwnerTest`.
  @doc false
  def unproved_cleanup_case(c) do
    c = Map.put(c, :opts, lifecycle_options(c.root, c.scope))
    opts = rejected_target(c.opts)
    assert {:ok, closed} = close_export(opts)
    parent = self()

    task =
      Task.async(fn ->
        finalize(opts, closed, fn filesystem, _owned ->
          send(parent, {:failed_cleanup_held, filesystem.filesystem, self()})

          receive do
            :start_commit -> :ok
          end
        end)
      end)

    assert_receive {:failed_cleanup_held, filesystem, executor}, 5000
    assert :erlang.suspend_process(filesystem)
    send(executor, :start_commit)

    try do
      assert Task.await(task, 5000) == {:ok, :committed}
      assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
      key = {opts.scope, opts.generation}
      record = :sys.get_state(Store).exports[key]
      assert record.phase == :finishing
      assert record.terminal.pid == filesystem
      assert record.terminal.operation == :finish
      assert {:ok, %{state: :finalizing, ready?: false}} = Crawler.Export.Client.status(opts)
      manifest_path = Path.join([c.root, "archive", "manifest.json"])
      manifest = File.read!(manifest_path)
      monitor = Process.monitor(filesystem)
      Process.exit(filesystem, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^filesystem, :killed}, 5000

      wait(fn ->
        assert(
          match?(
            {:ok, %{state: :failed, reason: {:snapshot, :cleanup_failed}, ready?: false}},
            Crawler.Export.Client.status(opts)
          )
        )
      end)

      failed = :sys.get_state(Store)
      recovery = failed.exports[key]
      assert recovery.phase == :cleanup_failed
      assert recovery.failure == nil
      assert recovery.helper.manifest.state == :ready
      assert recovery.helper.finalizer_outcome.status == :succeeded
      assert recovery.filesystem == nil
      assert recovery.terminal.down?
      assert recovery.terminal.result == {:error, :cleanup_failed}
      assert recovery.receipt == record.receipt
      assert recovery.reserved_bytes == record.reserved_bytes
      assert {:ok, _} = Crawler.Store.Retained.bytes(recovery.receipt, recovery.reserved_bytes)
      assert File.dir?(recovery.receipt.stage)
      assert File.dir?(recovery.receipt.claim)
      assert filesystem_actors_for_run(failed, key) == %{}
      refute Enum.any?(failed.export_monitors, fn {_ref, actor} -> actor == {key, filesystem} end)
      assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
      assert File.read!(manifest_path) == manifest
      refute Crawler.running?(opts)
      assert :ok = Store.dispose_scope(opts.scope, opts.generation)
      disposed = :sys.get_state(Store)
      assert disposed.exports[key].receipt == record.receipt
      assert disposed.exports[key].reserved_bytes == record.reserved_bytes
      assert disposed.export_bytes >= record.reserved_bytes

      assert {:ok, %{state: :failed, reason: {:snapshot, :cleanup_failed}}} =
               Crawler.Export.Client.status(opts)

      assert File.dir?(record.receipt.stage)
      assert File.dir?(record.receipt.claim)
      assert File.read!(manifest_path) == manifest
    after
      if Process.info(filesystem, :status) == {:status, :suspended},
        do: :erlang.resume_process(filesystem)
    end

    :ok
  end

  test "successful terminal cleanup retains custody until the actual filesystem DOWN is processed",
       c do
    opts = rejected_target(c.opts)
    assert {:ok, closed} = close_export(opts)
    parent = self()

    task =
      Task.async(fn ->
        finalize(opts, closed, fn filesystem, _owned ->
          send(parent, {:terminal_held, filesystem.filesystem, self()})

          receive do
            :start_commit -> :ok
          end
        end)
      end)

    assert_receive {:terminal_held, filesystem, executor}, 5000
    assert :erlang.suspend_process(filesystem)
    send(executor, :start_commit)
    owner = Process.whereis(Store)

    try do
      assert Task.await(task, 5000) == {:ok, :committed}
      key = {opts.scope, opts.generation}
      before = :sys.get_state(Store)
      record = before.exports[key]
      nonce = record.terminal.nonce

      assert record.terminal == %{
               pid: filesystem,
               nonce: nonce,
               operation: :finish,
               result: nil,
               down?: false
             }

      assert :ok = :sys.suspend(owner)
      assert :erlang.resume_process(filesystem)
      wait(fn -> assert(not Process.alive?(filesystem)) end)

      wait(fn ->
        {:messages, messages} = Process.info(owner, :messages)

        assert(
          {:crawler_filesystem_terminal, filesystem, nonce, :finish, {:ok, :promoted}} in messages
        )
      end)

      after_result = apply_queued_terminal_result(owner, filesystem, nonce)

      held = after_result.exports[key]
      assert held.phase == :finishing
      assert held.filesystem == filesystem
      assert held.terminal.result == {:ok, :promoted}
      refute held.terminal.down?
      assert held.receipt == record.receipt
      # The manifest charge grows on demand; the retired record keeps all of it.
      assert held.reserved_bytes >= record.reserved_bytes
      assert after_result.export_actors[filesystem] == key
      assert after_result.export_monitors == before.export_monitors

      assert {:ok, %{state: :finalizing, ready?: false}} =
               ExportRun.status(after_result, opts, false)

      assert :ok = :sys.resume(owner)

      wait(fn ->
        assert(match?({:ok, %{state: :ready, ready?: true}}, Crawler.Export.Client.status(opts)))
      end)

      complete = :sys.get_state(Store)
      assert complete.exports[key].terminal.down?
      assert complete.exports[key].terminal.result == {:ok, :promoted}
      assert filesystem_actors_for_run(complete, key) == %{}
      refute File.exists?(record.receipt.stage)
      assert File.dir?(record.receipt.claim)
      assert File.regular?(Path.join([c.root, "archive", "manifest.json"]))
      assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
    after
      :sys.resume(owner)

      if Process.info(filesystem, :status) == {:status, :suspended},
        do: :erlang.resume_process(filesystem)
    end
  end

  test "retirement cleans its selected filesystem and releases the aborted destination claim",
       c do
    {opts, filesystem} = acquired_filesystem(c.opts)
    key = {opts.scope, opts.generation}
    before = :sys.get_state(Store)
    record = before.exports[key]
    assert File.dir?(record.receipt.stage)
    assert File.dir?(record.receipt.claim)
    assert :erlang.suspend_process(filesystem)
    monitor = Process.monitor(filesystem)

    try do
      assert :ok = Store.dispose_scope(opts.scope, opts.generation)
      retired = :sys.get_state(Store)
      assert retired.exports[key].retired?
      assert retired.exports[key].filesystem == filesystem
      assert retired.exports[key].terminal.operation == :abort
      assert retired.exports[key].terminal.result == nil
      refute retired.exports[key].terminal.down?
      assert retired.exports[key].reserved_bytes == record.reserved_bytes
      assert retired.export_actors[filesystem] == key
      assert :erlang.resume_process(filesystem)
      assert_receive {:DOWN, ^monitor, :process, ^filesystem, :normal}, 5000
      wait(fn -> assert(not Map.has_key?(:sys.get_state(Store).exports, key)) end)
      StoreInspection.assert_totals()
      refute File.exists?(record.receipt.stage)
      refute File.exists?(record.receipt.claim)
      refute File.exists?(Path.join(c.root, "archive"))
      assert {:ok, replacement, replacement_receipt} = acquire(c.root, "archive")
      assert {:ok, :aborted} = Filesystem.abort(replacement)
      refute File.exists?(replacement_receipt.claim)
    after
      if Process.info(filesystem, :status) == {:status, :suspended},
        do: :erlang.resume_process(filesystem)
    end
  end

  # Runs in a child VM from `Crawler.Export.IsolatedOwnerTest`.
  @doc false
  def killed_retiring_filesystem_case(c) do
    c = Map.put(c, :opts, lifecycle_options(c.root, c.scope))
    {opts, filesystem} = acquired_filesystem(c.opts)
    key = {opts.scope, opts.generation}
    record = :sys.get_state(Store).exports[key]
    assert :erlang.suspend_process(filesystem)
    assert :ok = Store.dispose_scope(opts.scope, opts.generation)
    monitor = Process.monitor(filesystem)
    Process.exit(filesystem, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^filesystem, :killed}, 5000

    wait(fn ->
      assert(
        match?(
          {:ok, %{state: :failed, reason: {:snapshot, :cleanup_failed}}},
          Crawler.Export.Client.status(opts)
        )
      )
    end)

    retained = :sys.get_state(Store)
    recovery = retained.exports[key]
    assert recovery.retired?
    assert recovery.phase == :cleanup_failed
    assert recovery.terminal.operation == :abort
    assert recovery.terminal.down?
    assert recovery.terminal.result == {:error, :cleanup_failed}
    assert recovery.filesystem == nil
    assert recovery.receipt == record.receipt
    assert recovery.reserved_bytes == record.reserved_bytes
    assert retained.export_bytes >= record.reserved_bytes
    assert filesystem_actors_for_run(retained, key) == %{}
    refute Enum.any?(retained.export_monitors, fn {_ref, actor} -> actor == {key, filesystem} end)
    assert File.dir?(record.receipt.stage)
    assert File.dir?(record.receipt.claim)
    assert {:error, _} = acquire(c.root, "archive")
    assert {:error, :stale} = Store.dispose_scope(opts.scope, opts.generation)
    assert :sys.get_state(Store).exports[key] == recovery
    :ok
  end

  test "retirement retains the exact late acquisition receipt until actual cleanup", c do
    file_server = Process.whereis(:file_server_2)
    owner = Process.whereis(Store)
    assert :ok = :sys.suspend(file_server)

    task =
      Task.async(fn ->
        Execution.run_job(c.opts, fn owned ->
          assert {:ok, export} = Crawler.Export.Client.context(owned)
          Crawler.Export.Client.filesystem(owned, export.epoch)
        end)
      end)

    try do
      wait(fn ->
        assert(
          Enum.any?(:sys.get_state(Store).exports, fn
            {{scope, _}, %{phase: :acquiring}} -> scope == c.scope
            _ -> false
          end)
        )
      end)

      [{key, record}] =
        Enum.filter(:sys.get_state(Store).exports, fn {{scope, _}, _} -> scope == c.scope end)

      filesystem = record.filesystem
      nonce = record.nonce
      assert :ok = Store.dispose_scope(c.scope)
      assert :ok = :sys.suspend(owner)
      assert :ok = :sys.resume(file_server)
      wait(fn -> assert(not Process.alive?(filesystem)) end)

      wait(fn ->
        {:messages, messages} = Process.info(owner, :messages)

        assert(
          Enum.any?(
            messages,
            &match?({:crawler_filesystem_acquired, ^nonce, ^filesystem, {:ok, _}}, &1)
          )
        )
      end)

      after_acquisition = apply_queued_acquisition(owner, filesystem, nonce)

      held = after_acquisition.exports[key]
      assert held.retired?
      assert held.receipt.root == c.root
      assert held.receipt.destination == "archive"
      assert held.filesystem == filesystem
      assert held.terminal.operation == :abort
      refute held.terminal.down?
      # The retired record keeps its charge except what only a settlement needs.
      assert record.settling_bytes > 0
      assert held.settling_bytes == 0
      assert held.reserved_bytes >= record.reserved_bytes - record.settling_bytes
      refute Authority.current?(c.scope, elem(key, 1), nil)
      assert :ok = :sys.resume(owner)
      assert Task.await(task, 5000) == {:warn, :stale}
      wait(fn -> assert(not Map.has_key?(:sys.get_state(Store).exports, key)) end)
      refute File.exists?(held.receipt.stage)
      refute File.exists?(held.receipt.claim)
    after
      :sys.resume(file_server)
      :sys.resume(owner)
    end
  end

  test "publication acknowledgment survives disposal of the returned executor before result delivery",
       c do
    opts = rejected_target(c.opts)
    assert {:ok, closed} = close_export(opts)
    parent = self()

    task =
      Task.async(fn ->
        result =
          finalize(opts, closed, fn filesystem, owned ->
            send(parent, {:returned_publication_prepared, filesystem.filesystem, owned, self()})

            receive do
              :start_commit -> :ok
            end
          end)

        {:messages, messages} = Process.info(self(), :messages)
        {result, messages}
      end)

    assert_receive {:returned_publication_prepared, filesystem, owned, executor}, 5000
    owner = Process.whereis(Store)
    hook = hold_returned_executor(owner, owned.execution_lease, executor, parent)
    assert :erlang.suspend_process(filesystem)
    monitor = Process.monitor(executor)

    other_close =
      {:crawler_export_published, owner, closed.target_handle, closed.epoch, make_ref()}

    send(task.pid, other_close)
    send(executor, :start_commit)

    try do
      assert_receive {:returned_executor_held, ^executor}, 5000

      wait(fn ->
        assert(
          match?(
            %{status: :returned},
            :sys.get_state(Store).executions[owned.execution_lease]
          )
        )
      end)

      assert Process.info(executor, :status) == {:status, :suspended}
      assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
      manifest_path = Path.join([c.root, "archive", "manifest.json"])
      manifest = File.read!(manifest_path)

      publication =
        {:crawler_export_published, owner, closed.target_handle, closed.epoch, closed.close_token}

      assert {:messages, messages} = Process.info(task.pid, :messages)
      assert publication in messages
      assert :ok = Store.dispose_scope(opts.scope, opts.generation)
      assert_receive {:DOWN, ^monitor, :process, ^executor, :killed}, 5000
      assert {{:ok, :committed}, remaining} = Task.await(task, 5000)
      assert other_close in remaining
      refute publication in remaining
      assert File.read!(manifest_path) == manifest
      refute Authority.execution_current?(owned.execution_lease)
      assert :erlang.resume_process(filesystem)
      key = {opts.scope, opts.generation}
      wait(fn -> assert(not Map.has_key?(:sys.get_state(Store).exports, key)) end)
      assert File.read!(manifest_path) == manifest
    after
      :sys.remove(owner, hook)

      if Process.info(filesystem, :status) == {:status, :suspended},
        do: :erlang.resume_process(filesystem)

      if Process.info(executor, :status) == {:status, :suspended},
        do: :erlang.resume_process(executor)
    end
  end

  for kind <- [:error, :throw, :exit] do
    test "finalizer #{kind} is preserved when no publication acknowledgment was accepted", c do
      opts = rejected_target(c.opts)
      assert {:ok, closed} = close_export(opts)
      kind = unquote(kind)

      execute = fn ->
        Execution.run_finalizer(Map.merge(opts, closed), fn _ ->
          case kind do
            :error -> raise ArgumentError, "unpublished finalizer"
            :throw -> throw(:unpublished_finalizer)
            :exit -> exit(:unpublished_finalizer)
          end
        end)
      end

      case kind do
        :error -> assert_raise ArgumentError, "unpublished finalizer", execute
        :throw -> assert catch_throw(execute.()) == :unpublished_finalizer
        :exit -> assert catch_exit(execute.()) == :unpublished_finalizer
      end

      refute File.exists?(Path.join(c.root, "archive"))
      assert StoreInspection.target_outcome(closed.target_handle).status == :failed
    end
  end

  for refusal <- [:missing_root, :destination_exists] do
    test "#{refusal} acquisition releases unclaimed owner credit only after actual DOWN", c do
      refusal = unquote(refusal)
      opts = preclaim_options(c, refusal)
      owner = Process.whereis(Store)
      observer = self()
      {hook, suspender} = install_activation_suspend(owner, observer)
      task = Task.async(fn -> request_filesystem(opts, observer) end)

      try do
        assert_receive {:acquisition_owned, owned}, 5000
        assert_receive {:filesystem_suspended, filesystem}, 5000
        key = {owned.scope, owned.generation}
        wait(fn -> assert(:sys.get_state(Store).exports[key].phase == :acquiring) end)
        before = :sys.get_state(Store)
        record = before.exports[key]
        assert record.filesystem == filesystem
        monitor = Process.monitor(filesystem)
        assert record.receipt == nil
        assert Process.alive?(filesystem)
        resume_activation_suspend(suspender)
        assert {:error, _} = Task.await(task, 5000)
        assert_receive {:DOWN, ^monitor, :process, ^filesystem, :normal}, 5000
        wait(fn -> assert(:sys.get_state(Store).exports[key].filesystem == nil) end)
        failed = :sys.get_state(Store).exports[key]
        assert failed.phase == :failed
        refute is_nil(failed.failure)
        assert failed.cleanup_failure == nil
        assert failed.receipt == nil
        assert :ok = Store.dispose_scope(owned.scope, owned.generation)
        wait(fn -> assert(not Map.has_key?(:sys.get_state(Store).exports, key)) end)
        after_dispose = :sys.get_state(Store)
        StoreInspection.assert_totals(after_dispose)
        assert filesystem_actors_for_run(after_dispose, key) == %{}

        refute Enum.any?(after_dispose.export_monitors, fn {_ref, actor} ->
                 actor == {key, filesystem}
               end)

        refute File.exists?(Path.join(Path.dirname(opts.save_to), ".crawler-fs-claims"))

        if refusal == :destination_exists,
          do: assert(File.read!(Path.join(opts.save_to, "keep")) == "existing destination")
      after
        stop_activation_suspend(owner, hook, suspender)
      end
    end
  end

  test "retirement before an unclaimed acknowledgment retains custody until actual DOWN", c do
    opts = preclaim_options(c, :missing_root)
    owner = Process.whereis(Store)
    observer = self()
    {hook, suspender} = install_activation_suspend(owner, observer)
    task = Task.async(fn -> request_filesystem(opts, observer) end)

    try do
      assert_receive {:acquisition_owned, owned}, 5000
      assert_receive {:filesystem_suspended, filesystem}, 5000
      key = {owned.scope, owned.generation}
      wait(fn -> assert(:sys.get_state(Store).exports[key].phase == :acquiring) end)
      before = :sys.get_state(Store)
      record = before.exports[key]
      assert record.filesystem == filesystem
      nonce = record.nonce
      monitor = Process.monitor(filesystem)
      assert :ok = Store.dispose_scope(owned.scope, owned.generation)
      assert :sys.get_state(Store).exports[key].terminal.operation == :abort
      assert :ok = :sys.suspend(owner)
      resume_activation_suspend(suspender)
      wait(fn -> assert(not Process.alive?(filesystem)) end)

      wait(fn ->
        {:messages, messages} = Process.info(owner, :messages)

        assert(
          Enum.any?(
            messages,
            &match?(
              {:crawler_filesystem_acquired, ^nonce, ^filesystem, {:error, _}},
              &1
            )
          )
        )
      end)

      after_ack = apply_queued_unclaimed(owner, filesystem, nonce)
      held = after_ack.exports[key]
      assert held.retired?
      assert held.phase == :unacquired
      assert held.cleanup_failure == nil
      assert held.receipt == nil
      assert held.filesystem == filesystem
      # The retired record keeps its charge except what only a settlement needs.
      assert record.settling_bytes > 0
      assert held.settling_bytes == 0
      assert held.reserved_bytes >= record.reserved_bytes - record.settling_bytes

      StoreInspection.assert_totals(after_ack)
      assert after_ack.export_actors[filesystem] == key

      assert Enum.any?(after_ack.export_monitors, fn {_ref, actor} ->
               actor == {key, filesystem}
             end)

      assert :ok = :sys.resume(owner)
      assert_receive {:DOWN, ^monitor, :process, ^filesystem, :normal}, 5000
      assert Task.await(task, 5000) == {:warn, :stale}
      wait(fn -> assert(not Map.has_key?(:sys.get_state(Store).exports, key)) end)
      StoreInspection.assert_totals()
      refute File.exists?(Path.dirname(opts.save_to))
    after
      :sys.resume(owner)
      stop_activation_suspend(owner, hook, suspender)
    end
  end

  test "a retired parked finalizer cannot acquire execution or reopen writers", c do
    opts = rejected_target(c.opts)
    assert {:ok, closed} = close_export(opts)
    Store.dispose_scope(c.scope)

    assert {:error, _} =
             Execution.run_finalizer(Map.merge(opts, closed), fn _ ->
               flunk("stale finalizer ran")
             end)

    assert {:error, :stale} = Crawler.Export.Client.status(opts)
    refute File.exists?(Path.join(c.root, "archive"))
  end

  # The Store drops the record of the write when the filesystem has ended, so the
  # filesystem is held until the record is read.
  @failed {:failed, {:snapshot, :export_io_failed}}
  for {ending, status} <- [
        return: @failed,
        killed: @failed,
        deadline: {:limited, {:deadline, :attempt}}
      ] do
    test "a reserved write with no filesystem completion fails visibly on #{ending}", c do
      parent = self()
      ending = unquote(ending)
      {state, reason} = unquote(Macro.escape(status))

      execute = fn ->
        Execution.run_job(c.opts, fn owned ->
          assert {:ok, export} = Crawler.Export.Client.context(owned)

          assert {:ok, %{filesystem: filesystem}} =
                   Crawler.Export.Client.filesystem(owned, export.epoch)

          :ok = :sys.suspend(filesystem)

          assert {:ok, plan} =
                   Crawler.Export.StagedIO.plan_source(
                     "sources/abandoned",
                     "x",
                     make_ref(),
                     :borrowed
                   )

          operation = make_ref()

          assert :ok =
                   Crawler.Export.Client.write(
                     owned,
                     export.epoch,
                     operation,
                     plan,
                     write_credit(owned),
                     nil
                   )

          send(parent, {:reserved_write, owned, export.epoch, operation, filesystem})

          case ending do
            :return ->
              :ok

            :killed ->
              Process.exit(self(), :kill)

            :deadline ->
              lease = owned.execution_lease
              past = %{owned.crawler_deadline | at: System.monotonic_time(:millisecond)}
              :sys.replace_state(Store, &put_in(&1.executions[lease].deadline, past))
              :ok
          end
        end)
      end

      if ending == :killed,
        do: assert(catch_exit(execute.()) == :killed),
        else: assert(execute.() == :ok)

      assert_receive {:reserved_write, owned, epoch, operation, filesystem}
      on_exit(fn -> if Process.alive?(filesystem), do: Process.exit(filesystem, :kill) end)
      opts = Map.drop(owned, [:execution_lease, :scheduler_claim, :crawler_deadline])

      wait(fn ->
        assert(
          match?(
            {:ok, %{state: ^state, reason: ^reason}},
            Crawler.Export.Client.status(opts)
          )
        )
      end)

      assert {:error, ^reason} = close_export(opts)
      refute Authority.export_writable?(opts.scope, opts.generation, opts.queue)
      record = :sys.get_state(Store).exports[{opts.scope, opts.generation}]
      assert record.epoch === epoch
      assert record.helper.pending[operation]
      assert Map.keys(record.custody) == [operation]
      :ok = :sys.resume(filesystem)

      wait(fn ->
        ended = :sys.get_state(Store).exports[{opts.scope, opts.generation}]
        assert ended.filesystem == nil
        assert ended.helper.pending == %{}
        assert ended.custody == %{}
      end)

      refute File.exists?(Path.join(c.root, "archive"))
    end
  end

  defp write_credit(owned) do
    {:ok, backing} = Store.reserve_resource(owned, :source, 1)
    :ok = Store.commit_resource(backing, 1)
    {:ok, overlap} = Store.reserve_resource(owned, :snapshot, 0)
    %{retained: [], backing: [backing], overlap: overlap, unavailable: 0}
  end

  defp preclaim_options(c, :missing_root),
    do: %{c.opts | save_to: Path.join([c.root, "missing", "archive"])}

  defp preclaim_options(c, :destination_exists) do
    File.mkdir!(c.opts.save_to)
    File.write!(Path.join(c.opts.save_to, "keep"), "existing destination", [:exclusive])
    c.opts
  end

  defp request_filesystem(opts, observer) do
    Execution.run_job(opts, fn owned ->
      send(observer, {:acquisition_owned, owned})
      assert {:ok, export} = Crawler.Export.Client.context(owned)
      Crawler.Export.Client.filesystem(owned, export.epoch)
    end)
  end

  defp install_activation_suspend(owner, observer) do
    id = make_ref()

    suspender =
      spawn(fn ->
        receive do
          {:suspend, pid, reply_to} ->
            true = :erlang.suspend_process(pid)
            send(reply_to, {:suspended, id})
            send(observer, {:filesystem_suspended, pid})

            receive do
              :resume ->
                if Process.alive?(pid), do: :erlang.resume_process(pid)
            end

          :stop ->
            :ok
        end
      end)

    handler = fn
      false, {:in, {:activate_export_filesystem, _run, _nonce, pid}}, _proc ->
        send(suspender, {:suspend, pid, self()})

        receive do
          {:suspended, ^id} -> :ok
        end

        true

      done, _event, _proc ->
        done
    end

    :ok = :sys.install(owner, {id, handler, false})
    {id, suspender}
  end

  defp resume_activation_suspend(suspender) do
    send(suspender, :resume)
  end

  defp stop_activation_suspend(owner, id, suspender) do
    :sys.remove(owner, id)
    if Process.alive?(suspender), do: send(suspender, :resume)
    if Process.alive?(suspender), do: send(suspender, :stop)
  end

  defp assert_capacity_refusal(target, reason) do
    before = finalizer_wait_snapshot(target)
    assert before.target.status == {:waiting, :finalizer_driver}

    deadline = Crawler.Deadline.after_ms(30_000)
    assert {:error, ^reason} = Store.await_finalizer(target, deadline)
    assert Crawler.Deadline.check(deadline) == :ok
    assert finalizer_wait_snapshot(target) === before
    assert Process.alive?(Process.whereis(Store))
  end

  defp finalizer_wait_snapshot(target) do
    state = :sys.get_state(Store)

    %{
      target: state.scheduler.frontier.jobs[target],
      direct:
        Map.take(state, [
          :direct_waiters,
          :direct_targets,
          :direct_owners,
          :direct_runs,
          :direct_workers,
          :direct_monitors,
          :waiting_bytes
        ])
    }
  end

  # The pressure from another scope fills the Store-wide cap, which every run
  # shares, so this run's finalizer finds no direct-waiter room.
  # What other tests left is released first, so the room does not grow afterwards.
  defp tighten_store_cap(opts) do
    wait(fn -> assert Store.CreditWaits.quiet?(:sys.get_state(Store), :store) end)
    state = :sys.get_state(Store)
    options = Crawler.Store.ResourceManager.options(state, opts)
    original = state.resources.limit
    tight = state.resources.used + options.external_frontier_bytes + 4_096
    :sys.replace_state(Store, &put_in(&1.resources.limit, tight))
    fn -> :sys.replace_state(Store, &put_in(&1.resources.limit, original)) end
  end

  defp retained_headroom(state, opts) do
    options = Crawler.Store.ResourceManager.options(state, opts)

    min(options.max_retained_bytes, state.resources.limit) -
      state.resources.used - options.external_frontier_bytes
  end

  defp assert_unrelated_progress(opts) do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    assert :ok = Execution.run_job(%{opts | scope: scope, save_to: nil}, fn _ -> :ok end)
    assert Process.alive?(Process.whereis(Store))
  end

  defp apply_queued_unclaimed(owner, filesystem, nonce) do
    :sys.replace_state(owner, fn state ->
      receive do
        {:crawler_filesystem_acquired, ^nonce, ^filesystem, {:error, _} = result} ->
          ExportRun.acquired(state, nonce, filesystem, result)
      after
        0 -> flunk("the actual unclaimed acquisition result was not queued")
      end
    end)
  end

  defp apply_queued_terminal_result(owner, filesystem, nonce) do
    :sys.replace_state(owner, fn state ->
      receive do
        {:crawler_filesystem_terminal, ^filesystem, ^nonce, :finish, result} ->
          ExportRun.terminal_result(state, filesystem, nonce, :finish, result)
      after
        0 -> flunk("the actual terminal result was not queued")
      end
    end)
  end

  defp apply_queued_acquisition(owner, filesystem, nonce) do
    :sys.replace_state(owner, fn state ->
      receive do
        {:crawler_filesystem_acquired, ^nonce, ^filesystem, {:ok, receipt}} ->
          ExportRun.acquired(state, nonce, filesystem, {:ok, receipt})
      after
        0 -> flunk("the actual acquisition receipt was not queued")
      end
    end)
  end

  defp hold_returned_executor(owner, lease, executor, parent) do
    hook = make_ref()

    callback = fn
      :armed, {:in, {:"$gen_call", {^executor, _}, {:end_execution, ^lease}}}, _ ->
        :erlang.suspend_process(executor)
        send(parent, {:returned_executor_held, executor})
        :held

      state, _event, _name ->
        state
    end

    assert :ok = :sys.install(owner, {hook, callback, :armed})
    hook
  end

  defp acquired_filesystem(opts) do
    parent = self()

    assert Execution.run_job(opts, fn owned ->
             assert {:ok, export} = Crawler.Export.Client.context(owned)
             assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)
             send(parent, {:acquired_filesystem, owned, filesystem.filesystem})
             {:warn, :fixture_rejection}
           end) == {:warn, :fixture_rejection}

    assert_receive {:acquired_filesystem, owned, filesystem}, 5000
    wait(fn -> assert(idle?(owned)) end)
    {Map.drop(owned, [:execution_lease, :crawler_deadline, :scheduler_claim]), filesystem}
  end
end

defmodule Crawler.Export.RuntimeTest do
  # Sync because the tests compare the whole Store ledger across one request.
  use ExUnit.Case, async: false

  import Crawler.TestHelpers, only: [wait: 1, remove: 1]

  alias Crawler.Execution
  alias Crawler.Export.Client
  alias Crawler.Export.Filesystem
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Plan
  alias Crawler.Export.Runtime
  alias Crawler.Export.StagedIO
  alias Crawler.ExportLifecycleHelpers
  alias Crawler.Fetcher
  alias Crawler.StageHelpers
  alias Crawler.Store
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained
  alias Crawler.StoreInspection

  @body "export runtime fixture"

  setup do
    Crawler.TestHelpers.empty_store()

    root =
      Path.join(
        Crawler.TestHelpers.physical_tmp(),
        "runtime-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    scope = make_ref()

    on_exit(fn ->
      Store.dispose_scope(scope)

      wait(fn ->
        refute Enum.any?(:sys.get_state(Store).exports, fn {{owner, _}, _} -> owner === scope end)
      end)

      remove(root)
    end)

    %{root: root, scope: scope}
  end

  test "an execution stages in turn and has at most one pending write", c do
    with_runtime(c, fn runtime, export ->
      for path <- ["one.bin", "two.bin"] do
        assert {:ok, operation} = stage(runtime, path)
        assert record(runtime).custody == %{}
        assert record(runtime).helper.staged[operation].path == path
        assert File.read!(staged_file(runtime, path)) == @body
      end

      credit = credit(runtime)
      operation = make_ref()
      assert :ok = reserve(runtime, export, operation, "pending.bin", credit)
      before = record(runtime)

      assert {:error, :operation_pending} =
               reserve(runtime, export, make_ref(), "nested.bin", credit)

      assert {:error, :operation_pending} = stage(runtime, "nested.bin")
      assert record(runtime) == before
      refute File.exists?(staged_file(runtime, "nested.bin"))

      # The pending write is still the execution's own, and completes.
      assert :ok = complete(runtime, export, operation, "pending.bin")
      assert {:ok, _operation} = stage(runtime, "after.bin")
    end)
  end

  test "a fetch job cannot render, link, or prepare a managed publication", c do
    with_runtime(c, fn runtime, _export ->
      credit = credit(runtime)
      {:ok, funding} = Store.resource_funding(runtime.opts, credit)
      {:ok, plan} = StagedIO.plan_bytes(:archive, "page.html", @body)
      before = :sys.get_state(Store)
      rendered = {make_ref(), runtime.job.id}

      assert {:error, :wrong_job_kind} =
               Runtime.stage_output(runtime, plan, @body, credit, rendered, :wait)

      assert {:error, :wrong_job_kind} =
               StageHelpers.link(runtime, nil, runtime.job.id, %{}, rendered, funding)

      assert {:error, :wrong_job_kind} = Runtime.public_manifest(runtime, nil, nil, funding)
      assert {:error, :wrong_job_kind} = Runtime.prepare(runtime)
      assert_same_ledger(before, :sys.get_state(Store), run(runtime))
      # The refused preparation did not seal the filesystem.
      assert {:ok, _operation} = stage(runtime, "still-open.bin")
    end)
  end

  test "a revoked grant refuses a write before any owner reservation", c do
    with_runtime(c, fn runtime, _export ->
      credit = credit(runtime)
      {:ok, funding} = Store.resource_funding(runtime.opts, credit)
      assert :ok = Store.release_resource(hd(credit.backing))
      before = :sys.get_state(Store)

      assert {:error, :stale_resource} =
               StageHelpers.stage_source(
                 runtime,
                 "revoked.bin",
                 @body,
                 make_ref(),
                 :borrowed,
                 funding
               )

      assert_same_ledger(before, :sys.get_state(Store), run(runtime))
      refute File.exists?(staged_file(runtime, "revoked.bin"))
    end)
  end

  test "an invalid, stale, or foreign write request changes nothing", c do
    with_runtime(c, fn runtime, export ->
      opts = Client.options(runtime.opts)
      credit = credit(runtime)
      {:ok, plan} = source_plan("refused.bin")
      {:ok, archive} = StagedIO.plan_bytes(:archive, "page.html", @body)
      {:ok, empty} = Store.reserve_resource(runtime.opts, :snapshot, 0)
      foreign = %{credit | backing: [make_ref()]}
      crowded = %{credit | backing: List.duplicate(hd(credit.backing), 5)}
      write = &{:write, export.epoch, make_ref(), &1, &2, nil}

      requests = [
        {opts, write.(:invalid, credit), :invalid_plan},
        {opts, write.(%{plan | digest: nil}, credit), :unencoded_plan},
        {opts, write.(plan, foreign), :unfunded},
        {opts, write.(plan, crowded), :unfunded},
        {opts, write.(plan, %{credit | backing: []}), {:limit, :backing_capacity}},
        {opts, write.(plan, Map.put(credit, :extra, [])), :unfunded},
        {opts, {:write, make_ref(), make_ref(), plan, credit, nil}, :stale_export},
        # The archive area opens only once the export is sealed.
        {opts, write.(archive, credit), :closed_export},
        {opts, write.(archive, %{credit | overlap: empty}), {:limit, :receipt_capacity}},
        {%{opts | scheduler_claim: make_ref()}, write.(plan, credit), :stale}
      ]

      store = Process.whereis(Store)

      for {opts, command, reason} <- requests do
        before = :sys.get_state(Store)
        assert {:error, ^reason} = Store.request({:export, opts, command})
        assert_same_ledger(before, :sys.get_state(Store), run(runtime))
        assert record(runtime) == before.exports[run(runtime)]
      end

      assert Process.whereis(Store) == store
      assert {:ok, _operation} = stage(runtime, "refused.bin")
    end)
  end

  test "a wrong-kind pending Store grant survives a refused funded command", c do
    with_runtime(c, fn runtime, export ->
      store = Process.whereis(Store)
      opts = Client.options(runtime.opts)
      {:ok, wrong} = Store.reserve_resource(runtime.opts, :analysis, 32_768, store)
      :ok = Store.commit_resource(wrong, 32_768)
      {:ok, workspace} = Store.reserve_resource(runtime.opts, :scratch, 98_304)
      command = {:funded_command, wrong, workspace, {:arm, export.epoch}}
      before = receipt(wrong)

      assert {:error, :unfunded_export_command} = Store.request({:export, opts, command})
      assert receipt(wrong) == before

      stale = %{opts | scheduler_claim: make_ref()}
      assert {:error, :stale} = Store.request({:export, stale, command})
      assert receipt(wrong) == before

      Store.release_resource(wrong, store)
      Store.release_resource(wrong)
      Store.release_resource(workspace)
    end)
  end

  test "a command that outgrows its credit names the limit", c do
    with_runtime(c, fn runtime, export ->
      store = Process.whereis(Store)
      opts = Client.options(runtime.opts)

      {:ok, [receipt, :ok]} =
        Store.resources(runtime.opts, [
          {:reserve, :response, 8_192, store},
          {:commit_response, {:op, 0}, 8_192, 8_192}
        ])

      {:ok, workspace} = Store.reserve_resource(runtime.opts, :scratch, 98_304)
      edges = Map.new(1..100, &{{make_ref(), "https://example.test/#{&1}"}, &1})
      command = {:discovered, export.epoch, 1, %{}, %{}, edges}

      assert {:error, {:limit, :max_retained_bytes}} =
               Store.request({:export, opts, {:funded_command, receipt, workspace, command}})

      Store.release_resource(workspace)
    end)
  end

  test "the Store can measure the discovery of a page of ten thousand links", c do
    with_runtime(c, fn runtime, export ->
      opts = Client.options(runtime.opts)
      edges = Map.new(1..10_000, &{{make_ref(), "https://example.test/page/#{&1}"}, &1})
      bound = %{operation: make_ref(), edges_digest: Plan.edge_digest(edges)}
      command = {:discovered, export.epoch, 1, %{}, bound, edges}
      request = {:export, opts, {:funded_command, make_ref(), make_ref(), command}}
      test = self()

      :sys.replace_state(Store, fn state ->
        send(test, {:measured, Retained.bytes(request, 100_000_000)})
        state
      end)

      assert_received {:measured, {:ok, _bytes}}
    end)
  end

  test "a stale outer request returns every valid, unused Store pregrant", c do
    with_runtime(c, fn runtime, export ->
      store = Process.whereis(Store)
      opts = Client.options(runtime.opts)
      stale = %{opts | scheduler_claim: make_ref()}
      before = :sys.get_state(Store)

      commands = [
        fn receipt, workspace ->
          {:funded_command, receipt, workspace, {:arm, export.epoch}}
        end,
        fn receipt, workspace ->
          {:funded_command, receipt, workspace,
           {:group_versions, export.epoch, [make_ref()], make_ref()}}
        end,
        fn metadata, reply ->
          {:funded_reply, reply, {:refresh_batch, export.epoch, 16, metadata}}
        end
      ]

      for {command, kind} <- Enum.zip(commands, [:response, :response, :snapshot]) do
        {:ok, pregrant} = Store.reserve_resource(opts, kind, 8_192, store)
        {:ok, other} = Store.reserve_resource(opts, :scratch, 98_304)
        if kind == :response, do: :ok = Store.commit_response_resource(pregrant, 8_192, 64)
        assert receipt(pregrant).holders[store].status == :pending
        request = {:export, stale, command.(pregrant, other)}

        # Only the execution that granted it can return it.
        foreign = Task.async(fn -> Store.request(request) end)
        assert {:error, :stale} = Task.await(foreign)
        assert held?(pregrant)

        run = run(runtime)
        held = :sys.get_state(Store).resources
        assert {:error, :stale} = Store.request(request)
        returned = :sys.get_state(Store).resources
        assert Map.keys(receipt(pregrant).holders) == [self()]
        metadata = held.receipts[pregrant].holders[store].metadata
        assert returned.runs[run].used == held.runs[run].used - metadata
        assert returned.runs[run].tally.pending == held.runs[run].tally.pending - 1

        Enum.each([pregrant, other], &Store.release_resource/1)
        assert_same_ledger(before, :sys.get_state(Store), run)
      end

      # A stale write takes no custody of the credit that it names.
      credit = credit(runtime)
      {:ok, plan} = source_plan("stale.bin")
      held = :sys.get_state(Store)
      write = {:write, export.epoch, make_ref(), plan, credit, nil}
      assert {:error, :stale} = Store.request({:export, stale, write})
      assert_same_ledger(held, :sys.get_state(Store), run(runtime))
      assert record(runtime) == held.exports[run(runtime)]
      refute Enum.any?([credit.overlap | credit.backing], &held?/1)
    end)
  end

  test "a write takes custody of every backing role and releases each when it completes", c do
    with_runtime(c, fn runtime, export ->
      retained = for _ <- 1..4, do: committed(runtime.opts, :analysis, byte_size(@body))
      backing = for _ <- 1..4, do: committed(runtime.opts, :source, byte_size(@body))
      overlap = committed(runtime.opts, :snapshot, 0)
      credit = %{retained: retained, backing: backing, overlap: overlap, unavailable: 0}
      operation = make_ref()
      assert :ok = reserve(runtime, export, operation, "roles.bin", credit)

      held = record(runtime).custody[operation]
      assert Enum.sort(held.created) == Enum.sort(backing)
      assert held.shared == []
      assert Enum.all?(backing, &held?/1)
      refute Enum.any?([overlap | retained], &held?/1)

      assert :ok = complete(runtime, export, operation, "roles.bin")
      refute Enum.any?(backing, &held?/1)
    end)
  end

  test "repeated and forged completion notices cannot settle custody", c do
    with_runtime(c, fn runtime, export ->
      credit = credit(runtime)
      [backing] = credit.backing
      operation = make_ref()
      assert :ok = reserve(runtime, export, operation, "notice.bin", credit)
      before = :sys.get_state(Store)

      # Only the export's own filesystem reports a write.
      forged = {:ok, make_ref()}
      send(Store, {:crawler_filesystem_staged, self(), operation, forged})
      send(Store, {:crawler_filesystem_staged, runtime.filesystem, make_ref(), forged})

      assert {:error, :stale_export} =
               Client.written(runtime.opts, make_ref(), operation, make_ref(), nil)

      assert_same_ledger(before, :sys.get_state(Store), run(runtime))
      assert record(runtime) == before.exports[run(runtime)]
      assert held?(backing)

      assert :ok = complete(runtime, export, operation, "notice.bin")
      refute held?(backing)
      completed = :sys.get_state(Store)
      send(Store, {:crawler_filesystem_staged, runtime.filesystem, operation, forged})
      assert :ok = Client.written(runtime.opts, export.epoch, operation, make_ref(), nil)
      assert_same_ledger(completed, :sys.get_state(Store), run(runtime))
      assert record(runtime) == completed.exports[run(runtime)]
    end)
  end

  test "a published response keeps the Store's own hold after its write settles", c do
    plug = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.resp(200, @body)
    end

    opts = %{req_options: [plug: plug]}

    with_runtime(c, opts, fn runtime, export ->
      assert {:ok, response} = Fetcher.control_request(runtime.opts)
      backing = Req.Response.get_private(response, :crawler_response_receipt)
      before = receipt(backing).holders[Process.whereis(Store)]
      assert before.status == :adopted
      overlap = committed(runtime.opts, :snapshot, 0)
      credit = %{retained: [], backing: [backing], overlap: overlap, unavailable: 0}
      operation = make_ref()
      assert :ok = reserve(runtime, export, operation, "shared.bin", credit)
      assert %{created: [], shared: [^backing]} = record(runtime).custody[operation]
      assert :ok = complete(runtime, export, operation, "shared.bin")
      refute Map.has_key?(StoreInspection.export_custody(), backing)
      assert receipt(backing).holders[Process.whereis(Store)] == before
    end)
  end

  test "a refused filesystem write settles its custody, ends the export, and stops later work",
       c do
    with_runtime(c, fn runtime, _export ->
      assert {:ok, _operation} = stage(runtime, "kept.bin")
      occupied = staged_file(runtime, "occupied.bin")
      File.write!(occupied, "occupied", [:exclusive])
      hook = hold_abort(runtime.filesystem)
      credit = credit(runtime)
      assert {:error, :eexist} = stage(runtime, "occupied.bin", credit)
      assert_receive {:abort_held, ^hook}

      assert record(runtime).custody == %{}
      refute held?(hd(credit.backing))

      assert {:ok, %{state: :failed, reason: {:snapshot, :eexist}}} =
               Crawler.export_status(status_opts(runtime))

      assert {:error, {:snapshot, :eexist}} = stage(runtime, "late.bin")
      refute File.exists?(staged_file(runtime, "late.bin"))
      assert File.read!(occupied) == "occupied"
      assert File.read!(staged_file(runtime, "kept.bin")) == @body
      File.rm!(occupied)
      send(runtime.filesystem, {hook, :continue})
    end)
  end

  test "the public manifest narrows its own overlap to its output", c do
    opts = options(c, %{})

    assert {:warn, :fixture_rejection} =
             Execution.run_job(opts, fn _owned -> {:warn, :fixture_rejection} end)

    closed = close(opts)

    assert {:ok, :narrowed} =
             Execution.run_finalizer(Map.merge(opts, closed), fn owned ->
               {:ok, export} = Client.context(owned)
               {:ok, filesystem} = Client.filesystem(owned, export.epoch)
               runtime = Runtime.new(owned, export.epoch, export.job, filesystem)
               {:ok, :done} = Client.prepare(owned, export.epoch, closed.close_token, nil)
               {:ok, payload, _receipt} = Client.seal(owned, export.epoch, closed.close_token)
               {:ok, overlap} = Store.reserve_resource(owned, :snapshot, 1_000_000)
               credit = %{retained: [], backing: [], overlap: overlap, unavailable: 0}
               {:ok, funding} = Store.resource_funding(owned, credit)
               assert receipt(overlap).actual == nil

               assert {:ok, operation} =
                        Runtime.public_manifest(
                          runtime,
                          payload.snapshot.id,
                          Finalizer.entries(),
                          funding
                        )

               bytes = record(runtime).helper.staged[operation].bytes
               assert receipt(overlap).actual == bytes
               assert bytes < 1_000_000
               assert record(runtime).custody == %{}
               refute File.exists?(Path.join(c.root, "archive"))
               {:ok, :narrowed}
             end)
  end

  test "the output handoff refuses an unsealed, shared, stale, or over-capacity workspace and a second narrowing",
       c do
    opts = options(c, %{})

    assert {:warn, :fixture_rejection} =
             Execution.run_job(opts, fn _owned -> {:warn, :fixture_rejection} end)

    closed = close(opts)

    assert {:ok, :refused} =
             Execution.run_finalizer(Map.merge(opts, closed), fn owned ->
               {:ok, export} = Client.context(owned)
               {:ok, filesystem} = Client.filesystem(owned, export.epoch)
               runtime = Runtime.new(owned, export.epoch, export.job, filesystem)
               size = byte_size(@body)
               {:ok, plan} = StagedIO.plan_bytes(:archive, "page.html", @body)
               rendered = {record(runtime).helper.close_proof.seal_token, runtime.job.id}

               workspace = fn holder ->
                 {:ok, overlap} = Store.reserve_resource(owned, :snapshot, 65_536, holder)
                 overlap
               end

               stage = fn runtime, overlap ->
                 credit = %{retained: [], backing: [], overlap: overlap, unavailable: 0}
                 Runtime.stage_output(runtime, plan, @body, credit, rendered, :wait)
               end

               refused = fn runtime, overlap, reason ->
                 before = :sys.get_state(Store)
                 assert {:error, ^reason} = stage.(runtime, overlap)
                 assert_same_ledger(before, :sys.get_state(Store), run(runtime))
                 assert record(runtime) == before.exports[run(runtime)]
                 refute File.exists?(archived_file(runtime, plan.path))
               end

               unsealed = workspace.(self())
               refused.(runtime, unsealed, :closed_export)
               {:ok, :done} = Client.prepare(owned, export.epoch, closed.close_token, nil)
               refused.(runtime, unsealed, :closed_export)
               {:ok, _payload, snapshot} = Client.seal(owned, export.epoch, closed.close_token)

               refused.(%{runtime | epoch: make_ref()}, unsealed, :stale_export)
               released = workspace.(self())
               Store.release_resource(released)
               refused.(runtime, released, :unfunded)
               refused.(runtime, make_ref(), :unfunded)

               # A helper that can still use the workspace shares it.
               helper = spawn(fn -> receive do: (:stop -> :ok) end)
               shared = workspace.(helper)
               refused.(runtime, shared, :unfunded)
               Store.release_resource(shared, helper)
               retained = workspace.(self())
               :ok = Store.retain_resource(retained, helper, %{})
               refused.(runtime, retained, :unfunded)
               Process.exit(helper, :kill)

               commit = &Store.resources(owned, [{:commit, &1, &2}])
               assert {:error, {:limit, :receipt_capacity}} = commit.(shared, 65_537)
               assert receipt(shared).actual == nil
               assert {:ok, [:ok]} = commit.(shared, size - 1)
               refused.(runtime, shared, {:limit, :receipt_capacity})

               # A narrowed workspace keeps its size.
               assert {:ok, [:ok]} = commit.(unsealed, size)

               for bytes <- [0, size - 1, size + 1, 65_536] do
                 before = :sys.get_state(Store)
                 assert {:error, _reason} = commit.(unsealed, bytes)
                 assert_same_ledger(before, :sys.get_state(Store), run(runtime))
                 assert receipt(unsealed).actual == size
               end

               # The committed workspace still pays for the output that it was
               # narrowed to. This run's only target failed, so the output is
               # staged but belongs to no artifact.
               assert {:error, :unrendered_artifact} = stage.(runtime, unsealed)
               assert File.read!(archived_file(runtime, plan.path)) == @body
               assert receipt(unsealed).actual == size
               Store.release_resource(snapshot)
               {:ok, :refused}
             end)
  end

  # The child-VM cases run from `Crawler.Export.IsolatedOwnerTest`.
  @doc false
  def filesystem_death_case(c) do
    test = self()

    with_runtime(c, fn runtime, export ->
      assert {:ok, _operation} = stage(runtime, "one.bin")
      credit = credit(runtime)
      operation = make_ref()
      assert :ok = reserve(runtime, export, operation, "filesystem-down.bin", credit)
      before = record(runtime)
      journal = File.read!(Path.join(before.receipt.claim, "journal"))
      monitor = Process.monitor(runtime.filesystem)
      Process.exit(runtime.filesystem, :kill)
      assert_receive {:DOWN, ^monitor, :process, _, :killed}, 5_000
      wait(fn -> assert record(runtime).phase == :cleanup_failed end)

      assert record(runtime).custody == %{}
      refute held?(hd(credit.backing))
      failure = record(runtime).failure
      assert {:error, ^failure} = Client.context(runtime.opts)
      assert {:error, ^failure} = stage(runtime, "late.bin")

      assert {:error, {:filesystem_down, _}} =
               Filesystem.stage(runtime.filesystem, make_ref(), :source, "late.bin", @body, 1_000)

      refute File.exists?(staged_file(runtime, "late.bin"))
      assert record(runtime).receipt == before.receipt
      assert record(runtime).reserved_bytes == before.reserved_bytes - before.settling_bytes
      send(test, {:down, status_opts(runtime), journal})
    end)

    assert_receive {:down, opts, journal}
    run = {opts.scope, opts.generation}
    before = :sys.get_state(Store).exports[run]
    assert :ok = Store.dispose_scope(opts.scope)

    wait(fn ->
      state = :sys.get_state(Store)
      assert state.exports[run].retired?
      assert StoreInspection.owned_by(state.executions, opts.scope) == []
    end)

    state = :sys.get_state(Store)
    recovery = state.exports[run]
    assert recovery.phase == :cleanup_failed
    assert recovery.cleanup_failure == {:snapshot, :cleanup_failed}
    assert recovery.filesystem == nil
    assert recovery.receipt == before.receipt
    assert recovery.reserved_bytes == before.reserved_bytes
    StoreInspection.assert_totals(state)
    assert StoreInspection.owned_by(state.export_actors, opts.scope) == []
    assert StoreInspection.owned_by(state.export_monitors, opts.scope) == []
    assert File.dir?(recovery.receipt.stage)
    assert File.read!(Path.join(recovery.receipt.claim, "owner")) == recovery.receipt.header
    assert File.read!(Path.join(recovery.receipt.claim, "journal")) == journal
    refute File.exists?(Path.join([recovery.receipt.stage, "source", "filesystem-down.bin"]))
    refute File.exists?(Path.join(c.root, "archive"))

    assert {:ok, %{state: :failed, reason: {:snapshot, :cleanup_failed}, ready?: false}} =
             Crawler.export_status(opts)

    Store.dispose_scope(opts.scope, opts.generation)
    assert :sys.get_state(Store).exports[run] == recovery
    :ok
  end

  @doc false
  def owner_death_case(c) do
    test = self()

    {caller, caller_monitor} =
      spawn_monitor(fn ->
        with_runtime(c, fn runtime, _export ->
          send(test, {:ready, self(), runtime.filesystem, runtime.recovery_receipt})

          receive do
            :write -> stage(runtime, "blocked.bin")
          end
        end)
      end)

    assert_receive {:ready, executor, filesystem, receipt}, 5_000
    filesystem_monitor = Process.monitor(filesystem)
    executor_monitor = Process.monitor(executor)
    assert :erlang.suspend_process(filesystem)
    send(executor, :write)

    wait(fn ->
      {:messages, messages} = Process.info(filesystem, :messages)

      assert Enum.any?(messages, fn
               {:"$gen_call", {^executor, _}, {:stage, _, :source, "blocked.bin", _}} -> true
               _ -> false
             end)
    end)

    owner = Process.whereis(Store)
    owner_monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :killed}, 5_000
    Process.exit(executor, :kill)
    assert_receive {:DOWN, ^executor_monitor, :process, ^executor, _}, 5_000
    assert_receive {:DOWN, ^caller_monitor, :process, ^caller, _}, 10_000

    # The queued write can still run; nothing is published or cleaned before it.
    assert Process.alive?(filesystem)
    assert File.dir?(receipt.stage)
    refute File.exists?(Path.join(c.root, "archive"))
    assert :erlang.resume_process(filesystem)
    assert_receive {:DOWN, ^filesystem_monitor, :process, ^filesystem, :normal}, 5_000
    refute File.exists?(receipt.stage)
    refute File.exists?(receipt.claim)
    refute File.exists?(Path.join(c.root, "archive"))

    {:ok, store} = Store.start_link(Crawler.store_options())
    Process.unlink(store)
    :ok
  end

  defp with_runtime(c, extra \\ %{}, callback) do
    assert :ok =
             Execution.run_job(options(c, extra), fn owned ->
               {:ok, export} = Client.context(owned)
               {:ok, filesystem} = Client.filesystem(owned, export.epoch)
               callback.(Runtime.new(owned, export.epoch, export.job, filesystem), export)
               :ok
             end)
  end

  defp options(c, extra) do
    %{
      scope: c.scope,
      url: "https://example.test/runtime.bin",
      respect_robots: false,
      retries: 0,
      save_to: Path.join(c.root, "archive")
    }
    |> Map.merge(extra)
    |> Crawler.Options.assign_defaults()
    |> Store.bind_run()
  end

  defp close(opts) do
    wait(fn ->
      assert {:ok, closed} = ExportLifecycleHelpers.close_export(opts)
      closed
    end)
  end

  defp credit(runtime) do
    backing = committed(runtime.opts, :source, byte_size(@body))
    overlap = committed(runtime.opts, :snapshot, 4_096)
    %{retained: [], backing: [backing], overlap: overlap, unavailable: 0}
  end

  defp committed(opts, kind, bytes) do
    {:ok, receipt} = Store.reserve_resource(opts, kind, bytes)
    :ok = Store.commit_resource(receipt, bytes)
    receipt
  end

  defp source_plan(path), do: StagedIO.plan_source(path, @body, make_ref(), :borrowed)

  defp stage(runtime, path), do: stage(runtime, path, credit(runtime))

  defp stage(runtime, path, credit) do
    {:ok, funding} = Store.resource_funding(runtime.opts, credit)
    StageHelpers.stage_source(runtime, path, @body, make_ref(), :borrowed, funding)
  end

  # The steps of `Runtime.stage_source_plan/6`, taken one at a time.
  defp reserve(runtime, export, operation, path, credit) do
    {:ok, plan} = source_plan(path)
    Client.write(runtime.opts, export.epoch, operation, plan, credit, nil)
  end

  defp complete(runtime, export, operation, path) do
    {:ok, ticket} =
      Filesystem.stage(runtime.filesystem, operation, :source, path, @body, 5_000)

    Client.written(runtime.opts, export.epoch, operation, ticket, nil)
  end

  defp run(runtime), do: {runtime.opts.scope, runtime.opts.generation}
  defp record(runtime), do: :sys.get_state(Store).exports[run(runtime)]
  defp receipt(ref), do: Resources.receipt(:sys.get_state(Store).resources, ref)

  defp held?(ref) do
    case receipt(ref) do
      %{holders: holders} -> Map.has_key?(holders, Process.whereis(Store))
      nil -> false
    end
  end

  defp status_opts(runtime),
    do: Map.drop(runtime.opts, [:execution_lease, :crawler_deadline, :scheduler_claim])

  defp staged_file(runtime, path),
    do: Path.join([runtime.recovery_receipt.stage, "source", path])

  defp archived_file(runtime, path),
    do: Path.join([runtime.recovery_receipt.stage, "archive", path])

  defp assert_same_ledger(before, current, run) do
    assert StoreInspection.run_ledger(run, current) == StoreInspection.run_ledger(run, before)
    StoreInspection.assert_totals(current)
  end

  # Holds the filesystem at the abort that ends its export.
  defp hold_abort(filesystem) do
    test = self()
    hook = make_ref()

    hold = fn
      :armed, {:in, {:crawler_filesystem_terminate, _owner, _nonce, :abort}}, _name ->
        send(test, {:abort_held, hook})

        receive do
          {^hook, :continue} -> :held
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(filesystem, {hook, hold, :armed})
    hook
  end
end

defmodule Crawler.ExportLifecycleHelpers do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  import Crawler.TestHelpers, only: [wait: 1, remove: 1]

  alias Crawler.Execution
  alias Crawler.Export.Filesystem
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Runtime
  alias Crawler.Store
  alias Crawler.Store.Authority

  def lifecycle_fixture(_context) do
    root =
      Path.join(
        Crawler.TestHelpers.physical_tmp(),
        "crawler-close-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    scope = make_ref()

    on_exit(fn ->
      Store.dispose_scope(scope)

      wait(fn -> refute exports?(scope) end)
      remove(root)
    end)

    opts = lifecycle_options(root, scope)

    %{root: root, opts: opts, scope: scope}
  end

  def lifecycle_options(root, scope) do
    %{
      url: "https://example.test/root",
      scope: scope,
      save_to: Path.join(root, "archive"),
      max_body: 1024,
      max_analysis_bytes: 1_048_576,
      max_manifest_bytes: 262_144,
      attempt_timeout: 5000
    }
  end

  def rejected_target(opts) do
    parent = self()

    assert Execution.run_job(opts, fn owned ->
             send(parent, {:admitted, owned})
             {:warn, :fixture_rejection}
           end) == {:warn, :fixture_rejection}

    assert_receive {:admitted, owned}, 5000
    wait(fn -> assert(idle?(owned)) end)
    Map.drop(owned, [:execution_lease, :crawler_deadline, :scheduler_claim])
  end

  @doc """
  Applies the close transition that the Store's export driver applies to a quiet
  run, and leaves its finalizer to the test.
  """
  def close_export(opts) do
    options = Crawler.Export.Client.options(Map.new(opts))
    caller = self()
    ref = make_ref()

    :sys.replace_state(Store, fn state ->
      {reply, state} = Crawler.Store.ExportRun.Finalizer.close(state, options)
      send(caller, {ref, reply})
      state
    end)

    assert_received {^ref, reply}
    reply
  end

  def finalize(opts, closed, before_commit \\ fn _, _ -> :ok end) do
    Execution.run_finalizer(Map.merge(opts, closed), fn owned ->
      assert owned.target_handle == closed.target_handle
      assert owned.scheduler_kind == :finalize
      assert {:ok, export} = Crawler.Export.Client.context(owned)
      assert export.job.id == closed.target_handle

      assert {:error, :stale_close} =
               Crawler.Export.Client.prepare(owned, export.epoch, make_ref(), nil)

      assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)

      assert {:ok, :done} =
               Crawler.Export.Client.prepare(owned, export.epoch, closed.close_token, nil)

      assert {:ok, %{snapshot: snapshot, staged: %{}}, snapshot_receipt} =
               Crawler.Export.Client.seal(owned, export.epoch, closed.close_token)

      assert snapshot.artifacts == %{}
      record = :sys.get_state(Store).exports[filesystem.run]
      assert record.helper.manifest.targets[opts.target_handle].outcome == :rejected
      assert Authority.resource_current?(snapshot_receipt, owned.execution_lease, self())

      assert {:ok, overlap} =
               Store.reserve_resource(owned, :snapshot, owned.max_manifest_bytes)

      credit = %{retained: [], backing: [], overlap: overlap, unavailable: 0}
      assert {:ok, funding} = Store.resource_funding(owned, credit)

      runtime = Runtime.new(owned, export.epoch, export.job, filesystem)

      assert {:ok, operation} =
               Runtime.public_manifest(
                 runtime,
                 snapshot.id,
                 Finalizer.entries(),
                 funding
               )

      assert %{path: "manifest.json"} =
               :sys.get_state(Store).exports[filesystem.run].helper.staged[operation]

      assert {:ok, prepared} = Runtime.prepare(runtime)
      before_commit.(filesystem, owned)
      assert Filesystem.prepared_for?(prepared, filesystem.receipt) == false
      assert {:ok, %{state: :finalizing, ready?: false}} = Crawler.Export.Client.status(owned)

      assert {:ok, :committed} =
               Crawler.Export.Client.commit(
                 owned,
                 export.epoch,
                 closed.close_token,
                 snapshot.seal_token,
                 prepared,
                 operation
               )

      Store.release_resource(snapshot_receipt)
      Store.release_resource(overlap)
      {:ok, :committed}
    end)
  end

  def filesystem_actors_for_run(state, key) do
    Map.filter(state.export_actors, fn {_pid, run} -> run == key end)
  end

  def idle?(opts) do
    state = :sys.get_state(Store)
    Crawler.Store.ExportRun.quiescent?(state, {opts.scope, opts.generation})
  end

  defp exports?(scope) do
    Enum.any?(:sys.get_state(Store).exports, fn {{owner, _}, _} -> owner === scope end)
  end
end

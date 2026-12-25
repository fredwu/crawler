defmodule Crawler.StoreTest do
  use ExUnit.Case, async: false

  import Crawler.ManagedSnapshotHelpers
  import Crawler.TestHelpers, only: [wait: 1]

  alias Crawler.QueuedJobHelpers
  alias Crawler.Store

  alias Crawler.StoreInspection

  test "a dropped scope keeps its new generation token" do
    scope = scope("generation")

    stale = Store.generation(scope)
    generation = Store.drop_scope(scope)
    refute generation == stale
    assert Store.generation(scope) == generation
    assert QueuedJobHelpers.admit_queued(scope, stale, self()) == {:error, :stale}
    assert QueuedJobHelpers.admit_queued(scope, generation, self()) == :ok
    assert StoreInspection.pending_count(scope) == 1
    assert :ok = QueuedJobHelpers.finish_queued(self())
    assert StoreInspection.pending_count(scope) == 0
  end

  test "a stale export leaves the newer archive and removes private staging" do
    scope = scope("publish")
    root = Path.join([File.cwd!(), "test", "tmp", unique_dir()])
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    old_options = copy_options(scope, "OLD", Path.join(root, "old"))
    assert {:ok, old} = stage_copy(old_options)
    parent = self()

    task =
      Task.async(fn ->
        finalize_copy(old, fn %{filesystem: %{receipt: receipt}} ->
          send(parent, {:staged, self(), receipt})

          receive do
            :release_save -> :ok
          after
            5_000 -> flunk("publication gate was not released")
          end
        end)
      end)

    assert_receive {:staged, holder, receipt}
    on_exit(fn -> send(holder, :release_save) end)
    assert File.dir?(receipt.stage)
    generation = Store.drop_scope(scope)
    refute generation == old.generation
    assert {:ok, fresh} = stage_copy(copy_options(scope, "NEW", Path.join(root, "new")))
    assert {:ok, :committed} = finalize_copy(fresh)
    export = ready_export(fresh)
    resource = resource_for_url(export, fresh.url)
    assert read_resource(export, resource) == "NEW"
    send(holder, :release_save)
    assert {:error, _} = Task.await(task, 5_000)

    wait(fn -> refute File.exists?(receipt.stage) end)
    refute File.exists?(old.save_to)
    assert read_resource(export, resource) == "NEW"
    assert ready_export(fresh) == export
  end

  test "an idle queue drops its failed pages and keeps processed pages" do
    scope = scope("sweep")
    generation = Store.generation(scope)
    queue = self()

    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, queue)
    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, queue)
    assert {:ok, _} = Store.add({"http://kept.example", scope}, generation, queue)
    Store.processed({"http://kept.example", scope}, generation, queue)
    assert {:ok, _} = Store.add({"http://dropped.example", scope}, generation, queue)

    assert :ok = QueuedJobHelpers.finish_queued(queue)
    assert Store.find({"http://dropped.example", scope})

    assert :ok = QueuedJobHelpers.finish_queued(queue)
    refute Store.find({"http://dropped.example", scope})
    assert Store.find({"http://kept.example", scope})
  end

  test "a direct unprocessed registration and its body stay when other work ends" do
    scope = scope("direct-registration")
    generation = Store.generation(scope)
    key = {"http://open.example/direct-registration", scope}
    opts = %{generation: generation, scope: scope}

    assert {:ok, _} = Store.add(key, generation)
    assert {_, _} = Store.add_page_data(key, "BODY", opts)
    page = Store.find(key)
    count_page(scope, generation)
    assert Store.ops_count(scope) == 1
    assert Store.find(key) == page
    refute Store.find_processed(key)

    direct = Map.merge(opts, %{url: "http://open.example/direct-registration-ended", queue: nil})

    assert {:warn, :fixture_rejection} =
             Crawler.Execution.run_job(direct, fn _owned -> {:warn, :fixture_rejection} end)

    assert Store.find(key) == page
  end

  test "stale workers cannot change a newer scope's pages or counters" do
    scope = scope("stale-work")
    stale = Store.generation(scope)
    generation = Store.drop_scope(scope)
    key = {"http://kept.example/stale-work", scope}

    assert {:ok, _} = Store.add(key, generation)
    assert {_, _} = Store.add_page_data(key, "NEW", %{generation: generation})
    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, self())
    count_page(scope, generation)

    assert {:error, :stale} = Store.add(key, stale)
    assert {:error, :stale} = Store.add_page_data(key, "OLD", %{generation: stale})
    assert {:error, :stale} = Store.processed(key, stale)
    assert {:error, :stale} = Store.delete(key, stale)
    assert {:error, :stale} = QueuedJobHelpers.admit_queued(scope, stale, self())
    assert {:error, :stale} = Store.complete_page(key, stale, nil, nil, true)

    assert Store.find(key).body == "NEW"
    refute Store.find_processed(key)
    assert StoreInspection.pending_count(scope) == 1
    assert Store.ops_count(scope) == 1
  end

  test "releasing a queue abandons its exclusive scopes and removes its owner" do
    scope = scope("exclusive-queue")
    generation = Store.generation(scope)
    queue = self()
    kept = {"http://kept.example/exclusive-queue", scope}
    open = {"http://open.example/exclusive-queue", scope}

    assert :ok = Store.attach_owner(queue, self(), scope)
    assert Store.queue_record(queue) == %{owner: self(), scope: scope}
    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, queue)
    assert {:ok, _} = Store.add(kept, generation, queue)
    assert :ok = Store.complete_page(kept, generation, queue, nil, true)
    assert {:ok, _} = Store.add(open, generation, queue)

    assert :ok = Store.release_queue(queue)

    assert Store.queue_record(queue) == nil
    assert StoreInspection.queue_scopes(queue) == []
    refute Store.generation(scope) == generation
    assert StoreInspection.inflight_count(scope) == 0
    assert StoreInspection.pending_count(scope) == 0
    assert Store.ops_count(scope) == 1
    assert Store.find_processed(kept)
    refute Store.find(open)

    retired_generation = Store.generation(scope)
    assert :ok = Store.release_queue(queue)
    assert Store.generation(scope) == retired_generation
  end

  test "releasing one queue retires only its work in a shared scope" do
    scope = scope("shared-queues")
    generation = Store.generation(scope)
    queue = self()

    other_queue =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(other_queue, :kill) end)
    lost = {"http://open.example/shared-queues-lost", scope}
    kept = {"http://open.example/shared-queues-kept", scope}

    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, queue)
    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, other_queue)
    assert {:ok, _} = Store.add(lost, generation, queue)
    assert {:ok, _} = Store.add(kept, generation, other_queue)

    assert :ok = Store.release_queue(queue)

    assert StoreInspection.queue_scopes(queue) == []
    assert StoreInspection.queue_scopes(other_queue) == [scope]
    assert Store.generation(scope) == generation
    assert StoreInspection.pending_count(scope) == 1
    refute Store.find(lost)
    assert Store.find(kept)

    assert {:ok, _} = Store.add(lost, generation, other_queue)
    assert {:error, :stale} = Store.delete(lost, generation, queue)
    assert {:error, :stale} = Store.processed(lost, generation, queue)

    assert {:error, :stale} =
             Store.add_page_data(lost, "late", %{generation: generation, queue: queue})

    assert {:error, :stale} = QueuedJobHelpers.admit_queued(scope, generation, queue)
    assert {:error, :stale} = Store.complete_page(lost, generation, queue, nil, true)
    assert Store.ops_count(scope) == 0
    assert StoreInspection.pending_count(scope) == 1
    assert Store.find(lost)

    assert :ok = Store.release_queue(other_queue)
    refute Store.generation(scope) == generation
    assert StoreInspection.inflight_count(scope) == 0
    assert StoreInspection.pending_count(scope) == 0
    refute Store.find(lost)
    refute Store.find(kept)
  end

  test "a retired queue cannot commit an archive in the same generation" do
    scope = scope("queue-publication")
    generation = Store.generation(scope)
    queue = self()

    survivor =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(survivor, :kill) end)
    root = Path.join([File.cwd!(), "test", "tmp", unique_dir()])
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    assert :ok = QueuedJobHelpers.enroll_queues(scope, [queue, survivor])
    assert {:ok, opts} = stage_copy(copy_options(scope, "NEW", Path.join(root, "archive")))

    assert {:ok, :committed} =
             finalize_copy(opts, fn context ->
               assert :ok = Store.release_queue(queue)
               assert Store.generation(scope) == generation
               refute Crawler.Store.Authority.current?(scope, generation, queue)
               assert Crawler.Store.Authority.current?(scope, generation, survivor)
               refute File.exists?(opts.save_to)

               assert {:error, :stale} =
                        Crawler.Export.Client.commit(
                          Map.put(context.owned, :queue, queue),
                          context.closed.epoch,
                          context.closed.close_token,
                          context.snapshot.seal_token,
                          context.prepared,
                          context.manifest_operation
                        )

               refute File.exists?(opts.save_to)
               assert File.dir?(context.filesystem.receipt.stage)
             end)

    export = ready_export(opts)
    resource = resource_for_url(export, opts.url)
    assert read_resource(export, resource) == "NEW"
    assert Store.generation(scope) == generation
    assert :ok = Store.release_queue(survivor)
  end

  test "completion keeps page counts and owned aliases atomic across queue retirement" do
    scope = scope("completion")
    generation = Store.generation(scope)
    retired = self()

    live =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(live, :kill) end)
    requested = {"http://kept.example/completion", scope}
    alias_url = "http://kept.example/completion-alias"
    alias_key = {alias_url, scope}
    lost = {"http://lost.example/completion", scope}

    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, retired)
    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, live)
    assert {:ok, _} = Store.add(lost, generation, retired)
    assert {:ok, _} = Store.add(requested, generation, live)
    assert {:ok, _} = Store.add(alias_key, generation, live)

    assert :ok =
             Store.complete_page(
               {"http://missing.example", scope},
               generation,
               live,
               alias_url,
               true
             )

    assert Store.ops_count(scope) == 0
    refute Store.find_processed(alias_key)

    assert :ok = Store.complete_page(requested, generation, live, alias_url, true)
    assert :ok = Store.complete_page(requested, generation, live, alias_url, true)
    assert Store.ops_count(scope) == 1
    assert Store.find_processed(requested)
    assert Store.find_processed(alias_key)

    assert :ok = Store.release_queue(retired)
    assert {:error, :stale} = Store.complete_page(requested, generation, retired, alias_url, true)
    assert Store.generation(scope) == generation
    assert Store.ops_count(scope) == 1
    assert Store.find_processed(requested)
    assert Store.find_processed(alias_key)
    refute Store.find(lost)

    assert :ok = QueuedJobHelpers.finish_queued(live)
    assert StoreInspection.pending_count(scope) == 0
    assert StoreInspection.inflight_count(scope) == 0
    assert Store.ops_count(scope) == 1
  end

  # Completes a page of its own, as a crawl of one URL does.
  defp count_page(scope, generation) do
    key = {"http://counted.example/#{System.unique_integer([:positive])}", scope}
    assert {:ok, _} = Store.add(key, generation)
    assert :ok = Store.complete_page(key, generation, nil, nil, true)
  end

  defp copy_options(scope, body, destination) do
    [
      url: "http://publication.example/resource",
      scope: scope,
      store: Store,
      save_to: destination,
      respect_robots: false,
      retries: 0,
      max_body: 1024,
      max_analysis_bytes: 2_097_152,
      max_manifest_bytes: 1_048_576,
      req_options: [
        retry: false,
        adapter: fn request ->
          {request,
           Req.Response.new(
             status: 200,
             headers: [{"content-type", "application/octet-stream"}],
             body: body
           )}
        end
      ]
    ]
  end

  defp unique_dir, do: "crawler-publish-#{System.unique_integer([:positive])}"

  defp scope(name) do
    scope = "store-#{name}-#{System.unique_integer([:positive])}"
    on_exit(fn -> Store.drop_scope(scope) end)
    scope
  end
end

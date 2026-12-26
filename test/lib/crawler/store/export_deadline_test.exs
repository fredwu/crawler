defmodule Crawler.Store.ExportDeadlineTest do
  # Waits for real deadlines. Each test holds only its own run and processes, so
  # it can run beside other modules.
  use ExUnit.Case, async: true

  # Long enough for the gated setup to finish while other modules run.
  @attempt_expiry 700

  import Crawler.TestHelpers, only: [wait: 1]

  import Crawler.ExportLifecycleHelpers

  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.StoreInspection

  defmodule QueuedPublicationParser do
    @moduledoc false
    @behaviour Crawler.Parser.Spec

    def parse(%{opts: opts} = page) do
      result = Crawler.Parser.parse(page)
      send(opts.publication_observer, {:queued_publication_parsed, self()})

      receive do
        :publish_queued_export -> result
      end
    end

    def parse(other), do: Crawler.Parser.parse(other)
  end

  setup :lifecycle_fixture

  test "paused queued publication keeps its pause flags across expiry and actual cleanup", c do
    plug =
      Crawler.StubPlug.new(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "text/html")
        |> Plug.Conn.resp(200, "queued publication")
      end)

    supplied =
      Map.merge(c.opts, %{
        req_options: [plug: plug, retry: false],
        parser: QueuedPublicationParser,
        publication_observer: self(),
        respect_robots: false,
        retries: 0,
        workers: 1,
        interval: 0,
        max_body: 1_048_576,
        max_analysis_bytes: 16_777_216,
        max_manifest_bytes: 1_048_576
      })

    assert {:ok, opts} = Crawler.crawl(supplied.url, supplied)
    on_exit(fn -> Crawler.stop(opts) end)

    assert_receive {:queued_publication_parsed, parser}

    key = {opts.scope, opts.generation}
    filesystem = :sys.get_state(Store).exports[key].filesystem
    assert is_pid(filesystem)
    monitor = Process.monitor(filesystem)
    hook = hold_queued_cleanup(filesystem)

    on_exit(fn ->
      send(parser, :publish_queued_export)
      send(filesystem, {:release_queued_cleanup, hook})
    end)

    try do
      send(parser, :publish_queued_export)
      assert_receive {:queued_cleanup_held, ^filesystem, nonce}
      state = :sys.get_state(Store)
      assert state.exports[key].phase == :finishing
      assert state.exports[key].terminal.nonce === nonce
      assert state.exports[key].terminal.pid === filesystem
      assert StoreInspection.target_outcome(opts.target_handle).status == :succeeded
      assert Crawler.Deadline.check(opts.run_deadline) == :ok
      archive = published_files(opts)

      assert {:ok, %{state: :finalizing, ready?: false, paused?: false, running?: true}} =
               Crawler.export_status(opts)

      assert :ok = Crawler.pause(opts)
      assert {:paused, _, _} = OPQ.info(opts.queue)
      assert_paused_publication(opts, :finalizing)

      assert {:ok,
              %{
                state: :paused,
                root_status: :succeeded,
                paused?: true,
                running?: false,
                terminal?: false,
                reported_limit: nil
              }} = Crawler.run_status(opts)

      StoreInspection.expire_run(opts)

      wait(fn ->
        assert(
          match?(
            %{outcome: {:limited, {:deadline, :run}}, run_timer: nil},
            :sys.get_state(Store).scopes[opts.scope]
          )
        )
      end)

      expired = :sys.get_state(Store)
      assert Crawler.Store.State.generation(expired, opts.scope) === opts.generation
      assert expired.exports[key].terminal === state.exports[key].terminal
      assert Process.alive?(filesystem)
      assert_paused_publication(opts, :finalizing)

      assert {:ok,
              %{
                state: :limited,
                root_status: :succeeded,
                reported_limit: {:deadline, :run},
                paused?: true,
                running?: false,
                terminal?: false
              }} = Crawler.run_status(opts)

      refute Authority.current?(opts.scope, opts.generation, opts.queue)
      refute Authority.export_writable?(opts.scope, opts.generation, opts.queue)
      assert published_files(opts) === archive
      send(filesystem, {:release_queued_cleanup, hook})
      assert_receive {:DOWN, ^monitor, :process, ^filesystem, :normal}

      wait(fn ->
        assert(match?({:ok, %{state: :ready, ready?: true}}, Crawler.export_status(opts)))
      end)

      assert_paused_publication(opts, :ready)

      assert {:ok,
              %{
                state: :limited,
                root_status: :succeeded,
                reported_limit: {:deadline, :run},
                paused?: true,
                running?: false,
                terminal?: true,
                pending: 0,
                inflight: 0
              }} = Crawler.run_status(opts)

      complete = :sys.get_state(Store)
      assert complete.exports[key].filesystem == nil
      assert complete.exports[key].terminal.down?
      assert complete.exports[key].terminal.result == {:ok, :promoted}
      assert filesystem_actors_for_run(complete, key) == %{}
      assert StoreInspection.target_outcome(opts.target_handle).status == :succeeded
      assert published_files(opts) === archive
      refute Authority.current?(opts.scope, opts.generation, opts.queue)
      refute Authority.export_writable?(opts.scope, opts.generation, opts.queue)
    after
      send(parser, :publish_queued_export)
      send(filesystem, {:release_queued_cleanup, hook})
    end
  end

  for kind <- [:attempt, :run] do
    test "published cleanup survives the original #{kind} deadline without renewed authority",
         c do
      kind = unquote(kind)

      timeouts =
        if kind == :attempt,
          do: %{attempt_timeout: @attempt_expiry, run_timeout: 10_000},
          else: %{attempt_timeout: 20_000, run_timeout: 10_000}

      opts = rejected_target(Map.merge(c.opts, timeouts))
      assert {:ok, closed} = close_export(opts)
      parent = self()

      task =
        Task.async(fn ->
          finalize(opts, closed, fn filesystem, owned ->
            send(parent, {:deadline_cleanup_held, filesystem.filesystem, owned, self()})

            receive do
              :start_commit -> :ok
            end
          end)
        end)

      assert_receive {:deadline_cleanup_held, filesystem, owned, executor}
      assert owned.crawler_deadline.kind == kind
      assert :erlang.suspend_process(filesystem)
      send(executor, :start_commit)

      try do
        assert Task.await(task, 5000) == {:ok, :committed}
        assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
        key = {opts.scope, opts.generation}
        state = :sys.get_state(Store)
        record = state.exports[key]
        assert record.phase == :finishing
        assert record.helper.manifest.state == :ready
        assert record.helper.finalizer_outcome.status == :succeeded
        assert record.terminal.pid == filesystem
        assert map_size(filesystem_actors_for_run(state, key)) == 1
        manifest_path = Path.join([c.root, "archive", "manifest.json"])
        manifest = File.read!(manifest_path)
        assert Jason.decode!(manifest)["resources"] == []

        assert {:ok, %{state: :finalizing, ready?: false, running?: true}} =
                 Crawler.Export.Client.status(opts)

        assert Crawler.running?(opts)
        if kind == :run, do: StoreInspection.expire_run(opts)
        wait(fn -> assert(not Authority.execution_current?(owned.execution_lease)) end)
        await_deadline_expiry(kind, opts, owned)

        expired = :sys.get_state(Store)
        assert Crawler.Store.State.generation(expired, opts.scope) == opts.generation
        assert expired.exports[key].helper.manifest.state == :ready
        assert expired.exports[key].terminal.nonce == record.terminal.nonce
        assert expired.exports[key].terminal.pid == record.terminal.pid
        assert filesystem_actors_for_run(expired, key) == filesystem_actors_for_run(state, key)
        assert Process.alive?(filesystem)
        assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
        refute Authority.execution_current?(owned.execution_lease)
        refute Authority.export_writable?(opts.scope, opts.generation, opts.queue)
        assert File.read!(manifest_path) == manifest

        assert {:ok, %{state: :finalizing, ready?: false}} = Crawler.Export.Client.status(opts)
        assert :erlang.resume_process(filesystem)

        wait(fn ->
          assert(
            match?({:ok, %{state: :ready, ready?: true}}, Crawler.Export.Client.status(opts))
          )
        end)

        assert File.read!(manifest_path) == manifest
        assert Enum.sort(File.ls!(c.root)) == [".crawler-fs-claims", "archive"]
        assert Crawler.FilesystemHelpers.staging(c.root) == []
        complete = :sys.get_state(Store)
        assert complete.exports[key].filesystem == nil
        assert complete.exports[key].terminal.result == {:ok, :promoted}
        assert complete.exports[key].terminal.down?
        assert filesystem_actors_for_run(complete, key) == %{}
        assert StoreInspection.target_outcome(closed.target_handle).status == :succeeded
        refute Authority.execution_current?(owned.execution_lease)
        refute Authority.export_writable?(opts.scope, opts.generation, opts.queue)
      after
        if Process.info(filesystem, :status) == {:status, :suspended},
          do: :erlang.resume_process(filesystem)
      end
    end
  end

  test "the exact publication acknowledgment survives disposal before its observer resumes", c do
    opts =
      rejected_target(Map.merge(c.opts, %{attempt_timeout: @attempt_expiry, run_timeout: 10_000}))

    assert {:ok, closed} = close_export(opts)
    parent = self()

    task =
      Task.async(fn ->
        result =
          finalize(opts, closed, fn filesystem, owned ->
            send(parent, {:publication_observer_held, filesystem.filesystem, owned, self()})

            receive do
              :start_commit -> :ok
            end
          end)

        {:messages, messages} = Process.info(self(), :messages)
        {result, messages}
      end)

    assert_receive {:publication_observer_held, filesystem, owned, executor}
    assert :erlang.suspend_process(filesystem)

    try do
      assert :erlang.suspend_process(task.pid)
      send(executor, :start_commit)

      wait(fn ->
        assert(
          match?(%{status: :succeeded}, StoreInspection.target_outcome(closed.target_handle))
        )
      end)

      key = {opts.scope, opts.generation}
      state = :sys.get_state(Store)
      assert state.exports[key].phase == :finishing
      assert {:ok, %{state: :finalizing, ready?: false}} = Crawler.Export.Client.status(opts)
      assert Crawler.running?(opts)
      manifest_path = Path.join([c.root, "archive", "manifest.json"])
      manifest = File.read!(manifest_path)
      owner = Process.whereis(Store)

      publication =
        {:crawler_export_published, owner, closed.target_handle, closed.epoch, closed.close_token}

      assert {:messages, messages} = Process.info(task.pid, :messages)
      assert publication in messages

      other_close =
        {:crawler_export_published, owner, closed.target_handle, closed.epoch, make_ref()}

      send(task.pid, other_close)

      wait(fn ->
        assert(Crawler.Deadline.check(owned.crawler_deadline) == {:error, {:deadline, :attempt}})
      end)

      assert :ok = Store.dispose_scope(opts.scope, opts.generation)

      replacement =
        rejected_target(%{c.opts | save_to: Path.join(c.root, "replacement")})

      refute replacement.generation == opts.generation
      replacement_key = {replacement.scope, replacement.generation}
      replacement_record = :sys.get_state(Store).exports[replacement_key]
      assert {:ok, %{state: :admitting}} = Crawler.Export.Client.status(replacement)
      assert {:error, :stale} = Crawler.Export.Client.status(opts)
      assert :erlang.resume_process(filesystem)

      wait(fn ->
        current = :sys.get_state(Store)

        not Map.has_key?(current.exports, key) and
          assert(
            not Map.has_key?(current.scheduler.frontier.jobs, closed.target_handle) and
              filesystem_actors_for_run(current, key) == %{}
          )
      end)

      assert StoreInspection.target_outcome(closed.target_handle) == nil
      assert Process.info(task.pid, :status) == {:status, :suspended}
      assert File.read!(manifest_path) == manifest
      assert :sys.get_state(Store).exports[replacement_key] == replacement_record
      assert :erlang.resume_process(task.pid)
      assert {{:ok, :committed}, remaining} = Task.await(task, 5000)
      assert other_close in remaining
      refute publication in remaining
      assert StoreInspection.target_outcome(closed.target_handle) == nil
      assert {:error, :stale} = Crawler.Export.Client.status(opts)
      assert {:ok, %{state: :admitting}} = Crawler.Export.Client.status(replacement)
      assert :sys.get_state(Store).exports[replacement_key] == replacement_record
      assert File.read!(manifest_path) == manifest
      refute Authority.execution_current?(owned.execution_lease)
    after
      if Process.info(filesystem, :status) == {:status, :suspended},
        do: :erlang.resume_process(filesystem)

      if Process.info(task.pid, :status) == {:status, :suspended},
        do: :erlang.resume_process(task.pid)
    end
  end

  defp await_deadline_expiry(:attempt, _opts, owned) do
    wait(fn ->
      assert(Crawler.Deadline.check(owned.crawler_deadline) == {:error, {:deadline, :attempt}})
    end)
  end

  defp await_deadline_expiry(:run, opts, _owned) do
    wait(fn ->
      assert(
        match?(
          %{outcome: {:limited, {:deadline, :run}}, run_timer: nil},
          :sys.get_state(Store).scopes[opts.scope]
        )
      )
    end)

    assert {:ok, %{state: :limited, reported_limit: {:deadline, :run}}} =
             Crawler.run_status(opts)
  end

  defp hold_queued_cleanup(filesystem) do
    parent = self()
    hook = make_ref()

    callback = fn
      :armed, {:in, {:crawler_filesystem_terminate, _owner, nonce, :finish}}, _ ->
        send(parent, {:queued_cleanup_held, self(), nonce})

        receive do
          {:release_queued_cleanup, ^hook} -> :held
        end

      state, _event, _name ->
        state
    end

    assert :ok = :sys.install(filesystem, {hook, callback, :armed})
    hook
  end

  defp assert_paused_publication(opts, phase) do
    assert {:paused, _, _} = OPQ.info(opts.queue)

    for status <- [Crawler.export_status(opts), Crawler.Export.Client.status(opts, true)] do
      assert {:ok, %{state: ^phase, paused?: true, running?: false} = public} = status
      assert public.ready? == (phase == :ready)
    end

    refute Crawler.running?(opts)
  end

  defp published_files(opts) do
    manifest = File.read!(Path.join(opts.save_to, "manifest.json"))

    resources =
      Enum.map(Jason.decode!(manifest)["resources"], fn resource ->
        {resource["path"], File.read!(Path.join(opts.save_to, resource["path"]))}
      end)

    Map.new([{"manifest.json", manifest} | resources])
  end
end

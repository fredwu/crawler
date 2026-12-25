defmodule Crawler.Export.CustodyTest do
  # Sync: the tests suspend real filesystem actors and read the global Store ledger.
  use ExUnit.Case, async: true

  import Crawler.TestHelpers, only: [wait: 1]

  alias Crawler.Execution
  alias Crawler.Export.Runtime
  alias Crawler.Export.StagedIO
  alias Crawler.StageHelpers
  alias Crawler.Store
  alias Crawler.Store.Holds
  alias Crawler.Store.Resources

  @body "custody fixture body"

  setup do
    root =
      Path.join(
        Crawler.TestHelpers.physical_tmp(),
        "custody-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    scope = make_ref()

    on_exit(fn ->
      Store.dispose_scope(scope)
      File.rm_rf!(root)
    end)

    %{root: root, scope: scope}
  end

  test "executor death during a write to a suspended filesystem keeps custody until it completes",
       c do
    {task, writer} = start_writer(c, :write)
    filesystem = writer.filesystem
    monitor = Process.monitor(filesystem)
    assert :erlang.suspend_process(filesystem)

    try do
      send(writer.executor, {writer.barrier, :go})
      wait(fn -> assert(stage_queued?(filesystem, writer.executor)) end)
      assert held?(writer.payload)

      kill(task, writer.executor)
      wait(fn -> assert(export_state(c, writer) == :failed) end)
      assert Process.alive?(filesystem)
      assert held?(writer.payload)
      refute File.exists?(Path.join(c.root, "archive"))
    after
      :erlang.resume_process(filesystem)
    end

    assert_receive {:DOWN, ^monitor, :process, ^filesystem, _}, 5000
    wait(fn -> assert(not held?(writer.payload)) end)
    refute File.exists?(Path.join(c.root, "archive"))
    assert staging(c.root) == []
  end

  test "executor death before it enqueues a write releases the charge after verified shutdown",
       c do
    {task, writer} = start_writer(c, :reserve_only)
    filesystem = writer.filesystem
    monitor = Process.monitor(filesystem)
    send(writer.executor, {writer.barrier, :go})
    assert_receive {:custody, executor}, 5000
    assert executor == writer.executor
    assert held?(writer.payload)
    assert :erlang.suspend_process(filesystem)

    try do
      kill(task, writer.executor)
      wait(fn -> assert(export_state(c, writer) == :failed) end)
      assert held?(writer.payload)
    after
      :erlang.resume_process(filesystem)
    end

    assert_receive {:DOWN, ^monitor, :process, ^filesystem, _}, 5000
    wait(fn -> assert(not held?(writer.payload)) end)
    assert staging(c.root) == []
  end

  test "a write that outlives its executor deadline is not refunded while it can still run", c do
    {task, writer} = start_writer(c, :write)
    filesystem = writer.filesystem
    monitor = Process.monitor(filesystem)
    assert :erlang.suspend_process(filesystem)

    try do
      send(writer.executor, {writer.barrier, :go})
      wait(fn -> assert(stage_queued?(filesystem, writer.executor)) end)
      assert held?(writer.payload)

      # What the observer of an execution does at its deadline.
      assert :ok = Store.expire_execution(writer.executor)
      kill(task, writer.executor)
      wait(fn -> assert(export_state(c, writer) in [:failed, :limited]) end)
      assert Process.alive?(filesystem)
      assert held?(writer.payload)
    after
      :erlang.resume_process(filesystem)
    end

    assert_receive {:DOWN, ^monitor, :process, ^filesystem, _}, 5000
    wait(fn -> assert(not held?(writer.payload)) end)
  end

  test "retiring a shared source defers its Store hold until the suspended write ends", c do
    plug = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.resp(200, @body)
    end

    {task, writer} = start_writer(c, :write_source, req_options: [plug: plug])
    filesystem = writer.filesystem
    source = writer.payload
    monitor = Process.monitor(filesystem)
    assert Holds.count(:sys.get_state(Store).holds, source, :source) == 1
    assert :erlang.suspend_process(filesystem)

    try do
      send(writer.executor, {writer.barrier, :go})
      wait(fn -> assert(stage_queued?(filesystem, writer.executor)) end)
      [custody] = Map.values(:sys.get_state(Store).exports[writer.run].custody)
      assert %{created: [], shared: [^source]} = custody

      kill(task, writer.executor)
      Store.dispose_scope(c.scope)
      wait(fn -> assert Holds.count(:sys.get_state(Store).holds, source, :source) == 0 end)

      wait(fn -> refute Map.has_key?(:sys.get_state(Store).resource_monitors, writer.executor) end)

      state = :sys.get_state(Store)
      assert Process.alive?(filesystem)
      assert Holds.custody?(state.holds, source)
      refute Holds.held?(state.holds, source)
      assert MapSet.member?(state.holds.deferred, source)
      assert Map.keys(state.resources.receipts[source].holders) == [Process.whereis(Store)]
    after
      :erlang.resume_process(filesystem)
    end

    assert_receive {:DOWN, ^monitor, :process, ^filesystem, _}, 5000
    wait(fn -> assert Resources.receipt(:sys.get_state(Store).resources, source) == nil end)
    refute MapSet.member?(:sys.get_state(Store).holds.deferred, source)
  end

  # Both executions share one response, which the first one fetched and has not
  # staged yet. The Store's hold on it is of that execution.
  test "an execution can stage a source before the one that fetched it", c do
    plug = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.resp(200, @body)
    end

    req_options = [plug: plug]
    {first, fetched} = start_writer(c, :write_source, req_options: req_options)

    # Another referrer is another interpretation of the same response.
    other = [req_options: req_options, referrer_url: "https://example.test/other"]
    {second, writer} = start_writer(c, :write_source, other)

    assert writer.payload == fetched.payload
    assert writer.executor != fetched.executor
    send(writer.executor, {writer.barrier, :go})
    assert_receive {:write_result, {:ok, operation}}, 5000
    assert is_reference(operation)
    assert Task.await(second, 5000) == :ok

    # The end of the write leaves the hold to the response that the run published.
    assert Holds.count(:sys.get_state(Store).holds, writer.payload, :export) == 0
    assert held?(writer.payload)
    kill(first, fetched.executor)
  end

  test "a completed write settles custody", c do
    {task, writer} = start_writer(c, :write)
    send(writer.executor, {writer.barrier, :go})
    assert_receive {:write_result, {:ok, operation}}, 5000
    assert is_reference(operation)
    refute held?(writer.payload)
    assert Task.await(task, 5000) == :ok
  end

  defp start_writer(c, mode, extra \\ []) do
    controller = self()
    barrier = make_ref()

    task =
      Task.async(fn ->
        opts =
          %{
            scope: c.scope,
            url: "https://example.test/custody.bin",
            respect_robots: false,
            save_to: Path.join(c.root, "archive")
          }
          |> Map.merge(Map.new(extra))
          |> Crawler.Options.assign_defaults()
          |> Store.bind_run()

        Execution.run_job(opts, fn admitted ->
          Execution.run(admitted, &writer(&1, controller, barrier, mode))
        end)
      end)

    assert_receive {^barrier, writer}, 5000
    {task, writer}
  end

  defp writer(opts, controller, barrier, mode) do
    {:ok, export} = Crawler.Export.Client.context(opts)
    {:ok, fs} = Crawler.Export.Client.filesystem(opts, export.epoch)
    runtime = Runtime.new(opts, export.epoch, export.job, fs)
    backing = backing(opts, mode)
    overlap = committed(opts, :snapshot, 0)
    credit = %{retained: [], backing: [backing], overlap: overlap, unavailable: 0}
    {:ok, funding} = Store.resource_funding(opts, credit)

    send(
      controller,
      {barrier,
       %{
         barrier: barrier,
         executor: self(),
         filesystem: fs.filesystem,
         payload: backing,
         run: {opts.scope, opts.generation},
         opts: Map.drop(opts, [:execution_lease, :crawler_deadline, :scheduler_claim])
       }}
    )

    receive do
      {^barrier, :go} -> :ok
    end

    case mode do
      mode when mode in [:write, :write_source] ->
        result =
          StageHelpers.stage_source(runtime, "custody.bin", @body, make_ref(), :borrowed, funding)

        send(controller, {:write_result, result})

      :reserve_only ->
        {:ok, plan} = StagedIO.plan_source("custody.bin", @body, make_ref(), :borrowed)
        :ok = Crawler.Export.Client.write(opts, export.epoch, make_ref(), plan, credit, nil)
        send(controller, {:custody, self()})
        receive do: (:never -> :ok)
    end

    :ok
  end

  defp backing(opts, :write_source) do
    {:ok, response} = Crawler.Fetcher.control_request(opts)
    Req.Response.get_private(response, :crawler_response_receipt)
  end

  defp backing(opts, _mode), do: committed(opts, :source, byte_size(@body))

  defp committed(opts, kind, bytes) do
    {:ok, receipt} = Store.reserve_resource(opts, kind, bytes)
    :ok = Store.commit_resource(receipt, bytes)
    receipt
  end

  defp kill(task, executor) do
    # The task can exit with the executor's reason before it is shut down.
    Process.unlink(task.pid)
    monitor = Process.monitor(executor)
    Process.exit(executor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^executor, :killed}
    Task.shutdown(task, :brutal_kill)
  end

  defp held?(receipt) do
    case Resources.receipt(:sys.get_state(Store).resources, receipt) do
      %{holders: holders} -> Map.has_key?(holders, Process.whereis(Store))
      nil -> false
    end
  end

  defp export_state(_c, writer) do
    case Crawler.Export.Client.status(writer.opts) do
      {:ok, %{state: state}} -> state
      other -> other
    end
  end

  defp stage_queued?(filesystem, executor) do
    {:messages, messages} = Process.info(filesystem, :messages)

    Enum.any?(messages, fn
      {:"$gen_call", {^executor, _}, {:stage, _, :source, "custody.bin", _}} -> true
      _ -> false
    end)
  end

  defp staging(root), do: File.ls!(root) -- [".crawler-fs-claims"]
end

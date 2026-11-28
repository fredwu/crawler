defmodule Crawler.Export.CustodyTest do
  # Sync: the tests suspend real filesystem actors and read the global Store ledger.
  use ExUnit.Case, async: false

  alias Crawler.Execution
  alias Crawler.Export.Runtime
  alias Crawler.Export.StagedIO
  alias Crawler.Store
  alias Crawler.Store.Resources

  @body "custody fixture body"

  setup do
    {tmp, 0} = System.cmd("pwd", ["-P"], cd: System.tmp_dir!())
    root = Path.join(String.trim(tmp), "custody-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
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
      assert eventually(fn -> stage_queued?(filesystem, writer.executor) end)
      assert held?(writer.payload)

      kill(task, writer.executor)
      assert eventually(fn -> export_state(c, writer) == :failed end)
      assert Process.alive?(filesystem)
      assert held?(writer.payload)
      refute File.exists?(Path.join(c.root, "archive"))
    after
      :erlang.resume_process(filesystem)
    end

    assert_receive {:DOWN, ^monitor, :process, ^filesystem, _}, 5000
    assert eventually(fn -> not held?(writer.payload) end)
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
      assert eventually(fn -> export_state(c, writer) == :failed end)
      assert held?(writer.payload)
    after
      :erlang.resume_process(filesystem)
    end

    assert_receive {:DOWN, ^monitor, :process, ^filesystem, _}, 5000
    assert eventually(fn -> not held?(writer.payload) end)
    assert staging(c.root) == []
  end

  test "a write that outlives its executor deadline is not refunded while it can still run", c do
    {task, writer} = start_writer(c, :write, attempt_timeout: 1_500)
    filesystem = writer.filesystem
    monitor = Process.monitor(filesystem)
    assert :erlang.suspend_process(filesystem)

    try do
      send(writer.executor, {writer.barrier, :go})
      assert eventually(fn -> stage_queued?(filesystem, writer.executor) end)
      assert held?(writer.payload)

      # Either the bounded call times out or the Store expires the executor first.
      assert Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
      assert eventually(fn -> export_state(c, writer) in [:failed, :limited] end)
      assert Process.alive?(filesystem)
      assert held?(writer.payload)
    after
      :erlang.resume_process(filesystem)
    end

    assert_receive {:DOWN, ^monitor, :process, ^filesystem, _}, 5000
    assert eventually(fn -> not held?(writer.payload) end)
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
    backing = committed(opts, :source, byte_size(@body))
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
      :write ->
        result =
          Runtime.stage_source(runtime, "custody.bin", @body, make_ref(), :borrowed, funding)

        send(controller, {:write_result, result})

      :reserve_only ->
        {:ok, plan} = StagedIO.plan_source("custody.bin", @body, make_ref(), :borrowed)
        :ok = Crawler.Export.Client.write(opts, export.epoch, make_ref(), plan, credit)
        send(controller, {:custody, self()})
        receive do: (:never -> :ok)
    end

    :ok
  end

  defp committed(opts, kind, bytes) do
    {:ok, receipt} = Store.reserve_resource(opts, kind, bytes)
    :ok = Store.commit_resource(receipt, bytes)
    receipt
  end

  defp kill(task, executor) do
    monitor = Process.monitor(executor)
    Process.exit(executor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^executor, :killed}, 2000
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

  defp eventually(callback, attempts \\ 400)
  defp eventually(callback, 0), do: callback.()

  defp eventually(callback, attempts) do
    callback.() ||
      receive do
      after
        5 -> eventually(callback, attempts - 1)
      end
  end
end

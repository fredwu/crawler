defmodule Crawler.QuietVM do
  @moduledoc false

  # Runs the tests of a module that measure the heap or the reductions of a process in
  # a VM of their own. When a literal area is released, because a persistent term
  # changed or code was purged, the VM can give any process an empty old heap of the
  # size of that area. It counts as the heap of that process, also toward
  # `max_heap_size`. The process is also collected for it, and a collection costs up to
  # 4,000 reductions. Tests that run at the same time, and the compiler, release such
  # areas.

  # A new process with this heap is hardly collected while its work is counted.
  @counted_heap 1_000_000
  @counted_runs 3

  defmacro __using__(_options) do
    quote do
      @after_compile Crawler.QuietVM
      import Crawler.QuietVM, only: [quiet_test: 2]

      setup_all do
        vm = Crawler.QuietVM.start(__MODULE__)
        on_exit(fn -> Crawler.QuietVM.stop(vm) end)
        {:ok, quiet_vm: vm}
      end
    end
  end

  @doc "A test whose body runs in the other VM."
  defmacro quiet_test(name, do: body) do
    quote do
      test unquote(name), %{quiet_vm: vm} do
        Crawler.QuietVM.run(vm, fn -> unquote(body) end)
      end
    end
  end

  # A test file has no object code that the other VM could load.
  def __after_compile__(env, bytecode),
    do: Application.put_env(:crawler_quiet_vm, env.module, bytecode)

  @doc "Another VM with the code paths of this one."
  def boot do
    paths = for path <- :code.get_path(), path != ~c".", arg <- [~c"-pa", path], do: arg
    args = [~c"-kernel", ~c"logger_level", ~c"none", ~c"+S", ~c"2:2", ~c"+sbwt", ~c"none" | paths]

    {:ok, vm, _node} =
      :peer.start(%{
        connection: :standard_io,
        shutdown: :close,
        args: args,
        wait_boot: 60_000
      })

    vm
  end

  def start(module) do
    vm = boot()
    {:ok, _started} = :peer.call(vm, Application, :ensure_all_started, [:ex_unit], :infinity)
    bytecode = Application.fetch_env!(:crawler_quiet_vm, module)
    :ok = :peer.call(vm, __MODULE__, :prepare, [module, bytecode, environment()], :infinity)
    vm
  end

  # The peer halts, because an orderly `:init.stop/0` takes a second and the peer
  # has nothing to save. `:peer.stop/1` is only the last resort: it closes the pipe
  # abruptly, which triggers `erl_child_setup` EPIPE noise on teardown.
  def stop(vm) do
    ref = Process.monitor(vm)
    :peer.cast(vm, :erlang, :halt, [0])

    receive do
      {:DOWN, ^ref, :process, ^vm, _reason} ->
        :ok
    after
      5_000 ->
        Process.demonitor(ref, [:flush])
        force_stop(vm)
    end
  end

  @doc "Kills the operating system process of the VM, which then cleans up nothing."
  def kill(vm) do
    monitor = Process.monitor(vm)
    pid = :peer.call(vm, :os, :getpid, [])
    {_output, 0} = System.cmd("kill", ["-KILL", List.to_string(pid)])
    receive do: ({:DOWN, ^monitor, :process, ^vm, _reason} -> :ok)
  end

  defp force_stop(vm) do
    :peer.stop(vm)
  catch
    :exit, _reason -> :ok
  end

  @doc "The settings of this VM that the tests in another one need."
  def environment do
    timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)
    crawler_env = Keyword.delete(Application.get_all_env(:crawler), :default_modules)

    [
      crawler: crawler_env,
      ex_unit: [assert_receive_timeout: timeout],
      logger: [backends: [], default_handler: false]
    ]
  end

  def prepare(module, bytecode, environment) do
    _ = :logger.remove_handler(:default)
    Application.load(:crawler)
    Application.put_all_env(environment)
    {:ok, _started} = Application.ensure_all_started(:crypto)
    load_modules()
    {:module, ^module} = :code.load_binary(module, ~c"nofile", bytecode)
    :ok
  end

  @doc """
  Loads what the tests use. A module that is loaded later would do so in a process that
  is measured, or that has a limit, which it can exceed on a loaded machine.
  """
  def load_modules do
    for app <-
          [:crawler, :ex_unit, :elixir, :logger, :stdlib, :kernel, :crypto] ++
            Application.spec(:crawler, :applications) do
      Application.load(app)
      :code.ensure_modules_loaded(Application.spec(app, :modules) || [])
    end
  end

  def run(vm, fun) do
    case :peer.call(vm, __MODULE__, :capture, [fun], :infinity) do
      {:ok, result} -> result
      {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  @doc """
  The result of the work and its reductions, in the process of the caller. What was
  done before it is collected first, so its collection does not count as this work.
  """
  def reductions(work) do
    :erlang.garbage_collect()
    {:reductions, start} = Process.info(self(), :reductions)
    result = work.()
    {:reductions, stop} = Process.info(self(), :reductions)
    {stop - start, result}
  end

  @doc """
  The lowest counts of some runs, each in a new process. `count` returns a map of
  counts. A collection can only add to them.
  """
  def lowest(count) do
    1..@counted_runs
    |> Enum.map(fn _run -> counted(count) end)
    |> Enum.reduce(&Map.merge(&1, &2, fn _key, left, right -> min(left, right) end))
  end

  defp counted(count) do
    {pid, monitor} =
      :erlang.spawn_opt(fn -> exit({:counted, count.()}) end, [
        :monitor,
        min_heap_size: @counted_heap
      ])

    receive do
      {:DOWN, ^monitor, :process, ^pid, {:counted, counts}} -> counts
      {:DOWN, ^monitor, :process, ^pid, reason} -> exit(reason)
    end
  end

  def capture(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end
end

defmodule Crawler.OwnVM do
  @moduledoc """
  Runs the tests of a module in a VM of its own, so a module that needs the whole
  Store, its supervisor, or the application environment can run beside others.

  `use Crawler.OwnVM` replaces `use ExUnit.Case, async: false`, and `case:` names another
  template than `ExUnit.Case`. The other VM loads the same file and runs its tests there
  with ExUnit, one after another. Here, each test only asks for its result: its body and
  its setup run in the other VM.
  """

  alias Crawler.QuietVM

  @here {__MODULE__, :here}

  defmodule Results do
    @moduledoc false
    use GenServer

    @impl true
    def init(_options), do: {:ok, Process.whereis(Crawler.OwnVM)}

    @impl true
    def handle_cast({:test_finished, %ExUnit.Test{state: {:excluded, _}}}, caller),
      do: {:noreply, caller}

    def handle_cast({:test_finished, test}, caller) do
      send(caller, {:own_vm_result, test.name, test.state, test.logs})
      {:noreply, caller}
    end

    # A `setup_all` that failed.
    def handle_cast({:module_finished, %{state: {:failed, _} = state}}, caller) do
      send(caller, {:own_vm_result, :module, state, ""})
      {:noreply, caller}
    end

    def handle_cast(_event, caller), do: {:noreply, caller}
  end

  defmacro __using__(options) do
    template = Keyword.get(options, :case, ExUnit.Case)

    if here?() do
      quote do: use(unquote(template), async: false)
    else
      quote do
        use unquote(template), async: true
        import ExUnit.Case, except: [test: 2, test: 3]
        import ExUnit.Callbacks, except: [setup: 1, setup: 2, setup_all: 1, setup_all: 2]
        import Crawler.OwnVM, only: [test: 2, test: 3, setup: 1, setup: 2]

        ExUnit.Callbacks.setup_all do
          vm = Crawler.OwnVM.start(__ENV__.file)
          on_exit(fn -> Crawler.OwnVM.stop(vm) end)
          {:ok, own_vm: vm}
        end
      end
    end
  end

  defmacro test(name, context \\ quote(do: _), contents)

  defmacro test(name, context, do: body) do
    quote line: __CALLER__.line do
      # The other VM ends a test that takes too long, and only then is it free again.
      @tag timeout: :infinity
      ExUnit.Case.test unquote(name), own_vm_context do
        Crawler.OwnVM.run(own_vm_context, fn unquote(context) -> unquote(body) end)
      end
    end
  end

  # Compiled, so that what it uses counts as used, and not run.
  defmacro setup(do: body),
    do: quote(do: ExUnit.Callbacks.setup(do: Crawler.OwnVM.skip(fn -> unquote(body) end)))

  defmacro setup(callback) when is_atom(callback) do
    quote do
      ExUnit.Callbacks.setup(do: Crawler.OwnVM.skip(&(unquote(Macro.var(callback, nil)) / 1)))
    end
  end

  defmacro setup(context, do: body) do
    quote do
      ExUnit.Callbacks.setup(do: Crawler.OwnVM.skip(fn unquote(context) -> unquote(body) end))
    end
  end

  def skip(_callback), do: :ok

  @doc "Whether this is the other VM."
  def here?, do: :persistent_term.get(@here, false)

  def start(file) do
    vm = QuietVM.boot()
    :ok = :peer.call(vm, __MODULE__, :prepare, [file, QuietVM.environment()], :infinity)
    vm
  end

  def stop(vm), do: QuietVM.stop(vm)

  def prepare(file, environment) do
    _ = :logger.remove_handler(:default)
    :persistent_term.put(@here, true)
    # An application that is loaded later has its own settings again.
    for app <- [:ex_unit, :crawler, :logger], do: Application.load(app)
    Application.put_all_env(environment)
    {:ok, _started} = Application.ensure_all_started(:crawler)
    QuietVM.load_modules()

    ExUnit.start(autorun: false, formatters: [Results], capture_log: true, exclude: [:test])
    Code.require_file(file)
    # The modules that the file added, whose tests run when they are asked for.
    ExUnit.run()
    :ok
  end

  def run(%{own_vm: vm, module: module, test: test}, _body) do
    case :peer.call(vm, __MODULE__, :result, [module, test], :infinity) do
      {nil, _logs} ->
        :ok

      {{:failed, [{kind, reason, stacktrace} | _]}, logs} ->
        if logs != "", do: :logger.error("In the other VM:\n" <> logs)
        raise_failure(kind, reason, stacktrace)
    end
  end

  def result(module, test) do
    Process.register(self(), __MODULE__)
    ExUnit.configure(include: [test: test])
    ExUnit.run([module])
    Process.unregister(__MODULE__)

    receive do
      {:own_vm_result, _name, state, logs} -> {state, logs}
    after
      0 -> {{:failed, [{:exit, {:no_result, test}, []}]}, ""}
    end
  end

  defp raise_failure({:EXIT, _pid}, reason, stacktrace),
    do: :erlang.raise(:exit, reason, stacktrace)

  defp raise_failure(kind, reason, stacktrace), do: :erlang.raise(kind, reason, stacktrace)
end

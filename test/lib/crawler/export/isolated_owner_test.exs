defmodule Crawler.Export.IsolatedOwnerTest do
  # Each case runs in a child VM with its own Store, so it shares no state with
  # this VM and can run beside other modules.
  use ExUnit.Case, async: true

  alias Crawler.Deadline
  alias Crawler.IsolatedOwnerHelpers

  @moduletag timeout: 120_000

  # A child VM boots the full code path before it runs its case.
  @watchdog 30_000
  @max_concurrency 2

  @cases [
    {"unproved cleanup keeps publication success and bounded recovery after disposal",
     Crawler.Store.ExportLifecycleTest, :unproved_cleanup_case,
     "../store/export_lifecycle_test.exs"},
    {"a killed retiring filesystem keeps its unproved recovery receipt and reserved credit",
     Crawler.Store.ExportLifecycleTest, :killed_retiring_filesystem_case,
     "../store/export_lifecycle_test.exs"},
    {"a live finalizer keeps its seal structural receipt across retirement and filesystem DOWN",
     Crawler.Export.RunnerTest, :seal_receipt_retirement_case, "runner_test.exs"},
    {"filesystem death settles custody, stops later writes, and keeps the recovery record",
     Crawler.Export.RuntimeTest, :filesystem_death_case, "runtime_test.exs"},
    {"owner death during a blocked write cleans up after that write and publishes nothing",
     Crawler.Export.RuntimeTest, :owner_death_case, "runtime_test.exs"}
  ]

  setup_all do
    root =
      Path.join(
        Crawler.TestHelpers.physical_tmp(),
        "crawler-isolated-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(root) end)

    results =
      @cases
      |> Task.async_stream(
        fn {_name, module, function, file} ->
          path = Path.expand(file, __DIR__)
          {function, run_case(root, module, function, path)}
        end,
        max_concurrency: @max_concurrency,
        timeout: :infinity,
        ordered: false
      )
      |> Map.new(fn {:ok, result} -> result end)

    %{results: results}
  end

  for {name, _module, function, _file} <- @cases do
    @function function

    test name, %{results: results} do
      case Map.fetch!(results, @function) do
        :ok -> :ok
        {:error, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      end
    end
  end

  defp run_case(root, module, function, path) do
    child = IsolatedOwnerHelpers.start(root, module, function, path, register_on_exit: false)
    deadline = Deadline.after_ms(@watchdog)

    try do
      assert :ok = IsolatedOwnerHelpers.await(child, deadline)
      :ok
    catch
      kind, reason -> {:error, kind, reason, __STACKTRACE__}
    after
      IsolatedOwnerHelpers.cleanup(child)
    end
  end
end

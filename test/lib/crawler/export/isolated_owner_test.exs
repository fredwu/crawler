defmodule Crawler.Export.IsolatedOwnerTest do
  # Each case runs in a child VM with its own Store, so it shares no state with
  # this VM and can run beside other modules.
  use ExUnit.Case, async: true

  alias Crawler.IsolatedOwnerHelpers

  # A child VM boots the full code path before it runs its case.
  @watchdog 30_000

  setup do
    root =
      Path.join(
        Crawler.TestHelpers.physical_tmp(),
        "crawler-isolated-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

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

  for {name, module, function, file} <- @cases do
    @module module
    @function function
    @file_path Path.expand(file, __DIR__)

    test name, c do
      child = IsolatedOwnerHelpers.start(c.root, @module, @function, @file_path)

      try do
        assert :ok = IsolatedOwnerHelpers.await(child, Crawler.Deadline.after_ms(@watchdog))
      after
        IsolatedOwnerHelpers.cleanup(child)
      end
    end
  end
end

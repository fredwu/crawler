defmodule Crawler.Export.EndingCreditTest do
  # Sync because the test calibrates against the Store-wide budget.
  use Crawler.TestCase, async: false

  import Crawler.ArchiveObservablesHelpers
  import Crawler.ManagedSnapshotHelpers, only: [ready_export: 1]

  test "every export ending releases its retained credit", c do
    prefix = serve_site(c.site)
    small = "#{prefix}/b"

    # The smallest Store-wide retained ceiling that still publishes this
    # archive; any credit an ending leaks makes the same archive fail again.
    ceiling = calibrate(c, small, 0, Crawler.Limits.defaults().max_retained_bytes)

    published = crawl(c, "#{prefix}/", archive_root())
    ready_export(published)
    Crawler.stop(published)

    limited = crawl(c, "#{prefix}/", archive_root(), max_manifest_bytes: 24_576)
    assert {:ok, %{state: :limited}} = terminal_export(limited)
    await_idle(limited)
    Crawler.stop(limited)

    taken = archive_root()
    File.mkdir_p!(taken)
    refused = crawl(c, small, taken)
    assert {:ok, %{state: :failed}} = terminal_export(refused)
    Crawler.stop(refused)

    Enum.each([published, limited, refused], &wait(fn -> assert staging(&1.save_to) == [] end))

    assert archive_state(c, small, ceiling) == :ready
  end

  defp calibrate(_c, _path, low, high) when high - low <= 16_384, do: high + 4_096

  defp calibrate(c, path, low, high) do
    middle = div(low + high, 2)

    if archive_state(c, path, middle) == :ready,
      do: calibrate(c, path, low, middle),
      else: calibrate(c, path, middle, high)
  end

  defp archive_state(c, path, ceiling) do
    root = archive_root()

    state =
      case start_crawl(c.url <> path, options(c, root, workers: 1, max_retained_bytes: ceiling)) do
        {:ok, opts} ->
          {:ok, %{state: state}} = terminal_export(opts)
          await_idle(opts)
          Crawler.stop(opts)
          state

        {:error, reason} ->
          reason
      end

    wait(fn -> assert staging(root) == [] end)
    state
  end
end

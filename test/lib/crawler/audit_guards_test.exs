defmodule Crawler.AuditGuardsTest do
  use ExUnit.Case, async: true

  alias Crawler.Export.Finalizer
  alias Crawler.Export.Manifest
  alias Crawler.HTMLSpans

  test "adversarial unmatched HTML closing tags scale linearly" do
    cases = [
      {"unmatched span", fn n -> duplicate("<div>", n) <> duplicate("</span>", n) end, &(2 * &1)},
      {"table-scoped p",
       fn n -> "<p><table>" <> duplicate("<div>", n) <> duplicate("</p>", n) end, &(2 * &1 + 2)}
    ]

    for {label, build, expected_count} <- cases do
      small = build.(1_500)
      large = build.(3_000)

      assert length(HTMLSpans.tags(small, attributes: false)) == expected_count.(1_500)
      assert length(HTMLSpans.tags(large, attributes: false)) == expected_count.(3_000)

      one = min_reductions(fn -> HTMLSpans.tags(small, attributes: false) end)
      two = min_reductions(fn -> HTMLSpans.tags(large, attributes: false) end)

      assert two / one <= 2.5,
             "expected linear scaling for #{label}, got #{Float.round(two / one, 2)}x " <>
               "(#{one} -> #{two})"
    end
  end

  test "Finalizer iodata manifest encoding scales linearly up to 4,000 references" do
    small = manifest_snapshot(2_000)
    large = manifest_snapshot(4_000)

    one = min_reductions(fn -> Finalizer.add_entries(Finalizer.entries(), small) end)
    two = min_reductions(fn -> Finalizer.add_entries(Finalizer.entries(), large) end)

    assert two / one <= 2.6,
           "expected near-linear manifest encoding scaling, got #{Float.round(two / one, 2)}x " <>
             "(#{one} -> #{two})"

    entries = Finalizer.add_entries(Finalizer.entries(), large)
    assert [{"root.html", _resource, references}] = entries.list
    assert length(Jason.decode!("[" <> references <> "]")) == 4_000
  end

  @tag :tmp_dir
  test "test_helper cleanup removes regular and hidden test/tmp entries while keeping .gitkeep",
       %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, ".gitkeep"), "")
    File.write!(Path.join(tmp_dir, "loose.txt"), "data")

    for dir <- ["regular-dir", ".crawler-fs-claims/claim-a", ".crawler-fs-stage-1"] do
      full = Path.join(tmp_dir, dir)
      File.mkdir_p!(full)
      File.write!(Path.join(full, "entry"), "payload")
    end

    Crawler.TestCleanup.clean_test_tmp(tmp_dir)
    assert File.ls!(tmp_dir) == [".gitkeep"]

    helper = File.read!(Path.join([File.cwd!(), "test", "test_helper.exs"]))
    assert helper =~ "ExUnit.after_suite(fn _result -> Crawler.TestCleanup.clean_all() end)"
  end

  defp duplicate(tag, count), do: String.duplicate(tag, count)

  defp manifest_snapshot(count) do
    edges =
      Map.new(1..count, fn index ->
        {{{:target, index}, "https://example.test/page-#{index}.html"}, index}
      end)

    %Manifest.Snapshot{
      id: "audit_guard_manifest",
      seal_token: :seal,
      artifacts: %{
        root: %{
          id: "root",
          path: "root.html",
          content_type: "text/html",
          url: "https://example.test/"
        }
      },
      targets: %{},
      edges: %{root: edges}
    }
  end

  defp min_reductions(fun) do
    1..3
    |> Enum.map(fn _run -> measure_reductions(fun) end)
    |> Enum.min()
  end

  defp measure_reductions(fun) do
    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          {:reductions, start} = Process.info(self(), :reductions)
          fun.()
          {:reductions, stop} = Process.info(self(), :reductions)
          exit({:measured, stop - start})
        end,
        [:monitor, min_heap_size: 500_000]
      )

    receive do
      {:DOWN, ^ref, :process, ^pid, {:measured, reductions}} -> reductions
      {:DOWN, ^ref, :process, ^pid, reason} -> exit(reason)
    end
  end
end

defmodule Crawler.AuditGuardsTraceTest do
  use ExUnit.Case, async: false

  alias Crawler.Export.Filesystem
  alias Crawler.FilesystemHelpers
  alias Crawler.TestHelpers
  alias Crawler.TraceHelpers

  test "Export.Filesystem caches current UID so id -u runs at most once across repeated calls" do
    root =
      Path.join(
        TestHelpers.physical_tmp(),
        "crawler-uid-guard-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    call = {System, :cmd, 2}
    TraceHelpers.count_calls(call)

    try do
      for index <- 1..5 do
        assert :ok = FilesystemHelpers.publish_file(root, "item-#{index}.txt", "body-#{index}")
      end

      assert TraceHelpers.counted_calls(call) <= 1
      assert is_integer(:persistent_term.get({Filesystem, :current_uid}, nil))
    after
      TraceHelpers.stop_counting(call)
    end
  end
end

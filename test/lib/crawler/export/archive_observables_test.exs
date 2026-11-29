defmodule Crawler.Export.ArchiveObservablesTest do
  # Characterizes managed archive lifecycles through public status, Store reads,
  # and archive files, so the export pipeline can change underneath them.
  # Sync because the retained-credit test calibrates against the global Store
  # budget.
  use Crawler.TestCase, async: false

  import Crawler.ManagedSnapshotHelpers

  alias Crawler.Store

  @claims ".crawler-fs-claims"

  test "a ready archive names every crawled page and leaves no staging behind", c do
    prefix = serve_site(c.site)
    root = archive_root()
    opts = crawl(c, "#{prefix}/", root)

    export = ready_export(opts)
    assert {:ok, %{state: :succeeded, terminal?: true}} = Crawler.run_status(opts)
    refute Crawler.running?(opts)
    assert {:ok, %{artifacts: artifacts, id: id}} = Crawler.export_status(opts)
    assert artifacts == length(export.manifest["resources"])
    assert export.manifest["id"] == id

    source = resource_for_url(export, c.url <> prefix <> "/")

    for path <- ["/a", "/b"] do
      url = c.url <> prefix <> path
      target = reference_target(export, source, url)
      assert_link_opens(export, source, target)
      assert read_resource(export, target) =~ Store.find_processed({url, opts.scope}).body
    end

    assert [%{"outcome" => "rejected", "target" => nil}] =
             Enum.filter(
               export.manifest["references"],
               &(&1["url"] == c.url <> prefix <> "/missing")
             )

    assert Enum.sort(File.ls!(root)) == ["manifest.json", "resources"]
    assert staging(root) == []
  end

  test "a published archive outlives its run and is not replaced by a later export", c do
    prefix = serve_site(c.site)
    root = archive_root()
    first = crawl(c, "#{prefix}/b", root)
    export = ready_export(first)
    manifest = File.read!(Path.join(root, "manifest.json"))

    assert :ok = Crawler.stop(first)
    assert Crawler.export_status(first) == {:error, :stale}
    assert File.read!(Path.join(root, "manifest.json")) == manifest
    assert read_resource(export, resource_for_url(export, c.url <> prefix <> "/b")) =~ "B"

    second = crawl(c, "#{prefix}/a", root)

    assert {:ok, %{state: :failed, reason: {:snapshot, :destination_exists}, ready?: false}} =
             terminal_export(second)

    assert File.read!(Path.join(root, "manifest.json")) == manifest
    wait(fn -> assert staging(root) == [] end)
  end

  test "stopping before publication cancels the export and removes its staging", c do
    prefix = "/held-#{System.unique_integer([:positive])}"
    parent = self()
    serve_page(c.site, "#{prefix}/", ~s(<a href="#{prefix}/slow">slow</a>))

    ReqTestSite.stub(c.site, "GET", "#{prefix}/slow", fn conn ->
      send(parent, {:held, self()})

      receive do
        :release -> html(conn, "slow")
      end
    end)

    root = archive_root()
    assert {:ok, opts} = start_crawl(c.url <> "#{prefix}/", options(c, root))
    assert_receive {:held, handler}, 5_000

    assert {:ok, %{state: :admitting, running?: true, ready?: false}} =
             Crawler.export_status(opts)

    assert Crawler.running?(opts)

    assert :ok = Crawler.stop(opts)

    assert {:ok, %{state: :cancelled, running?: false, ready?: false}} =
             Crawler.export_status(opts)

    send(handler, :release)

    wait(fn -> assert staging(root) == [] end)
    refute File.exists?(root)
    refute Crawler.running?(opts)
  end

  test "an export limit reports the limit, publishes nothing, and removes its staging", c do
    prefix = serve_site(c.site)
    root = archive_root()
    opts = crawl(c, "#{prefix}/", root, max_manifest_bytes: 24_576)

    assert {:ok, %{state: :limited, reason: {:limit, :max_manifest_bytes}, ready?: false}} =
             terminal_export(opts)

    await_idle(opts)

    assert {:ok,
            %{state: :limited, reported_limit: {:limit, :max_manifest_bytes}, terminal?: true}} =
             Crawler.run_status(opts)

    wait(fn -> assert staging(root) == [] end)
    refute File.exists?(root)
  end

  test "an archive of fifty small pages publishes under default limits", c do
    prefix = "/many-#{System.unique_integer([:positive])}"
    paths = for index <- 1..49, do: "#{prefix}/page-#{index}"
    serve_page(c.site, "#{prefix}/", Enum.map_join(paths, &~s(<a href="#{&1}">#{&1}</a>)))
    for path <- paths, do: serve_page(c.site, path, "page #{path}")
    # No Store page bodies: only the export's own retained credit is measured.
    opts = crawl(c, "#{prefix}/", archive_root(), store: nil)

    export = ready_export(opts)
    outcomes = Enum.frequencies(Enum.map(export.manifest["references"], & &1["outcome"]))
    assert outcomes == %{"succeeded" => 49}, inspect({outcomes, Crawler.run_status(opts)})

    assert length(export.manifest["resources"]) == 50
    source = resource_for_url(export, c.url <> prefix <> "/")

    for path <- Enum.take_random(paths, 5) do
      target = reference_target(export, source, c.url <> path)
      assert_link_opens(export, source, target)
      assert read_resource(export, target) =~ "page #{path}"
    end
  end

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

  defp crawl(c, path, root, extra \\ []) do
    assert {:ok, opts} = start_crawl(c.url <> path, options(c, root, extra))
    on_exit(fn -> Crawler.stop(opts) end)
    opts
  end

  defp options(c, root, extra \\ []) do
    Keyword.merge(
      [
        scope: unique_scope("archive-observables"),
        store: Store,
        save_to: root,
        req_options: c.req_options
      ],
      extra
    )
  end

  defp terminal_export(opts) do
    wait(fn ->
      assert {:ok, status} = Crawler.export_status(opts)
      assert status.state in [:ready, :failed, :limited, :cancelled]
      {:ok, status}
    end)
  end

  defp staging(root), do: File.ls!(Path.dirname(root)) -- [@claims, Path.basename(root)]

  defp archive_root do
    parent = tmp(unique_scope("archive-observables"))
    on_exit(fn -> File.rm_rf!(parent) end)
    Path.join(parent, "archive")
  end

  defp serve_site(site) do
    prefix = "/archive-#{System.unique_integer([:positive])}"

    serve_page(
      site,
      "#{prefix}/",
      ~s(<a href="#{prefix}/a">a</a><a href="#{prefix}/b">b</a><a href="#{prefix}/missing">m</a>)
    )

    serve_page(site, "#{prefix}/a", "A")
    serve_page(site, "#{prefix}/b", "B")

    ReqTestSite.stub(site, "GET", "#{prefix}/missing", &Plug.Conn.resp(&1, 404, "gone"))
    prefix
  end

  defp serve_page(site, path, body), do: ReqTestSite.stub(site, "GET", path, &html(&1, body))

  defp html(conn, body) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "text/html")
    |> Plug.Conn.resp(200, body)
  end
end

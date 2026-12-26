defmodule Crawler.Export.ArchiveObservablesTest do
  # Characterizes managed archive lifecycles through public status, Store reads,
  # and archive files, so the export pipeline can change underneath them.
  use Crawler.TestCase, async: true

  import Crawler.ArchiveObservablesHelpers
  import Crawler.ManagedSnapshotHelpers

  alias Crawler.Store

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

    # Stale when its staging has been removed already.
    case Crawler.export_status(opts) do
      {:ok, status} -> assert %{state: :cancelled, running?: false, ready?: false} = status
      status -> assert status == {:error, :stale}
    end

    send(handler, :release)

    wait(fn -> assert staging(root) == [] end)
    refute File.exists?(root)
    refute Crawler.running?(opts)
  end

  test "an export limit reports the limit, publishes nothing, and removes its staging", c do
    prefix = serve_site(c.site)
    root = archive_root()
    opts = crawl(c, "#{prefix}/", root, max_manifest_bytes: 12_288)

    assert {:ok, %{state: :limited, reason: {:limit, :max_manifest_bytes}, ready?: false}} =
             terminal_export(opts)

    # A limit ends the run at once, and the work that has begun ends after it.
    refute Crawler.running?(opts)
    limit = {:limit, :max_manifest_bytes}

    wait(fn ->
      assert {:ok, %{state: :limited, reported_limit: ^limit, terminal?: true}} =
               Crawler.run_status(opts)
    end)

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
end

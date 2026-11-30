defmodule Crawler.Export.ArchiveSizeTest do
  # Sync because it reads the Store-wide charge of exports.
  use ExUnit.Case, async: false

  import Crawler.ManagedSnapshotHelpers
  import Crawler.TestHelpers, only: [physical_tmp: 0, wait: 2]

  alias Crawler.Store

  # More than two batches of the finalizer.
  @pages 130
  # What a small page may charge to its archive's manifest, and the archive itself.
  @page_bytes 3_400
  @archive_bytes 32_768

  defmodule Site do
    @moduledoc false
    import Plug.Conn

    def init(pages), do: pages

    def call(%{request_path: "/"} = conn, pages) do
      links = Enum.map_join(1..pages, &~s(<a href="/page/#{&1}">#{&1}</a>))
      html(conn, "<html><body>#{links}</body></html>")
    end

    def call(%{path_info: ["page", n]} = conn, _pages),
      do: html(conn, "<html><p>page #{n}</p></html>")

    def call(conn, _pages), do: send_resp(conn, 404, "")

    defp html(conn, body),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, body)
  end

  setup do
    parent = Path.join(physical_tmp(), "size-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    %{root: Path.join(parent, "archive")}
  end

  test "an archive of many pages charges each page little, and releases it", c do
    {:ok, opts} =
      Crawler.crawl("http://size.test/",
        scope: make_ref(),
        save_to: c.root,
        max_manifest_bytes: @archive_bytes + @pages * @page_bytes,
        req_options: [plug: {Site, @pages}, retry: false]
      )

    on_exit(fn -> Crawler.stop(opts) end)
    %{manifest: manifest} = ready_export(opts)

    paths = Enum.map(manifest["resources"], & &1["path"])
    assert paths == Enum.sort(paths)
    files = Map.new(manifest["resources"], &{&1["url"], &1["path"]})

    for n <- 1..@pages do
      path = Path.join(c.root, files["http://size.test/page/#{n}"])
      assert File.read!(path) =~ "page #{n}<"
    end

    root = Enum.find(manifest["resources"], &(&1["url"] == "http://size.test/"))
    references = Enum.filter(manifest["references"], &(&1["from"] == root["id"]))
    assert Enum.map(references, & &1["edge"]) == Enum.to_list(0..(@pages - 1))

    assert Enum.map(references, & &1["url"]) ==
             Enum.map(1..@pages, &"http://size.test/page/#{&1}")

    assert Enum.all?(references, &(&1["outcome"] == "succeeded"))

    record = :sys.get_state(Store).exports[{opts.scope, opts.generation}]

    assert Enum.all?(record.target_contexts, fn {_, %{dispatch_context: kept}} -> is_nil(kept) end)

    assert record.helper.targets == %{}

    Crawler.stop(opts)
    run = {opts.scope, opts.generation}
    wait(5_000, fn -> refute Map.has_key?(:sys.get_state(Store).exports, run) end)
    Crawler.StoreInspection.assert_totals()
  end
end

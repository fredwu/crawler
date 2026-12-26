defmodule Crawler.Export.FilesystemLimitsTest do
  use ExUnit.Case, async: true

  import Crawler.TestHelpers

  @page "https://example.test/"
  @bodies %{
    "/" => ~s(<link rel="stylesheet" href="/app.css"><a href="/next">next</a>),
    "/app.css" => "body { color: green }",
    "/next" => "<p>next</p>"
  }

  # The first ones stop the first file, the others a later one or the publication.
  for {option, values} <- [
        max_staged_bytes: [1, 200],
        max_file_bytes: [1, 40],
        max_staged_metadata_bytes: [1, 2_000],
        max_files: [1, 5],
        max_fs_entries: [3, 6, :last],
        max_fs_journal_bytes: [1, 4_500]
      ],
      value <- values do
    test "#{option}: #{inspect(value)} ends the archive as limited" do
      option = unquote(option)
      value = if unquote(value) == :last, do: entries(), else: unquote(value)
      root = tmp(unique_scope("filesystem-limits"))
      on_exit(fn -> remove(root) end)

      opts = crawl(root, [{option, value}])
      assert %{state: :limited, reason: {:limit, ^option}, ready?: false} = ended(opts)
      refute File.exists?(opts.save_to)
      wait(fn -> assert Crawler.FilesystemHelpers.staging(root) == [] end)
    end
  end

  # What the whole archive needs in the journal, apart from its publication.
  defp entries do
    root = tmp(unique_scope("filesystem-limits"))
    on_exit(fn -> remove(root) end)
    opts = crawl(root, [])
    assert %{state: :ready} = ended(opts)
    {:ok, receipt} = Crawler.Export.Filesystem.Record.load(root, claim(root), uid(root))
    {:ok, steps} = Crawler.Export.Filesystem.Journal.read(receipt)
    length(steps.entries) + 3
  end

  defp claim(root), do: Path.join(root, ".crawler-fs-claims/archive")
  defp uid(root), do: File.stat!(root).uid

  defp crawl(root, limits) do
    options = [
      scope: unique_scope("filesystem-limits"),
      save_to: Path.join(root, "archive"),
      assets: ["css"],
      workers: 1,
      respect_robots: false,
      req_options: [plug: &respond/1, retry: false]
    ]

    {:ok, opts} = Crawler.crawl(@page, options ++ limits)
    on_exit(fn -> Crawler.stop(opts) end)
    opts
  end

  defp ended(opts) do
    wait(fn ->
      assert {:ok, %{running?: false} = status} = Crawler.export_status(opts)
      assert status.state in [:ready, :failed, :limited]
      status
    end)
  end

  defp respond(conn) do
    type = if conn.request_path == "/app.css", do: "text/css", else: "text/html"
    body = Map.fetch!(@bodies, conn.request_path)
    conn |> Plug.Conn.put_resp_content_type(type) |> Plug.Conn.resp(200, body)
  end
end

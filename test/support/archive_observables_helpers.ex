defmodule Crawler.ArchiveObservablesHelpers do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Crawler.TestHelpers

  alias Crawler.ReqTestSite
  alias Crawler.Store

  @claims ".crawler-fs-claims"

  def crawl(c, path, root, extra \\ []) do
    assert {:ok, opts} = start_crawl(c.url <> path, options(c, root, extra))
    on_exit(fn -> Crawler.stop(opts) end)
    opts
  end

  def options(c, root, extra \\ []) do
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

  def terminal_export(opts) do
    wait(fn ->
      assert {:ok, status} = Crawler.export_status(opts)
      assert status.state in [:ready, :failed, :limited, :cancelled]
      {:ok, status}
    end)
  end

  def staging(root), do: File.ls!(Path.dirname(root)) -- [@claims, Path.basename(root)]

  def archive_root do
    parent = tmp(unique_scope("archive-observables"))
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    Path.join(parent, "archive")
  end

  def serve_site(site) do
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

  def serve_page(site, path, body), do: ReqTestSite.stub(site, "GET", path, &html(&1, body))

  def html(conn, body) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "text/html")
    |> Plug.Conn.resp(200, body)
  end
end

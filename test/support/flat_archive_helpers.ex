defmodule Crawler.FlatArchiveHelpers do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Crawler.TestHelpers, only: [physical_tmp: 0, wait: 2]

  defmodule Site do
    @moduledoc false
    import Plug.Conn

    def init(links), do: links

    def call(%{request_path: "/"} = conn, links) do
      body = Enum.map_join(1..links, &~s(<a href="/leaf/#{&1}">#{&1}</a>))
      html(conn, "<html><body>#{body}</body></html>")
    end

    def call(%{host: "sitemap.test", request_path: "/robots.txt"} = conn, _links),
      do: send_resp(conn, 200, "Sitemap: http://sitemap.test/sitemap.xml")

    def call(%{request_path: "/sitemap.xml"} = conn, _links) do
      urlset = ~s(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"></urlset>)
      conn |> put_resp_content_type("application/xml") |> send_resp(200, urlset)
    end

    def call(%{request_path: "/slow-map.xml"} = conn, _links) do
      url = "<url><loc>http://flat.test/slow</loc></url>"
      urlset = ~s(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">#{url}</urlset>)
      conn |> put_resp_content_type("application/xml") |> send_resp(200, urlset)
    end

    def call(%{request_path: "/slow"} = conn, _links) do
      Process.sleep(:infinity)
      conn
    end

    def call(%{request_path: "/with-slow"} = conn, _links),
      do: html(conn, ~s(<html><body><a href="/slow">slow</a></body></html>))

    def call(%{request_path: "/with-script"} = conn, _links),
      do: html(conn, ~s(<html><body><script src="/large.js"></script></body></html>))

    def call(%{request_path: "/large.js"} = conn, links) do
      conn
      |> put_resp_content_type("text/javascript")
      |> send_resp(200, String.duplicate("a;", links))
    end

    def call(%{path_info: ["leaf", _]} = conn, _links), do: html(conn, "<html><p>leaf</p></html>")
    def call(conn, _links), do: send_resp(conn, 404, "")

    defp html(conn, body),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, body)
  end

  def archive_root do
    parent = Path.join(physical_tmp(), "flat-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    Path.join(parent, "archive")
  end

  def crawl(c, links, extra \\ [], path \\ "/", host \\ "flat.test") do
    options =
      [
        scope: make_ref(),
        save_to: c.root,
        workers: 10,
        req_options: [plug: {Site, links}, retry: false]
      ]

    {:ok, opts} = Crawler.crawl("http://#{host}#{path}", Keyword.merge(options, extra))
    on_exit(fn -> Crawler.stop(opts) end)
    opts
  end

  def assert_limited(c, opts, limit) do
    status =
      wait(10_000, fn ->
        assert {:ok, status} = Crawler.export_status(opts)
        assert status.state in [:ready, :failed, :limited, :cancelled]
        status
      end)

    assert %{state: :limited, reason: ^limit, ready?: false} = status

    # The executions of the run can end after its export.
    wait(10_000, fn ->
      assert {:ok, %{state: :limited, reported_limit: ^limit}} = Crawler.run_status(opts)
    end)

    wait(10_000, fn -> refute Crawler.running?(opts) end)
    refute File.exists?(c.root)
  end
end

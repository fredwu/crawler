defmodule Crawler.Store.RunObservablesTest do
  # Characterizes run and page state through the public API only, so the Store
  # protocol can change underneath these assertions.
  use Crawler.TestCase, async: true

  alias Crawler.RequestLog
  alias Crawler.Store

  test "a finished crawl is terminal and keeps its pages readable for its scope only", c do
    prefix = unique_prefix()
    requests = RequestLog.new()

    serve(c.site, requests, %{
      "#{prefix}/" => links(["#{prefix}/a", "#{prefix}/b"]),
      "#{prefix}/a" => "A" <> links(["#{prefix}/b"]),
      "#{prefix}/b" => "B"
    })

    opts = crawl(c, "#{prefix}/")

    assert {:ok, %{state: :succeeded, root_status: :succeeded, terminal?: true} = status} =
             Crawler.run_status(opts)

    assert %{running?: false, pending: 0, inflight: 0, reported_limit: nil} = status
    refute Crawler.running?(opts)

    assert RequestLog.frequencies(requests) == %{
             "#{prefix}/" => 1,
             "#{prefix}/a" => 1,
             "#{prefix}/b" => 1
           }

    assert %Store.Page{processed: true, body: "A" <> _} =
             Store.find_processed({c.url <> "#{prefix}/a", opts.scope})

    assert %Store.Page{body: "B"} = Store.find_processed({c.url <> "#{prefix}/b", opts.scope})
    assert Store.find_processed({c.url <> "#{prefix}/b", unique_scope("other")}) == nil
  end

  test "a redirected link stores the landing body under the linked URL", c do
    prefix = unique_prefix()

    serve(c.site, RequestLog.new(), %{
      "#{prefix}/" => links(["#{prefix}/moved"]),
      "#{prefix}/landing" => "LANDING"
    })

    ReqTestSite.expect_once(c.site, "GET", "#{prefix}/moved", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "#{prefix}/landing")
      |> Plug.Conn.resp(301, "")
    end)

    opts = crawl(c, "#{prefix}/")

    assert {:ok, %{state: :succeeded, terminal?: true}} = Crawler.run_status(opts)

    assert %Store.Page{processed: true, body: "LANDING"} =
             Store.find_processed({c.url <> "#{prefix}/moved", opts.scope})
  end

  test "max_pages bounds the processed pages and reports the limit", c do
    prefix = unique_prefix()
    children = for index <- 1..10, do: "#{prefix}/child-#{index}"

    serve(
      c.site,
      RequestLog.new(),
      Map.new([{"#{prefix}/", links(children)} | Enum.map(children, &{&1, "child"})])
    )

    opts = crawl(c, "#{prefix}/", max_pages: 4)

    assert {:ok,
            %{
              state: :limited,
              reason: {:limit, :max_pages},
              reported_limit: {:limit, :max_pages},
              root_status: :succeeded,
              terminal?: true
            }} = Crawler.run_status(opts)

    assert Enum.count(["#{prefix}/" | children], &processed?(c, opts, &1)) == 4
  end

  test "a forced restart retires the old run and clears its pages", c do
    prefix = unique_prefix()
    requests = RequestLog.new()

    serve(c.site, requests, %{
      "#{prefix}/" => links(["#{prefix}/child"]),
      "#{prefix}/child" => "child"
    })

    first = crawl(c, "#{prefix}/")
    assert processed?(c, first, "#{prefix}/child")

    second = crawl(c, "#{prefix}/", scope: first.scope, force: true, max_depths: 1)

    assert Crawler.run_status(first) == {:error, :stale}
    assert {:ok, %{state: :succeeded, terminal?: true}} = Crawler.run_status(second)
    assert processed?(c, second, "#{prefix}/")
    refute processed?(c, second, "#{prefix}/child")
    assert RequestLog.frequencies(requests) == %{"#{prefix}/" => 2, "#{prefix}/child" => 1}
  end

  test "stopping a finished crawl retires its status and drops its pages", c do
    prefix = unique_prefix()
    serve(c.site, RequestLog.new(), %{"#{prefix}/" => "root"})

    opts = crawl(c, "#{prefix}/")
    assert processed?(c, opts, "#{prefix}/")

    assert :ok = Crawler.stop(opts)
    assert Crawler.run_status(opts) == {:error, :stale}
    refute Crawler.running?(opts)
    refute processed?(c, opts, "#{prefix}/")
  end

  test "concurrent scopes on the same URLs keep separate pages and statuses", c do
    prefix = unique_prefix()
    requests = RequestLog.new()

    serve(c.site, requests, %{
      "#{prefix}/" => links(["#{prefix}/a", "#{prefix}/b"]),
      "#{prefix}/a" => "A",
      "#{prefix}/b" => "B"
    })

    runs =
      for _ <- 1..3 do
        assert {:ok, opts} = start_crawl(c.url <> "#{prefix}/", options(c, []))
        opts
      end

    Enum.each(runs, &await_idle/1)

    for opts <- runs do
      assert {:ok, %{state: :succeeded, terminal?: true}} = Crawler.run_status(opts)
      assert Enum.all?(["#{prefix}/", "#{prefix}/a", "#{prefix}/b"], &processed?(c, opts, &1))
    end

    assert RequestLog.frequencies(requests) == %{
             "#{prefix}/" => 3,
             "#{prefix}/a" => 3,
             "#{prefix}/b" => 3
           }

    [stopped | running] = runs
    assert :ok = Crawler.stop(stopped)
    refute processed?(c, stopped, "#{prefix}/a")
    assert Enum.all?(running, &processed?(c, &1, "#{prefix}/a"))
  end

  defp crawl(c, path, extra \\ []) do
    assert {:ok, opts} = start_crawl(c.url <> path, options(c, extra))
    await_idle(opts)
    opts
  end

  defp options(c, extra) do
    Keyword.merge(
      [scope: unique_scope("run-observables"), store: Store, req_options: c.req_options],
      extra
    )
  end

  defp processed?(c, opts, path), do: Store.find_processed({c.url <> path, opts.scope}) != nil

  defp serve(site, requests, pages) do
    for {path, body} <- pages do
      ReqTestSite.stub(site, "GET", path, fn conn ->
        RequestLog.record(requests, conn.request_path)

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/html")
        |> Plug.Conn.resp(200, body)
      end)
    end
  end

  defp links(paths), do: Enum.map_join(paths, "", &~s(<a href="#{&1}">link</a>))

  defp unique_prefix, do: "/observed-#{System.unique_integer([:positive])}"
end

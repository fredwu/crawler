defmodule Crawler.Export.FlatArchiveTest do
  # Sync because the crawls use most of the Store-wide retained budget.
  use ExUnit.Case, async: false

  import Crawler.ManagedSnapshotHelpers
  import Crawler.TestHelpers, only: [physical_tmp: 0, wait: 2]

  alias Crawler.Frontier
  alias Crawler.Store
  alias Crawler.Store.ExportRun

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

  setup do
    parent = Path.join(physical_tmp(), "flat-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> File.rm_rf!(parent) end)
    %{root: Path.join(parent, "archive")}
  end

  for links <- [300, 600] do
    @tag timeout: 120_000
    test "a page that links #{links} pages is archived with all of them by default", c do
      opts = crawl(c, unquote(links))
      export = ready_export(opts)

      assert {:ok, %{state: :succeeded, reported_limit: nil}} = Crawler.run_status(opts)
      assert length(export.manifest["resources"]) == unquote(links) + 1

      assert Enum.frequencies_by(export.manifest["references"], & &1["outcome"]) ==
               %{"succeeded" => unquote(links)}
    end
  end

  test "pages that wait share their options until the last of them ends", c do
    opts = crawl(c, 300, workers: 2)
    key = {opts.scope, opts.generation}
    run = fn -> :sys.get_state(Store).scheduler.frontier.runs[key] end

    wait(10_000, fn -> assert run.().pending >= 100 end)
    Crawler.pause(opts)
    %{scheduler: %{frontier: frontier}} = :sys.get_state(Store)
    waiting = for {_id, %{status: :pending} = record} <- frontier.jobs, do: record
    waiting = Enum.filter(waiting, &(Frontier.run_key(&1.job) == key))
    ids = for {id, _term, _bytes, _jobs} <- frontier.runs[key].copies, do: id
    assert length(ids) <= 3
    assert waiting != []
    for record <- waiting, do: assert(record.copy in ids and record.charge.payload < 2_048)

    Crawler.resume(opts)
    export = ready_export(opts)
    assert length(export.manifest["resources"]) == 301
    wait(10_000, fn -> assert %{copies: [], payload_bytes: 0} = run.() end)
  end

  test "idle source caches give way before the run's retained cap refuses a page", c do
    opts = crawl(c, 120, max_retained_bytes: 8_388_608, max_body: 65_536, workers: 2)
    export = ready_export(opts)
    assert length(export.manifest["resources"]) == 121

    state = :sys.get_state(Store)
    run = {opts.scope, opts.generation}
    cached = Enum.count(state.source_caches, fn {_id, row} -> row.run == run end)
    assert cached < 121
    assert map_size(state.source_caches) == Frontier.Ring.size(state.source_cache_order)
  end

  describe "a limit that stops part of the crawl ends the export with that limit" do
    for {limit, links, extra} <- [
          {{:limit, :max_pending}, 20, [max_pending: 5]},
          {{:limit, :max_frontier_bytes}, 20, [max_frontier_bytes: 65_536]},
          {{:limit, :max_interpretations}, 20, [max_interpretations: 10]},
          {{:limit, :source_regions}, 20, [max_analysis_regions: 5]},
          {{:limit, :occurrences}, 20, [max_analysis_occurrences: 5]}
        ] do
      test "#{inspect(limit)}", c do
        opts = crawl(c, unquote(links), unquote(extra))
        assert_limited(c, opts, unquote(Macro.escape(limit)))
      end
    end

    test "{:deadline, :attempt} before any page", c do
      opts = crawl(c, 1, [attempt_timeout: 300, timeout: :infinity], "/slow")
      assert_limited(c, opts, {:deadline, :attempt})
    end

    test "{:deadline, :attempt} when only a sitemap succeeded", c do
      opts = crawl(c, 1, [attempt_timeout: 1_000, timeout: :infinity], "/slow", "sitemap.test")

      wait(900, fn ->
        jobs = Map.values(:sys.get_state(Store).scheduler.frontier.jobs)
        mine = Enum.filter(jobs, &(elem(&1.job.authority, 0) == opts.scope))
        outcomes = for %{job: %{kind: :sitemap}} = job <- mine, do: job.outcome
        assert [%{status: :succeeded}] = outcomes
      end)

      assert_limited(c, opts, {:deadline, :attempt})
    end
  end

  test "one page whose server is too slow does not refuse the archive", c do
    opts = crawl(c, 2, [attempt_timeout: 1_000, timeout: :infinity], "/with-slow")
    export = ready_export(opts)
    assert length(export.manifest["resources"]) == 1
    assert {:ok, %{reported_limit: {:deadline, :attempt}}} = Crawler.run_status(opts)
  end

  defmodule FewOptions do
    def scrape(page), do: {:ok, %{page | opts: Map.take(page.opts, [:count_page])}}
  end

  for extra <- [[], [count_page: false], [scraper: FewOptions, count_page: false]] do
    test "a sitemap that the crawl starts with is no page #{inspect(extra)}", c do
      extra = [attempt_timeout: 1_000, timeout: :infinity] ++ unquote(extra)
      opts = crawl(c, 1, extra, "/slow-map.xml")
      assert_limited(c, opts, {:deadline, :attempt})
    end
  end

  test "a page that is not counted is a page of the archive", c do
    extra = [attempt_timeout: 1_000, timeout: :infinity, count_page: false]
    opts = crawl(c, 2, extra, "/with-slow")
    export = ready_export(opts)
    assert length(export.manifest["resources"]) == 1
  end

  # A queue worker's exit empties the job before its outcome is projected.
  test "a refused asset is judged once, when it ends", c do
    extra = [assets: ["js"], max_analysis_bytes: 2_000_000, max_body: 1_000_000]
    opts = crawl(c, 100_000, extra, "/with-script")
    key = {opts.scope, opts.generation}
    ready_export(opts)
    state = :sys.get_state(Store)
    reason = {:limit, :lexical_facts}
    open = put_in(state.exports[key].helper.phase, :admitting)
    judged = &ExportRun.job_limit(open, key, %{opts: &1}, reason).exports[key]

    assert judged.(%{html_tag: "script"}).document_limit == reason
    assert judged.(%{}) == open.exports[key]
  end

  test "an asset that succeeds is no page", c do
    opts = crawl(c, 1)
    ready_export(opts)
    key = {opts.scope, opts.generation}
    state = put_in(:sys.get_state(Store).exports[key].document?, false)
    document? = &ExportRun.document(state, key, %{opts: &1}).exports[key].document?

    assert document?.(%{html_tag: "a"})
    refute document?.(%{html_tag: "img"})
    refute document?.(%{})
  end

  test "a script that is too large to analyze does not refuse the archive", c do
    extra = [assets: ["js"], max_analysis_bytes: 500_000, max_body: 1_000_000]
    opts = crawl(c, 100_000, extra, "/with-script")
    export = ready_export(opts)
    assert Enum.any?(export.manifest["resources"], &String.ends_with?(&1["url"], "/with-script"))
    assert {:ok, %{reported_limit: {:limit, _key}}} = Crawler.run_status(opts)
  end

  test "a page budget that the caller chose does not refuse the archive", c do
    opts = crawl(c, 20, max_pages: 3, workers: 1)
    export = ready_export(opts)
    assert length(export.manifest["resources"]) == 3
  end

  defp crawl(c, links, extra \\ [], path \\ "/", host \\ "flat.test") do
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

  defp assert_limited(c, opts, limit) do
    status =
      wait(10_000, fn ->
        assert {:ok, status} = Crawler.export_status(opts)
        assert status.state in [:ready, :failed, :limited, :cancelled]
        status
      end)

    assert %{state: :limited, reason: ^limit, ready?: false} = status
    assert {:ok, %{state: :limited, reported_limit: ^limit}} = Crawler.run_status(opts)
    wait(10_000, fn -> refute Crawler.running?(opts) end)
    refute File.exists?(c.root)
  end
end

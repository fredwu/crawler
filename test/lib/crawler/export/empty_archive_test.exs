defmodule Crawler.Export.EmptyArchiveTest do
  use Crawler.TestCase, async: true

  import Crawler.TestHelpers, only: [physical_tmp: 0, wait: 2]

  defmodule Site do
    @moduledoc false
    import Plug.Conn

    def init(status), do: status

    def call(%{path_info: ["held.css"]} = conn, {:styled, caller}) do
      send(caller, {:held, self()})

      receive do
        :respond -> conn |> put_resp_content_type("text/css") |> send_resp(200, ":root{--x:red}")
      end
    end

    def call(conn, {:styled, _caller}) do
      body =
        ~s|<style>p{background:var(--x,url(/a.png))}</style><link rel=stylesheet href=/held.css>|

      conn |> put_resp_content_type("text/html") |> send_resp(200, body)
    end

    def call(%{path_info: ["a.png"]} = conn, _status),
      do: conn |> put_resp_content_type("image/png") |> send_resp(200, "png")

    def call(%{path_info: ["inner"]} = conn, _status),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, "<p>inner")

    def call(conn, {:body, body}),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, body)

    def call(conn, :image),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, "<img src='/a.png'>")

    def call(conn, 200), do: conn |> put_resp_content_type("text/html") |> send_resp(200, "<p>x")
    def call(conn, status), do: send_resp(conn, status, "")
  end

  defmodule Raises do
    @moduledoc false
    @behaviour Crawler.Parser.Spec
    def parse(_page), do: raise("internal")
  end

  defmodule ScraperRaises do
    @moduledoc false
    @behaviour Crawler.Scraper.Spec
    def scrape(%{opts: %{html_tag: "a"}}), do: raise("internal")
    def scrape(page), do: {:ok, page}
  end

  defmodule RootRaises do
    @moduledoc false
    @behaviour Crawler.Scraper.Spec
    def scrape(%{url: "http://empty.test/"}), do: raise("internal")
    def scrape(page), do: {:ok, page}
  end

  setup do
    parent = Path.join(physical_tmp(), "empty-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    %{root: Path.join(parent, "archive")}
  end

  # The archive is complete without a page that its server refused.
  test "a root that its server refused leaves an empty archive", c do
    assert {:rejected, %{state: :ready, reason: nil, artifacts: 0}} = archive(c, 404)
    assert File.regular?(Path.join(c.root, "manifest.json"))
  end

  for {name, status, options} <- [
        {"raised", 200, [parser: Raises]},
        {"could not be analyzed by the crawl", 200, [max_retained_bytes: 2_000_000]},
        {"failed at its server", 500, []}
      ] do
    test "a root that #{name} publishes no archive", c do
      {state, export} = archive(c, unquote(status), unquote(options))
      assert state in [:failed, :limited]
      refute export.ready?
      assert export.state == state
      if state == :failed, do: assert(export.reason == {:snapshot, :no_page})
      refute File.exists?(c.root)
    end
  end

  # The image is found before the scraper ends, and succeeds on its own.
  test "an asset of a root that failed does not publish an archive without a page", c do
    assert {:failed, export} =
             archive(c, :image, assets: ["images"], scraper: ScraperRaises)

    assert %{state: :failed, ready?: false, reason: {:snapshot, :no_page}} = export
    refute File.exists?(c.root)
  end

  # An element that embeds can have a document or a picture.
  for tag <- [~s|<object data="/a.png">|, ~s|<embed src="/a.png">|, ~s|<iframe src="/a.png">|] do
    test "a picture of a root that failed is no page (#{tag})", c do
      options = [assets: ["images"], max_depths: 5, scraper: RootRaises]
      assert {:failed, export} = archive(c, {:body, unquote(tag)}, options)
      assert %{state: :failed, reason: {:snapshot, :no_page}} = export
      refute File.exists?(c.root)
    end
  end

  for tag <- [~s|<object data="/inner">|, ~s|<iframe src="/inner">|, ~s|<a href="/inner">i</a>|] do
    test "a document of a root that failed is a page (#{tag})", c do
      options = [assets: ["images"], max_depths: 5, scraper: RootRaises]
      assert {:failed, export} = archive(c, {:body, unquote(tag)}, options)
      assert %{state: :ready, artifacts: 1} = export
    end
  end

  # The runner of a group has the options of the page that registered it.
  test "the settlement of the styles of a root that failed is no page", c do
    opts = start(c, {:styled, self()}, assets: ["css"], scraper: ScraperRaises)
    assert_receive {:held, pid}, 5_000
    run = {opts.scope, opts.generation}
    wait(5_000, fn -> assert :sys.get_state(Crawler.Store).exports[run].failed_document? end)

    :sys.replace_state(Crawler.Store, fn state ->
      groups = for {{^run, group}, _record} <- state.css_jobs, do: group
      {:ok, state} = Crawler.Store.Server.Css.refresh(state, run, groups)
      state
    end)

    settled = fn ->
      state = :sys.get_state(Crawler.Store)

      for {_id,
           %{job: %{kind: :css_settlement, authority: {scope, generation, _}}, outcome: outcome}} <-
            state.scheduler.frontier.jobs,
          {scope, generation} == run,
          do: outcome && outcome.status
    end

    wait(5_000, fn -> assert :succeeded in settled.() end)
    send(pid, :respond)

    assert {:failed, %{state: :failed, reason: {:snapshot, :no_page}}} = ended(opts)
    refute File.exists?(c.root)
  end

  defp archive(c, status, options \\ []), do: c |> start(status, options) |> ended()

  defp start(c, status, options) do
    {:ok, opts} =
      Crawler.crawl(
        "http://empty.test/",
        [
          scope: make_ref(),
          save_to: c.root,
          respect_robots: false,
          retries: 0,
          req_options: [plug: {Site, status}, retry: false]
        ] ++ options
      )

    on_exit(fn -> Crawler.stop(opts) end)
    opts
  end

  defp ended(opts) do
    wait(5_000, fn ->
      {:ok, export} = Crawler.export_status(opts)
      {:ok, run} = Crawler.run_status(opts)
      assert run.terminal?
      refute export.state in [:admitting, :finalizing]
      {run.state, export}
    end)
  end
end

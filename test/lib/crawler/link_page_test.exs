defmodule Crawler.LinkPageTest do
  # In a VM of its own because a page of this size takes most of the memory that all crawls share.
  use Crawler.OwnVM

  alias Crawler.Store
  alias Crawler.Store.Page

  @links 5_000

  defmodule Site do
    def init(options), do: options

    def call(conn, _options) do
      links = for n <- 1..5_000, do: ~s|<p><a href="/p/#{n}">page #{n}</a></p>\n|

      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, ["<html><body>", links, "</body></html>"])
    end
  end

  setup do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    options = [
      req_options: [plug: Site],
      respect_robots: false,
      max_depths: 1,
      scope: scope
    ]

    %{options: options}
  end

  test "a page of 5,000 plain links is crawled under the default limits", %{options: options} do
    assert {:ok, crawl} = Crawler.crawl("http://links.test/", options)
    on_exit(fn -> Crawler.stop(crawl) end)
    assert finished?(crawl, 1_200)
    assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)
    assert %Page{} = Store.find_processed({"http://links.test/", options[:scope]})
  end

  test "a page of 5,000 plain links is returned to its caller", %{options: options} do
    options =
      options
      |> Map.new()
      |> Map.merge(%{url: "http://links.test/", html_tag: "a", store: nil})
      |> Crawler.Options.assign_defaults()

    task =
      Task.async(fn ->
        %Page{interpretation: prepared} = Crawler.Fetcher.fetch(options)
        {length(prepared.occurrences), prepared.collection.budget}
      end)

    assert {@links, budget} = Task.await(task, 60_000)
    assert budget.peak < budget.limit
    assert budget.limit == Crawler.Limits.defaults().max_analysis_bytes
  end

  defp finished?(_crawl, 0), do: false

  defp finished?(crawl, attempts) do
    if Crawler.running?(crawl) do
      Process.sleep(50)
      finished?(crawl, attempts - 1)
    else
      true
    end
  end
end

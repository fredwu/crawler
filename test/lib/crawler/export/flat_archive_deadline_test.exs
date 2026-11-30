defmodule Crawler.Export.FlatArchiveDeadlineTest do
  # The crawls run at once, because each lasts until its attempt deadline. An
  # attempt has time for what must succeed in it beside other modules.
  use ExUnit.Case, async: true

  import Crawler.FlatArchiveHelpers
  import Crawler.ManagedSnapshotHelpers
  import Crawler.TestHelpers, only: [wait: 2]

  alias Crawler.Store

  defmodule FewOptions do
    def scrape(page), do: {:ok, %{page | opts: Map.take(page.opts, [:count_page])}}
  end

  @uncounted [count_page: false]

  setup_all do
    crawls = %{
      before_any_page: start("/slow"),
      only_sitemap: start("/slow", [], "sitemap.test"),
      sitemap: start("/slow-map.xml"),
      uncounted_sitemap: start("/slow-map.xml", @uncounted),
      scraped_sitemap: start("/slow-map.xml", [scraper: FewOptions] ++ @uncounted),
      page: start("/with-slow"),
      uncounted_page: start("/with-slow", @uncounted)
    }

    {_c, opts} = crawls.only_sitemap

    wait(2_700, fn ->
      jobs = Map.values(:sys.get_state(Store).scheduler.frontier.jobs)
      mine = Enum.filter(jobs, &(elem(&1.job.authority, 0) == opts.scope))
      outcomes = for %{job: %{kind: :sitemap}} = job <- mine, do: job.outcome
      assert [%{status: :succeeded}] = outcomes
    end)

    crawls
  end

  for {name, crawl} <- [
        {"before any page", :before_any_page},
        {"when only a sitemap succeeded", :only_sitemap},
        {"when the crawl starts with a sitemap, which is no page", :sitemap},
        {"when that sitemap is not counted", :uncounted_sitemap},
        {"when a scraper drops the options of the links", :scraped_sitemap}
      ] do
    test "an attempt deadline ends the export with it #{name}", context do
      {c, opts} = context[unquote(crawl)]
      assert_limited(c, opts, {:deadline, :attempt})
    end
  end

  for {name, crawl} <- [{"page", :page}, {"page that is not counted", :uncounted_page}] do
    test "one #{name} keeps the archive when another server is too slow", context do
      {_c, opts} = context[unquote(crawl)]
      export = ready_export(opts)
      assert length(export.manifest["resources"]) == 1
      assert {:ok, %{reported_limit: {:deadline, :attempt}}} = Crawler.run_status(opts)
    end
  end

  defp start(path, extra \\ [], host \\ "flat.test") do
    c = %{root: archive_root()}
    extra = [attempt_timeout: 3_000, timeout: :infinity, max_body: 65_536] ++ extra
    {c, crawl(c, 1, extra, path, host)}
  end
end

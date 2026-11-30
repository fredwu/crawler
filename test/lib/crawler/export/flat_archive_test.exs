defmodule Crawler.Export.FlatArchiveTest do
  # In a VM of its own because the crawls use most of the Store-wide retained budget.
  use Crawler.OwnVM

  import Crawler.FlatArchiveHelpers
  import Crawler.ManagedSnapshotHelpers
  import Crawler.TestHelpers, only: [wait: 2]

  alias Crawler.Frontier
  alias Crawler.Store
  alias Crawler.Store.ExportRun

  setup do
    %{root: archive_root()}
  end

  @tag timeout: 120_000
  test "a page that links 600 pages is archived with all of them by default", c do
    opts = crawl(c, 600)
    export = ready_export(opts)

    assert {:ok, %{state: :succeeded, reported_limit: nil}} = Crawler.run_status(opts)
    assert length(export.manifest["resources"]) == 601

    assert Enum.frequencies_by(export.manifest["references"], & &1["outcome"]) ==
             %{"succeeded" => 600}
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
    judged = &ExportRun.job_limit(open, key, %{kind: :fetch, opts: &1}, reason).exports[key]

    assert judged.(%{html_tag: "script"}).document_limit == reason
    assert judged.(%{}) == open.exports[key]
  end

  test "an asset that succeeds or fails is no page", c do
    opts = crawl(c, 1)
    ready_export(opts)
    key = {opts.scope, opts.generation}
    state = put_in(:sys.get_state(Store).exports[key].document?, false)

    for {status, field} <- [succeeded: :document?, failed: :failed_document?] do
      outcome = Crawler.Job.Outcome.new(status)

      noted? = fn kind, opts ->
        job = %{kind: kind, opts: opts}
        Map.get(ExportRun.document(state, key, job, outcome).exports[key], field)
      end

      for kind <- [:fetch, :interpret] do
        assert noted?.(kind, %{html_tag: "a"})
        refute noted?.(kind, %{html_tag: "img"})
        refute noted?.(kind, %{})
      end

      # They can have the options of a page.
      for kind <- [:robots, :sitemap, :css_settlement, :alias_settlement, :finalize],
          opts <- [%{html_tag: "a"}, %{html_tag: nil}, %{}] do
        refute noted?.(kind, opts)
      end
    end
  end

  test "a limit of styles leads to no page, and that of a sitemap does", c do
    opts = crawl(c, 1)
    ready_export(opts)
    key = {opts.scope, opts.generation}
    state = put_in(:sys.get_state(Store).exports[key].helper.phase, :admitting)
    reason = {:limit, :analysis_bytes}

    judged = fn kind, opts ->
      ExportRun.job_limit(state, key, %{kind: kind, opts: opts}, reason).exports[key]
    end

    for opts <- [%{html_tag: "a"}, %{html_tag: "link"}, %{}] do
      assert %{limit: nil, document_limit: ^reason} = judged.(:css_settlement, opts)
    end

    for kind <- [:fetch, :interpret, :robots, :sitemap] do
      assert %{limit: ^reason, document_limit: nil} = judged.(kind, %{html_tag: nil})
    end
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
end

defmodule Crawler.CrawlPageBudgetResetTest do
  # Sync because it resets the page counts of every scope.
  use Crawler.TestCase, async: false

  import Crawler.PageBudgetHelpers

  alias Crawler.Store

  test "resetting page counts wakes parked work while another reservation stays active", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    parent = self()
    scope = unique_scope("reset-page-budget")
    blocked_route(site, "/budget/blocked-reset", parent, 404)

    ReqTestSite.expect_once(site, "GET", "/budget/kept-reset", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "kept")
    end)

    ReqTestSite.expect_once(site, "GET", "/budget/resumed-reset", fn conn ->
      send(parent, :resumed_after_reset)

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "resumed")
    end)

    owner = crawl(url <> "/budget/kept-reset", scope, req_options, workers: 2, max_pages: 3)
    on_exit(fn -> Crawler.stop(owner) end)
    await_idle(owner)
    assert Store.ops_count(scope) == 1
    kept = Store.find_processed({url <> "/budget/kept-reset", scope})

    crawl(url <> "/budget/blocked-reset", scope, req_options,
      queue: owner[:queue],
      max_pages: 3
    )

    assert_receive {:blocked, handler}
    on_exit(fn -> send(handler, :release) end)

    crawl(url <> "/budget/resumed-reset", scope, req_options,
      queue: owner[:queue],
      max_pages: 2
    )

    await_parked(owner, 2, 1)
    refute_receive :resumed_after_reset
    assert :ok = Store.ops_reset()
    assert_receive :resumed_after_reset

    wait(fn ->
      assert Store.ops_count(scope) == 1
      assert Store.pending_count(scope) == 1
      assert Store.inflight_count(scope) == 1
      assert Store.find_processed({url <> "/budget/resumed-reset", scope})
    end)

    assert Store.find_processed({url <> "/budget/kept-reset", scope}) == kept
    send(handler, :release)
    await_idle(owner)
    assert Store.ops_count(scope) == 1
    assert_idle_counts(scope)
  end
end

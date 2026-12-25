defmodule Crawler.PageBudgetHelpers do
  @moduledoc false

  import ExUnit.Assertions
  import Crawler.TestHelpers

  alias Crawler.ReqTestSite
  alias Crawler.Store
  alias Crawler.StoreInspection

  def blocked_route(site, path, parent, status) do
    ReqTestSite.expect_once(site, "GET", path, fn conn ->
      send(parent, {:blocked, self()})

      receive do
        :release -> Plug.Conn.resp(conn, status, "released")
      end
    end)
  end

  def await_parked(opts, pending, inflight) do
    wait(fn ->
      assert StoreInspection.pending_count(opts[:scope]) == pending
      assert StoreInspection.inflight_count(opts[:scope]) == inflight
      assert {:normal, %OPQ.Queue{data: data}, _} = OPQ.info(opts[:queue])
      assert :queue.is_empty(data)
    end)
  end

  def assert_idle_counts(scope) do
    assert StoreInspection.pending_count(scope) == 0
    assert StoreInspection.inflight_count(scope) == 0
  end

  def crawl(page, scope, req_options, extra) do
    opts = [
      scope: scope,
      workers: 1,
      max_depths: 3,
      retries: 0,
      max_body: 1_048_576,
      max_analysis_bytes: 16_000_000,
      store: Store,
      req_options: req_options
    ]

    {:ok, opts} = start_crawl(page, Keyword.merge(opts, extra))
    opts
  end
end

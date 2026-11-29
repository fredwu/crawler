defmodule Crawler.RunStatusNilScopeTest do
  # Sync because the nil scope is shared by every module.
  use Crawler.TestCase, async: false

  alias Crawler.Options
  alias Crawler.QueueHandler
  alias Crawler.Store

  test "nil and absent scope queries use the admitted identity and disposal makes both stale",
       context do
    Store.dispose_scope(nil)
    on_exit(fn -> Store.dispose_scope(nil) end)

    ReqTestSite.stub(context.site, "GET", "/status/nil", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "root")
    end)

    opts =
      Options.assign_defaults(%{
        url: context.url <> "/status/nil",
        scope: nil,
        workers: 1,
        interval: 0,
        retries: 0,
        respect_robots: false,
        save_to: nil,
        store: nil,
        max_body: 262_144,
        max_analysis_bytes: 2_000_000,
        req_options: context.req_options
      })

    assert {:ok, bound} = QueueHandler.enqueue(opts, :root)
    on_exit(fn -> Crawler.stop(bound) end)
    assert bound.scope == nil

    status =
      wait(fn ->
        assert {:ok, status} = Crawler.run_status(bound)
        assert status.terminal?
        status
      end)

    assert status.state == :succeeded
    absent = Map.delete(bound, :scope)
    assert Crawler.run_status(absent) == {:ok, status}
    assert :ok = Store.dispose_scope(nil, bound.generation)
    assert Crawler.run_status(bound) == {:error, :stale}
    assert Crawler.run_status(absent) == {:error, :stale}
  end
end

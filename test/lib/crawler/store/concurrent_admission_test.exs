defmodule Crawler.Store.ConcurrentAdmissionTest do
  # Sync because the test holds a share of the Store-wide retained budget.
  use Crawler.TestCase, async: false

  alias Crawler.Store

  @crawls 8
  @held 20_000_000

  test "default archive crawls are admitted and run at once while the Store holds credit", c do
    test = self()
    holder = hold_retained(@held)
    on_exit(fn -> send(holder, :drop) end)

    for index <- 1..@crawls do
      ReqTestSite.expect_once(c.site, "GET", "/page-#{index}", fn conn ->
        send(test, {:in_flight, index, self()})

        receive do
          :release -> :ok
        end

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/html")
        |> Plug.Conn.resp(200, "<p>#{index}</p>")
      end)
    end

    crawls =
      for index <- 1..@crawls do
        assert {:ok, opts} =
                 start_crawl(c.url <> "/page-#{index}",
                   scope: unique_scope("concurrent-admission"),
                   store: Store,
                   save_to: Path.join(tmp(unique_scope("concurrent-admission")), "archive"),
                   req_options: c.req_options
                 )

        opts
      end

    # Every crawl holds its fetch open at the same moment.
    handlers =
      for index <- 1..@crawls do
        assert_receive {:in_flight, ^index, handler}
        handler
      end

    assert :sys.get_state(Store).resources.open_arenas >= @crawls + 1
    Enum.each(handlers, &send(&1, :release))

    for opts <- crawls do
      wait(fn -> refute Crawler.running?(opts) end)
      assert %Store.Page{body: "<p>" <> _} = Store.find_processed({opts.url, opts.scope})
      assert {:ok, %{state: :succeeded}} = Crawler.run_status(opts)
    end
  end

  # Holds retained credit the way pages that earlier crawls stored do, in the
  # execution's own process, which `:drop` ends.
  defp hold_retained(bytes) do
    test = self()

    spawn(fn ->
      opts = %{
        scope: make_ref(),
        max_body: 1_024,
        max_analysis_bytes: bytes + 1_048_576
      }

      Crawler.Execution.run(opts, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :source, bytes)
        :ok = Store.commit_resource(receipt, bytes)
        send(test, {:held, self()})

        receive do
          :drop -> :ok
        end
      end)
    end)

    assert_receive {:held, holder}
    holder
  end
end

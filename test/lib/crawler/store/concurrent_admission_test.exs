defmodule Crawler.Store.ConcurrentAdmissionTest do
  # Sync because the test holds a share of the Store-wide retained budget.
  use Crawler.TestCase, async: false

  alias Crawler.Store

  require Logger

  @crawls 8
  @held 20_000_000

  # The default adapter streams, so a request in flight holds only the credit
  # that its body has grown to.
  test "default archive crawls are admitted and run at once while the Store holds credit", _c do
    holder = hold_retained(@held)
    on_exit(fn -> send(holder, :drop) end)
    url = serve(self())

    crawls =
      for index <- 1..@crawls do
        assert {:ok, opts} =
                 start_crawl(url <> "/page-#{index}",
                   scope: unique_scope("concurrent-admission"),
                   store: Store,
                   save_to: Path.join(tmp(unique_scope("concurrent-admission")), "archive")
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

    # The server saw each page once.
    refute_received {:in_flight, _index, _handler}
  end

  # An adapter that delivers the whole body at once has `:max_body` reserved for
  # each request, so the Store's credit bounds how many are in flight. The other
  # crawls are admitted and wait for their turn.
  test "archive crawls over a whole-body adapter are admitted and all succeed", c do
    test = self()
    holder = hold_retained(@held)
    on_exit(fn -> send(holder, :drop) end)
    in_flight = :counters.new(1, [:atomics])

    for index <- 1..@crawls do
      ReqTestSite.expect_once(c.site, "GET", "/page-#{index}", fn conn ->
        :counters.add(in_flight, 1, 1)
        send(test, {:in_flight, index, self(), :counters.get(in_flight, 1)})

        receive do
          :release -> :ok
        end

        :counters.sub(in_flight, 1, 1)

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/html")
        |> Plug.Conn.resp(200, "<p>#{index}</p>")
      end)
    end

    crawls =
      for index <- 1..@crawls do
        assert {:ok, opts} =
                 start_crawl(c.url <> "/page-#{index}",
                   scope: unique_scope("whole-body-admission"),
                   store: Store,
                   save_to: Path.join(tmp(unique_scope("whole-body-admission")), "archive"),
                   req_options: c.req_options
                 )

        opts
      end

    peak = release_in_turn(@crawls, 0)
    Logger.info("whole-body crawls in flight at once: peak #{peak} of #{@crawls}")
    assert peak in 1..@crawls

    for opts <- crawls do
      wait(fn -> refute Crawler.running?(opts) end)
      assert %Store.Page{body: "<p>" <> _} = Store.find_processed({opts.url, opts.scope})
      assert {:ok, %{state: :succeeded}} = Crawler.run_status(opts)
    end
  end

  # Releases one held request whenever no other starts, until all have run.
  defp release_in_turn(left, peak, held \\ [])
  defp release_in_turn(0, peak, []), do: peak

  defp release_in_turn(left, peak, held) do
    timeout = if held == [], do: 5_000, else: 200

    receive do
      {:in_flight, _index, handler, count} ->
        release_in_turn(left, max(peak, count), held ++ [handler])
    after
      timeout ->
        assert [handler | rest] = held
        send(handler, :release)
        release_in_turn(left - 1, peak, rest)
    end
  end

  # A local HTTP server that holds each page open until the test releases it.
  defp serve(test) do
    options = [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true, backlog: 128]
    {:ok, listener} = :gen_tcp.listen(0, options)

    {:ok, port} = :inet.port(listener)
    acceptor = spawn_link(fn -> accept(listener, test) end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listener)
    end)

    "http://127.0.0.1:#{port}"
  end

  defp accept(listener, test) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        handler = spawn(fn -> respond(socket, test) end)
        :ok = :gen_tcp.controlling_process(socket, handler)
        send(handler, :socket)
        accept(listener, test)

      {:error, :closed} ->
        :ok
    end
  end

  defp respond(socket, test) do
    receive do
      :socket -> :ok
    end

    {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)

    {status, body} =
      case request do
        "GET /page-" <> rest ->
          {index, _rest} = Integer.parse(rest)
          send(test, {:in_flight, index, self()})

          receive do
            :release -> {"200 OK", "<p>#{index}</p>"}
          end

        _ ->
          {"404 Not Found", ""}
      end

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{status}\r\ncontent-type: text/html\r\nconnection: close\r\n",
      "content-length: #{byte_size(body)}\r\n\r\n",
      body
    ])

    :gen_tcp.close(socket)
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

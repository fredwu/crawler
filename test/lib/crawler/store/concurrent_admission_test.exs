defmodule Crawler.Store.ConcurrentAdmissionTest do
  # Sync because the test holds a share of the Store-wide retained budget.
  use Crawler.TestCase, async: false

  alias Crawler.Store

  require Logger

  @crawls 8
  @held 20_000_000

  # Work that earlier tests left would hold credit, or wait for it, too.
  setup do
    empty_store()
    :ok
  end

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

    Enum.each(crawls, &assert_archived/1)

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
        await_release(test)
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

    # The credit that the holder left pays for this many bodies at once.
    credit = :sys.get_state(Store).resources.limit - @held
    paid = div(credit, hd(crawls).max_body)
    assert paid in 2..(@crawls - 1)
    assert peak in 2..paid
    Enum.each(crawls, &assert_archived/1)
  end

  defp assert_archived(opts) do
    wait(fn -> refute Crawler.running?(opts) end)
    assert %Store.Page{body: "<p>" <> _} = Store.find_processed({opts.url, opts.scope})
    assert {:ok, %{state: :succeeded}} = Crawler.run_status(opts)
    wait(fn -> assert {:ok, %{state: :ready, ready?: true}} = Crawler.export_status(opts) end)
    manifest = opts.save_to |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
    assert [%{"path" => path}] = manifest["resources"]
    assert File.read!(Path.join(opts.save_to, path)) =~ "<p>"
  end

  # Ends with the test, so a failure before the gate opens leaves no waiter.
  defp await_release(test) do
    monitor = Process.monitor(test)

    receive do
      :release -> Process.demonitor(monitor, [:flush])
      {:DOWN, ^monitor, :process, ^test, _reason} -> exit(:normal)
    end
  end

  # Releases one held request whenever no other starts, until all have run. The
  # first release waits until the Store refuses every request that does not run.
  # Once every request has started, nothing is left to wait for.
  defp release_in_turn(left, peak, started \\ 0, held \\ [])
  defp release_in_turn(0, peak, _started, []), do: peak

  defp release_in_turn(left, peak, started, held) do
    timeout =
      cond do
        held == [] or peak < 2 -> 5_000
        started == @crawls -> 0
        true -> 10
      end

    receive do
      {:in_flight, _index, handler, count} ->
        release_in_turn(left, max(peak, count), started + 1, held ++ [handler])
    after
      timeout ->
        assert [handler | rest] = held

        if left < @crawls or all_wait?(left - length(held)) do
          send(handler, :release)
          release_in_turn(left - 1, peak, started, rest)
        else
          release_in_turn(left, peak, started, held)
        end
    end
  end

  defp all_wait?(count) do
    tally = :sys.get_state(Store).resources.tally
    assert tally.waiting <= count
    tally.waiting == count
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
    after
      5_000 -> exit(:normal)
    end

    {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)

    {status, body} =
      case request do
        "GET /page-" <> rest ->
          {index, _rest} = Integer.parse(rest)
          send(test, {:in_flight, index, self()})

          await_release(test)
          {"200 OK", "<p>#{index}</p>"}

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
        monitor = Process.monitor(test)
        send(test, {:held, self()})

        receive do
          :drop -> :ok
          {:DOWN, ^monitor, :process, ^test, _reason} -> :ok
        end
      end)
    end)

    assert_receive {:held, holder}
    holder
  end
end

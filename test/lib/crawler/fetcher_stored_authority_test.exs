defmodule Crawler.FetcherStoredAuthorityTest do
  use Crawler.TestCase, async: true

  alias Crawler.Fetcher
  alias Crawler.Options
  alias Crawler.Store
  alias Crawler.StoreGate
  alias Crawler.StoreInspection

  defmodule HeldStore do
    def add_page_data(key, body, opts) do
      result = Crawler.Store.add_page_data(key, body, opts)
      send(opts.observer, {:custom_store_written, self()})

      receive do
        :continue_store -> result
      end
    end
  end

  defmodule HeldUpgradeFilter do
    def filter(_url, opts) do
      send(opts.observer, {:upgrade_admitted, self()})

      receive do
        :continue_upgrade -> {:ok, true}
      end
    end
  end

  for retirement <- [:reset, :queue_retirement] do
    test "response metadata cannot borrow replacement authority after #{retirement}", context do
      scope = unique_scope("response-metadata-authority")
      url = context.url <> "/response-metadata-authority"
      generation = Store.generation(scope)
      queue = self()
      StoreInspection.note_enqueued(scope, generation, queue)

      survivor =
        if unquote(retirement) == :queue_retirement, do: survivor_queue(scope, generation)

      on_exit(fn -> Store.dispose_scope(scope) end)

      ReqTestSite.expect_once(context.site, "GET", "/response-metadata-authority", fn conn ->
        conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, "OLD")
      end)

      opts =
        Map.merge(options(context, scope, generation, url), %{
          store: HeldStore,
          observer: self(),
          worker_base: url,
          queue: queue
        })

      supervisor = start_supervised!(Task.Supervisor)
      old = Task.Supervisor.async_nolink(supervisor, fn -> queued_fetch(opts) end)
      assert_receive {:custom_store_written, worker}
      gate = install_storage_gate(worker, scope, generation)
      send(worker, :continue_store)

      assert_receive {:store_call_held, ^worker,
                      {:execution, lease,
                       {:finish_custom_storage, %{scope: ^scope, generation: ^generation}, _}}}

      assert is_reference(lease)

      fresh_generation =
        case unquote(retirement) do
          :reset ->
            Store.drop_scope(scope)

          :queue_retirement ->
            assert :ok = Store.release_queue(queue)
            assert Store.generation(scope) == generation
            generation
        end

      fresh =
        put_page(url, scope, fresh_generation, "FRESH", %{
          html_tag: "a",
          content_type: "text/html",
          referrer_url: url <> "/fresh",
          worker_base: url <> "/fresh-worker",
          alias_url: url <> "/fresh-alias",
          queue: survivor
        })

      StoreGate.resume(gate)
      assert {:exit, :killed} = Task.yield(old, 5_000)
      # The worker is killed too, and can end after its caller.
      wait(fn -> refute Process.alive?(worker) end)
      refute Crawler.Store.Authority.execution_current?(lease)
      assert Store.find_processed({url, scope}) == fresh
    end
  end

  test "a stored document upgrade cannot take authority from its replacement page", context do
    scope = unique_scope("stored-upgrade-authority")
    url = context.url <> "/stored-upgrade-authority"
    generation = Store.generation(scope)
    on_exit(fn -> Store.dispose_scope(scope) end)

    ReqTestSite.expect_once(context.site, "GET", "/stored-upgrade-authority", fn conn ->
      conn |> Plug.Conn.put_resp_content_type("image/svg+xml") |> Plug.Conn.resp(200, "OLD SVG")
    end)

    seed = Map.put(options(context, scope, generation, url), :html_tag, "img")

    assert %Store.Page{body: "OLD SVG", opts: %{content_type: "image/svg+xml"}} =
             page = Fetcher.fetch(seed)

    assert :ok = StoreInspection.release_page(page)
    assert {_, _} = Store.processed({url, scope}, generation)

    opts =
      Map.merge(options(context, scope, generation, url), %{
        url_filter: HeldUpgradeFilter,
        observer: self()
      })

    old = Task.async(fn -> Fetcher.fetch(opts) end)
    assert_receive {:upgrade_admitted, worker}
    gate = install_response_gate(worker, scope, generation)
    send(worker, :continue_upgrade)

    assert_receive {:store_call_held, ^worker,
                    {:execution, lease,
                     {:note_response, %{scope: ^scope, generation: ^generation}, :attempt}}}

    assert is_reference(lease)
    fresh_generation = Store.drop_scope(scope)

    fresh =
      put_page(url, scope, fresh_generation, "FRESH SVG", %{
        html_tag: "img",
        content_type: "image/svg+xml",
        referrer_url: url <> "/fresh"
      })

    StoreGate.resume(gate)
    assert {:warn, :stale} = Task.await(old)
    assert Store.find_processed({url, scope}) == fresh
  end

  test "a surviving worker can upgrade a document whose stored queue has retired", context do
    scope = unique_scope("stored-retired-queue")
    generation = Store.generation(scope)
    queue = self()
    StoreInspection.note_enqueued(scope, generation, queue)
    survivor = survivor_queue(scope, generation)
    on_exit(fn -> Store.dispose_scope(scope) end)
    url = context.url <> "/stored-retired-queue"

    ReqTestSite.expect_once(context.site, "GET", "/stored-retired-queue", fn conn ->
      conn |> Plug.Conn.put_resp_content_type("image/svg+xml") |> Plug.Conn.resp(200, "<svg/>")
    end)

    seed = Map.merge(options(context, scope, generation, url), %{html_tag: "img", queue: queue})

    assert %Store.Page{body: "<svg/>", opts: %{queue: ^queue, content_type: "image/svg+xml"}} =
             page = queued_fetch(seed)

    assert :ok = StoreInspection.release_page(page)
    assert {_, _} = Store.processed({url, scope}, generation)
    assert Store.find_processed({url, scope}).opts.queue == queue

    assert :ok = Store.release_queue(queue)
    assert Store.generation(scope) == generation
    opts = Map.put(options(context, scope, generation, url), :queue, survivor)

    assert %Store.Page{body: "<svg/>", opts: %{queue: ^survivor, content_type: "image/svg+xml"}} =
             page = queued_fetch(opts)

    assert :ok = StoreInspection.release_page(page)
    assert Store.find_processed({url, scope}).opts.html_tag == "a"
  end

  defp queued_fetch(opts) do
    assert {:ok, _} = Crawler.crawl(opts.url, opts)
    assert {:ok, claim, :fetch, admitted} = Store.checkout_job(opts.queue)
    result = Fetcher.fetch(admitted)
    Store.complete_job(claim, Crawler.Job.Outcome.from_result(result))
    result
  end

  defp survivor_queue(scope, generation) do
    queue = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> Process.exit(queue, :kill) end)
    assert :ok = StoreInspection.note_enqueued(scope, generation, queue)
    queue
  end

  # Currentness is an Authority read, so each gate holds the Store call next to
  # it: the reset lands between the custom write and its completion, and between
  # the response note and the fetch's currentness check.
  defp install_storage_gate(worker, scope, generation) do
    StoreGate.hold(
      worker,
      &match?(
        {:execution, _, {:finish_custom_storage, %{scope: ^scope, generation: ^generation}, _}},
        &1
      )
    )
  end

  defp install_response_gate(worker, scope, generation) do
    StoreGate.hold(
      worker,
      &match?(
        {:execution, _, {:note_response, %{scope: ^scope, generation: ^generation}, :attempt}},
        &1
      )
    )
  end

  defp put_page(url, scope, generation, body, metadata) do
    opts = Map.merge(%{url: url, scope: scope, generation: generation, queue: nil}, metadata)
    assert {:ok, _} = Store.add({url, scope}, generation)
    assert {_, _} = Store.add_page_data({url, scope}, body, opts)
    assert {_, _} = Store.processed({url, scope}, generation)
    Store.find_processed({url, scope})
  end

  defp options(context, scope, generation, url) do
    Options.assign_defaults(%{
      scope: scope,
      generation: generation,
      url: url,
      req_options: context.req_options,
      respect_robots: false,
      store: Store,
      retries: 0,
      save_to: nil,
      cookie_navigation: false
    })
  end
end

defmodule Crawler.RunAuthorityTest do
  use Crawler.TestCase, async: false

  import Crawler.ParseHelpers

  alias Crawler.Parser.CssSheets
  alias Crawler.QueuedJobHelpers
  alias Crawler.Robots
  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.StoreCookieHelpers
  alias Crawler.StoreInspection

  defmodule HeldFilter do
    def filter(_url, %{hold_before_robots: observer}) do
      send(observer, {:before_robots, self()})

      receive do
        :release -> {:ok, true}
      end
    end

    def filter(_url, _opts), do: {:ok, true}
  end

  for action <- [:reset, :stop, :queue_death] do
    test "#{action} fences every held CSS and robots operation" do
      scope = unique_scope("authority-#{unquote(action)}")
      queue = spawn(&await_stop/0)
      on_exit(fn -> Process.exit(queue, :kill) end)
      generation = Store.generation(scope)
      assert :ok = QueuedJobHelpers.admit_queued(scope, generation, queue)
      opts = sheet_opts(scope, generation, queue)
      origin = "http://authority.test"
      observer = self()
      old_body = ~s|:root { --old: url("old.png"); }|

      worker =
        Task.async(fn ->
          assert :owner = Store.claim_robots(scope, origin, generation, queue, nil, %{})
          send(observer, :held_authority)

          receive do
            :release ->
              assert {:error, :stale} = resolve_stylesheet(opts, old_body)
              assert [] = CssSheets.settle(opts)

              assert {:error, :stale} =
                       Store.claim_robots(scope, origin, generation, queue, nil, %{})

              assert {:error, :stale} =
                       Store.finish_robots(
                         scope,
                         origin,
                         Robots.Rules.disallow_all(),
                         generation,
                         queue,
                         %{}
                       )

              assert {:error, :stale} =
                       Store.forget_robots(
                         scope,
                         origin,
                         Robots.Rules.allow_all(),
                         generation,
                         queue
                       )

              assert {:error, :stale} =
                       StoreCookieHelpers.save_cookies(scope, origin, ["old=1"], generation, %{
                         queue: queue
                       })
          end
        end)

      assert_receive :held_authority

      case unquote(action) do
        :reset ->
          Store.drop_scope(scope)

        :stop ->
          Crawler.stop(opts)

        :queue_death ->
          monitor = Process.monitor(queue)
          Process.exit(queue, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^queue, :killed}
          wait(fn -> assert StoreInspection.queue_scopes(queue) == [] end)
      end

      fresh_generation = Store.generation(scope)
      refute generation == fresh_generation
      fresh = sheet_opts(scope, fresh_generation, nil)
      assert :owner = Store.claim_robots(scope, origin, fresh_generation, nil, nil, %{})

      assert :ok =
               Store.finish_robots(
                 scope,
                 origin,
                 Robots.Rules.allow_all(),
                 fresh_generation,
                 nil,
                 %{}
               )

      fresh_body = ~s|body { background: var(--old, url("fresh.png")); }|
      assert {:ok, [%{value: "fresh.png"}]} = resolve_stylesheet(fresh, fresh_body)
      css_before = Map.get(:sys.get_state(CssSheets).scopes, {scope, fresh_generation})
      send(worker.pid, :release)
      Task.await(worker)
      assert Map.get(:sys.get_state(CssSheets).scopes, {scope, fresh_generation}) == css_before
      assert {:ready, rules} = Store.claim_robots(scope, origin, fresh_generation, nil, nil, %{})
      assert Robots.Rules.allowed?(rules, origin <> "/private", "Crawler")
      assert StoreCookieHelpers.cookie_header(scope, origin, fresh_generation) == nil
      assert :ok = Store.dispose_scope(scope)
    end
  end

  test "CSS requests queued before reset validate authority when the mutation runs" do
    scope = unique_scope("queued-css-revocation")
    generation = Store.generation(scope)
    opts = sheet_opts(scope, generation, nil)
    body = ~s|:root { --old: url("old.png"); }|
    css = Process.whereis(CssSheets)
    :sys.suspend(css)
    on_exit(fn -> if Process.alive?(css), do: :sys.resume(css) end)
    remembering = Task.async(fn -> resolve_stylesheet(opts, body) end)

    wait(fn ->
      {:messages, messages} = Process.info(css, :messages)

      assert Enum.any?(messages, fn
               {:"$gen_call", {caller, _},
                {:describe,
                 %{scope: ^scope, generation: ^generation, queue: nil, execution_lease: lease},
                 {^scope, ^generation, _}}} ->
                 Authority.execution_current?(lease, caller)

               _ ->
                 false
             end)
    end)

    resetting = Task.async(fn -> Store.drop_scope(scope) end)
    wait(fn -> refute Authority.current?(scope, generation, nil) end)
    :sys.resume(css)
    assert {:error, :stale} = Task.await(remembering)
    fresh_generation = Task.await(resetting)
    fresh = sheet_opts(scope, fresh_generation, nil)

    assert {:ok, [%{value: "fresh.png"}]} =
             resolve_stylesheet(fresh, ~s|body { background: var(--old, url("fresh.png")); }|)

    Store.dispose_scope(scope)
  end

  test "a retired queue cannot mutate shared-scope caches through its surviving generation" do
    scope = unique_scope("shared-authority")
    generation = Store.generation(scope)
    survivor = spawn(&await_stop/0)
    on_exit(fn -> Process.exit(survivor, :kill) end)
    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, self())
    assert :ok = QueuedJobHelpers.admit_queued(scope, generation, survivor)
    assert :ok = Store.release_queue(self())
    assert Store.generation(scope) == generation
    refute Authority.current?(scope, generation, self())
    assert Authority.current?(scope, generation, survivor)
    opts = sheet_opts(scope, generation, self())
    body = ~s|:root { --old: url("old.png"); }|
    assert {:error, :stale} = resolve_stylesheet(opts, body)

    assert {:error, :stale} =
             Store.claim_robots(scope, "http://authority.test", generation, self(), nil, %{})

    StoreCookieHelpers.save_cookies(scope, "http://authority.test", ["old=1"], generation, %{
      queue: self()
    })

    assert StoreCookieHelpers.cookie_header(scope, "http://authority.test", generation, %{
             queue: survivor
           }) ==
             nil

    Store.dispose_scope(scope)
  end

  test "queue retirement releases robots waiters so a surviving queue can acquire ownership" do
    scope = unique_scope("robots-queue-waiter")
    generation = Store.generation(scope)
    origin = "http://authority.test"
    survivor = spawn(&await_stop/0)
    on_exit(fn -> Process.exit(survivor, :kill) end)
    QueuedJobHelpers.admit_queued(scope, generation, self())
    QueuedJobHelpers.admit_queued(scope, generation, survivor)
    assert :owner = Store.claim_robots(scope, origin, generation, self(), nil, %{})

    waiter =
      Task.async(fn ->
        assert :retry = Store.claim_robots(scope, origin, generation, survivor, nil, %{})
        assert :owner = Store.claim_robots(scope, origin, generation, survivor, nil, %{})
        Store.finish_robots(scope, origin, Robots.Rules.allow_all(), generation, survivor, %{})
      end)

    wait(fn ->
      assert {:loading, _, _, _, [_]} = get_in(:sys.get_state(Store).robots, [scope, origin])
    end)

    assert :ok = Store.release_queue(self())
    assert :ok = Task.await(waiter)
    assert {:ready, rules} = Store.claim_robots(scope, origin, generation, survivor, nil, %{})
    assert Robots.Rules.allowed?(rules, origin <> "/page", "Crawler")
    Store.dispose_scope(scope)
  end

  test "stopped scopes retain no authority or empty revision records" do
    disposed =
      for index <- 1..100 do
        scope = unique_scope("dispose-#{index}")
        generation = Store.generation(scope)
        opts = sheet_opts(scope, generation, nil)
        body = ~s|:root { --old: url("old.png"); }|
        assert {:ok, []} = resolve_stylesheet(opts, body)
        assert :ok = Crawler.stop(opts)
        refute Store.current?(scope, generation)
        refute Authority.current?(scope, generation, nil)
        refute Map.has_key?(:sys.get_state(Store).scopes, scope)
        next = Store.generation(scope)
        refute next == generation
        Store.dispose_scope(scope)
        scope
      end

    scopes = :sys.get_state(Store).scopes
    refute Enum.any?(disposed, &Map.has_key?(scopes, &1))

    wait(fn ->
      refute Enum.any?(:sys.get_state(CssSheets).scopes, fn {{scope, _generation}, _} ->
               scope in disposed
             end)
    end)

    for scope <- disposed, do: assert(:ets.lookup(Authority, scope) == [])
  end

  test "standalone scoped CSS parsing does not create run state" do
    scope = unique_scope("pure-css")

    opts = %{
      scope: scope,
      url: "http://authority.test/app.css",
      content_type: "text/css",
      html_tag: "link",
      assets: ["images"]
    }

    assert [{"link", "local.png", "href", "http://authority.test/local.png"}] =
             ~s|body { background: url("local.png"); }|
             |> Crawler.Parser.parse_links(opts, fn element, _opts -> element end)
             |> List.flatten()

    refute Enum.any?(:sys.get_state(CssSheets).scopes, fn {{run_scope, _generation}, _} ->
             run_scope == scope
           end)

    refute Map.has_key?(:sys.get_state(Store).scopes, scope)
  end

  test "a worker released from a filter after reset cannot acquire fresh robots state", context do
    scope = unique_scope("held-robots-acquisition")
    old_url = context.url <> "/retired"
    fresh_url = context.url <> "/fresh"
    observer = self()

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      send(observer, :fresh_robots_request)
      Plug.Conn.resp(conn, 200, "User-agent: *\nAllow: /\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/fresh", &Plug.Conn.resp(&1, 200, "FRESH"))

    assert {:ok, old} =
             start_crawl(old_url,
               scope: scope,
               req_options: context.req_options,
               store: Store,
               respect_robots: true,
               url_filter: HeldFilter,
               hold_before_robots: self(),
               retries: 0,
               workers: 2,
               interval: 1
             )

    assert_receive {:before_robots, worker}, 5_000
    on_exit(fn -> send(worker, :release) end)
    monitor = Process.monitor(worker)
    Store.drop_scope(scope)

    assert {:ok, fresh} =
             start_crawl(fresh_url,
               scope: scope,
               queue: old.queue,
               req_options: context.req_options,
               store: Store,
               respect_robots: true,
               retries: 0
             )

    assert_receive :fresh_robots_request, 5_000
    await_idle(fresh)
    robots_before = :sys.get_state(Store).robots[scope]
    send(worker, :release)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 5_000
    assert :sys.get_state(Store).robots[scope] == robots_before
    refute Store.find({old_url, scope})
    assert %Store.Page{body: "FRESH"} = Store.find_processed({fresh_url, scope})
  end

  defp sheet_opts(scope, generation, queue) do
    %{
      scope: scope,
      generation: generation,
      queue: queue,
      url: "http://authority.test/app.css",
      referrer_url: "http://authority.test/app.css",
      style_group: "http://authority.test/page"
    }
  end

  defp await_stop do
    receive do
      :stop -> :ok
    end
  end
end

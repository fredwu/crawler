defmodule Crawler.RobotsCrawlTest do
  use Crawler.TestCase, async: true

  # Long enough for the gated setup to finish while other async modules
  # compete for the schedulers; waiting it out overlaps their work.
  @expiry 700

  import Plug.Conn

  alias Crawler.Robots
  alias Crawler.Store
  alias Crawler.StoreInspection

  test "query rules and end anchors follow the real URL", context do
    page = "#{context.url}/home"
    php = "#{context.url}/file.php"
    php_query = "#{context.url}/file.php?x=1"
    search = "#{context.url}/search"
    search_query = "#{context.url}/search?q=1"
    search_empty = "#{context.url}/search?"

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, """
      User-agent: *
      Disallow: /*.php$
      Disallow: /search?
      """)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/home", fn conn ->
      html(
        conn,
        ~s|<a href="/file.php">p</a><a href="/file.php?x=1">q</a><a href="/search">s</a><a href="/search?q=1">1</a><a href="/search?">e</a>|
      )
    end)

    ReqTestSite.expect_once(context.site, "GET", "/file.php", &html(&1, "php"))
    ReqTestSite.expect_once(context.site, "GET", "/search", &html(&1, "search"))

    opts = crawl(page, context)

    assert Store.find_processed({page, opts.scope})
    assert Store.find_processed({php_query, opts.scope}).body == "php"
    assert Store.find_processed({search, opts.scope}).body == "search"
    refute Store.find({php, opts.scope})
    refute Store.find({search_query, opts.scope})
    refute Store.find({search_empty, opts.scope})
    refute Store.find({"#{context.url}/robots.txt", opts.scope})
  end

  test "a scope reset drops cached robots rules, so the recrawl reads the current file",
       context do
    scope = unique_scope("robots-reset")
    on_exit(fn -> Store.drop_scope(scope) end)
    home = context.url <> "/reset-home"
    private = context.url <> "/reset-private"
    reads = :counters.new(1, [])

    ReqTestSite.stub(context.site, "GET", "/robots.txt", fn conn ->
      :counters.add(reads, 1, 1)

      if :counters.get(reads, 1) == 1,
        do: resp(conn, 200, "User-agent: *\nDisallow: /reset-private\n"),
        else: resp(conn, 200, "User-agent: *\nAllow: /\n")
    end)

    ReqTestSite.stub(
      context.site,
      "GET",
      "/reset-home",
      &html(&1, ~s(<a href="/reset-private">p</a>))
    )

    ReqTestSite.stub(context.site, "GET", "/reset-private", &html(&1, "private"))

    first = crawl(home, context, scope: scope, respect_robots: true)
    assert Store.find_processed({home, first.scope})
    refute Store.find({private, first.scope})
    assert :counters.get(reads, 1) == 1

    joined = crawl(home <> "?again", context, scope: scope, respect_robots: true)
    assert joined.generation == first.generation
    refute Store.find({private, scope})
    assert :counters.get(reads, 1) == 1

    reset = crawl(home, context, scope: scope, respect_robots: true, force: true)
    refute reset.generation == first.generation
    assert :counters.get(reads, 1) == 2
    assert Store.find_processed({private, scope}).body == "private"
  end

  test "the last queue releases robots receipts and preserves completed pages", context do
    url = context.url <> "/robots-retained-page"
    body = "completed page remains readable"

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nAllow: /\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/robots-retained-page", &html(&1, body))

    opts =
      crawl(url, context,
        respect_robots: true,
        store: Store,
        max_body: 1_024,
        max_analysis_bytes: 2_097_152
      )

    on_exit(fn -> Store.dispose_scope(opts.scope) end)
    key = {url, opts.scope}
    run = {opts.scope, opts.generation}
    origin = Crawler.Site.origin(url)
    store = Process.whereis(Store)
    assert %{body: ^body, opts: page_opts} = completed = Store.find_processed(key)

    receipts =
      [page_opts[:page_resource], page_opts[:body_resource]]
      |> Enum.filter(&is_reference/1)
      |> Enum.uniq()

    assert [_ | _] = receipts
    state = :sys.get_state(Store)

    robots_receipt =
      StoreInspection.robots_receipts(state) |> Map.fetch!(run) |> Map.fetch!(origin)

    assert is_reference(robots_receipt)
    assert state.resources.receipts[robots_receipt].run === run
    assert Map.has_key?(state.resources.receipts[robots_receipt].holders, store)
    assert Map.has_key?(StoreInspection.scope_receipts(state)[opts.scope].members, robots_receipt)

    assert :gb_sets.is_member(
             {:grant, robots_receipt},
             state.resources.holders[store].entries
           )

    assert [_] = :ets.lookup(Crawler.Store.Resources, {:grant, robots_receipt, store})
    refute MapSet.member?(StoreInspection.persistent_resources(state), robots_receipt)
    refute robots_receipt in receipts
    counts = Map.take(StoreInspection.persistent_counts(state), receipts)
    assert map_size(counts) == length(receipts)

    for receipt <- receipts do
      assert Map.fetch!(counts, receipt) > 0
      assert MapSet.member?(StoreInspection.persistent_resources(state), receipt)
      assert Map.has_key?(state.resources.receipts[receipt].holders, store)
    end

    assert :ok = Crawler.Queue.stop(opts.queue_owner)
    refute Process.alive?(opts.queue)
    assert StoreInspection.queue_scopes(opts.queue) == []

    for release <- [:initial, :repeated] do
      if release == :repeated, do: assert(:ok = Store.release_queue(opts.queue))

      wait(fn ->
        state = :sys.get_state(Store)
        refute Map.has_key?(StoreInspection.robots_receipts(state), run)
        refute Map.has_key?(state.robots, opts.scope)
        refute Map.has_key?(state.resources.receipts, robots_receipt)

        refute Map.has_key?(
                 StoreInspection.scope_receipts(state)[opts.scope].members,
                 robots_receipt
               )

        refute :gb_sets.is_member(
                 {:grant, robots_receipt},
                 state.resources.holders[store].entries
               )

        assert :ets.lookup(Crawler.Store.Resources, {:grant, robots_receipt, store}) == []
        assert Store.find_processed(key) === completed
        assert Store.find_processed(key).body === body
        assert Map.take(StoreInspection.persistent_counts(state), receipts) === counts

        for receipt <- receipts do
          assert MapSet.member?(StoreInspection.persistent_resources(state), receipt)
          assert Map.has_key?(StoreInspection.scope_receipts(state)[opts.scope].members, receipt)
          assert Map.has_key?(state.resources.receipts[receipt].holders, store)
        end
      end)
    end
  end

  test "stored robots rules carry the list matched for the fetching user agent", context do
    url = context.url <> "/agent-page"

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nDisallow: /private\n\nUser-agent: Other\nDisallow: /\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/agent-page", &html(&1, "page"))

    opts = crawl(url, context)
    origin = Crawler.Site.origin(url)
    agent = opts.user_agent

    assert {:ready, %{agents: %{^agent => matched}}} =
             get_in(:sys.get_state(Store).robots, [opts.scope, origin])

    assert byte_size(matched) < 64

    assert {:ready, ^matched} =
             Store.claim_robots(opts.scope, origin, opts.generation, opts.queue, agent, %{})

    assert {:ready, other} =
             Store.claim_robots(opts.scope, origin, opts.generation, opts.queue, "Other/1", %{})

    assert Robots.Rules.allowed?(matched, url, agent)
    refute Robots.Rules.allowed?(other, url, "Other/1")
  end

  test "crawls with different agents in one scope each obey their own group", context do
    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, """
      User-agent: alpha
      Disallow: /a

      User-agent: beta
      Disallow: /b

      User-agent: *
      Disallow: /
      """)
    end)

    for path <- ["/start", "/a", "/b"],
        do: ReqTestSite.stub(context.site, "GET", path, &html(&1, path))

    alpha = crawl(context.url <> "/start", context, user_agent: "Alpha/1")
    crawl(context.url <> "/a", context, scope: alpha.scope, user_agent: "Alpha/1")
    crawl(context.url <> "/b", context, scope: alpha.scope, user_agent: "Beta/1")
    refute Store.find({context.url <> "/a", alpha.scope})
    refute Store.find({context.url <> "/b", alpha.scope})

    crawl(context.url <> "/a", context, scope: alpha.scope, user_agent: "Beta/1")
    crawl(context.url <> "/b", context, scope: alpha.scope, user_agent: "Alpha/1")
    assert Store.find_processed({context.url <> "/a", alpha.scope})
    assert Store.find_processed({context.url <> "/b", alpha.scope})
  end

  test "a page with assets on many origins is not limited", context do
    urls = for index <- 1..140, do: "http://asset-#{index}.test/image.png"
    page = Enum.map_join(urls, &~s(<img src="#{&1}">))

    adapter = fn %{url: url} = request ->
      {status, type, body} =
        case url do
          %{path: "/robots.txt"} -> {404, "text/html", "no file"}
          %{path: "/image.png"} -> {200, "image/png", "png"}
          _page -> {200, "text/html", page}
        end

      {request, Req.Response.new(status: status, headers: [{"content-type", type}], body: body)}
    end

    opts =
      crawl("http://many-origins.test/page", context,
        assets: ["images"],
        workers: 4,
        req_options: [adapter: adapter]
      )

    assert {:ok, %{state: :succeeded, reported_limit: nil}} = Crawler.run_status(opts)
    for url <- urls, do: assert(Store.find_processed({url, opts.scope}))

    counts = :sys.get_state(Store).scopes[opts.scope]
    assert counts.control_documents == 0
    assert counts.control_bytes == 141 * byte_size("no file")
  end

  test "a run deadline releases robots custody without removing completed pages", context do
    url = context.url <> "/robots-deadline-page"
    body = "completed page survives its run deadline"

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nAllow: /\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/robots-deadline-page", &html(&1, body))

    opts =
      crawl(url, context,
        respect_robots: true,
        store: Store,
        max_body: 1_024,
        max_analysis_bytes: 2_097_152
      )

    on_exit(fn -> Store.dispose_scope(opts.scope) end)
    key = {url, opts.scope}
    run = {opts.scope, opts.generation}
    origin = Crawler.Site.origin(url)
    store = Process.whereis(Store)
    assert %{body: ^body, opts: page_opts} = completed = Store.find_processed(key)

    receipts =
      [page_opts[:page_resource], page_opts[:body_resource]]
      |> Enum.filter(&is_reference/1)
      |> Enum.uniq()

    assert [_ | _] = receipts
    state = :sys.get_state(Store)
    assert state.scopes[opts.scope].outcome == :open
    assert is_reference(state.scopes[opts.scope].run_timer)
    assert Store.current?(opts.scope, opts.generation, opts.queue)
    assert Process.alive?(opts.queue)
    assert Process.alive?(opts.queue_owner)
    assert {:ready, rules} = get_in(state.robots, [opts.scope, origin])
    assert Robots.Rules.allowed?(rules, url, opts.user_agent)

    robots_receipt =
      StoreInspection.robots_receipts(state) |> Map.fetch!(run) |> Map.fetch!(origin)

    assert state.resources.receipts[robots_receipt].run === run
    assert Map.has_key?(state.resources.receipts[robots_receipt].holders, store)
    assert Map.has_key?(StoreInspection.scope_receipts(state)[opts.scope].members, robots_receipt)

    assert :gb_sets.is_member(
             {:grant, robots_receipt},
             state.resources.holders[store].entries
           )

    assert [_] = :ets.lookup(Crawler.Store.Resources, {:grant, robots_receipt, store})
    refute MapSet.member?(StoreInspection.persistent_resources(state), robots_receipt)
    refute robots_receipt in receipts
    counts = Map.take(StoreInspection.persistent_counts(state), receipts)
    assert map_size(counts) == length(receipts)

    for receipt <- receipts do
      assert Map.fetch!(counts, receipt) > 0
      assert MapSet.member?(StoreInspection.persistent_resources(state), receipt)
      assert Map.has_key?(state.resources.receipts[receipt].holders, store)
    end

    StoreInspection.expire_run(opts)

    wait(fn ->
      state = :sys.get_state(Store)
      assert state.scopes[opts.scope].outcome == {:limited, {:deadline, :run}}
      assert Store.generation(opts.scope) === opts.generation
      refute Store.current?(opts.scope, opts.generation, opts.queue)
      assert Process.alive?(opts.queue)
      assert Process.alive?(opts.queue_owner)
      assert StoreInspection.queue_scopes(opts.queue) == [opts.scope]
      refute Map.has_key?(Map.get(state.robots, opts.scope, %{}), origin)
      refute Map.has_key?(StoreInspection.robots_receipts(state), run)
      refute Map.has_key?(state.resources.receipts, robots_receipt)

      refute Map.has_key?(
               StoreInspection.scope_receipts(state)[opts.scope].members,
               robots_receipt
             )

      refute :gb_sets.is_member(
               {:grant, robots_receipt},
               state.resources.holders[store].entries
             )

      assert :ets.lookup(Crawler.Store.Resources, {:grant, robots_receipt, store}) == []
      assert Store.find_processed(key) === completed
      assert Store.find_processed(key).body === body
      assert Map.take(StoreInspection.persistent_counts(state), receipts) === counts

      for receipt <- receipts do
        assert MapSet.member?(StoreInspection.persistent_resources(state), receipt)
        assert Map.has_key?(StoreInspection.scope_receipts(state)[opts.scope].members, receipt)
        assert Map.has_key?(state.resources.receipts[receipt].holders, store)
        assert [_] = :ets.lookup(Crawler.Store.Resources, {:grant, receipt, store})
      end
    end)
  end

  test "a query wildcard blocks only URLs that have a query", context do
    page = "#{context.url}/docs"
    queried = "#{context.url}/docs?x=1"

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nDisallow: /*?\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/docs", fn conn ->
      html(conn, ~s|<a href="/docs?x=1">q</a><a href="/plain">p</a>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/plain", &html(&1, "plain"))

    opts = crawl(page, context)

    assert Store.find_processed({page, opts.scope})
    assert Store.find_processed({"#{context.url}/plain", opts.scope})
    refute Store.find({queried, opts.scope})
  end

  test "encoded robots paths block every spelling of that path", context do
    page = "#{context.url}/home"

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, """
      User-agent: *
      Disallow: /foo/%62%61%7A
      Disallow: /bar/%E3%83%84
      Disallow: /a%2Fb
      Disallow: /star/%2A
      Disallow: /price/%24
      """)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/home", fn conn ->
      html(
        conn,
        ~s|<a href="/foo/baz">b</a><a href="/bar/ツ">t</a><a href="/a/b">a</a><a href="/a%2fb">s</a><a href="/star/other">o</a><a href="/star/*">*</a><a href="/price/end">e</a><a href="/price/$">$</a><a href="/price/%24">d</a>|
      )
    end)

    ReqTestSite.expect_once(context.site, "GET", "/a/b", &html(&1, "ab"))
    ReqTestSite.expect_once(context.site, "GET", "/star/other", &html(&1, "other"))
    ReqTestSite.expect_once(context.site, "GET", "/price/end", &html(&1, "end"))

    opts = crawl(page, context)

    assert Store.find_processed({"#{context.url}/a/b", opts.scope}).body == "ab"
    assert Store.find_processed({"#{context.url}/star/other", opts.scope})
    assert Store.find_processed({"#{context.url}/price/end", opts.scope})
    refute Store.find({"#{context.url}/foo/baz", opts.scope})
    refute Store.find({"#{context.url}/bar/ツ", opts.scope})
    refute Store.find({"#{context.url}/a%2fb", opts.scope})
    refute Store.find({"#{context.url}/star/*", opts.scope})
    refute Store.find({"#{context.url}/price/$", opts.scope})
    refute Store.find({"#{context.url}/price/%24", opts.scope})
  end

  test "a robots redirect on another host applies to the original site", context do
    page = "#{context.url}/docs"
    public = "#{context.url}/public"
    private = "#{context.url}/private"

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      conn
      |> put_resp_header("location", "#{context.url2}/rules.txt")
      |> resp(302, "")
    end)

    ReqTestSite.expect_once(context.site2, "GET", "/rules.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nDisallow: /private\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/docs", fn conn ->
      html(conn, ~s|<a href="/private">p</a><a href="/public">u</a>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/public", &html(&1, "public"))

    opts = crawl(page, context)

    assert Store.find_processed({page, opts.scope})
    assert Store.find_processed({public, opts.scope}).body == "public"
    refute Store.find({private, opts.scope})
    refute Store.find({"#{context.url}/robots.txt", opts.scope})
    refute Store.find({"#{context.url2}/rules.txt", opts.scope})
    assert Store.ops_count(opts.scope) == 2
  end

  test "a script asks for robots first and the redirect still limits the original site",
       context do
    scope = unique_scope("script-robots")
    script = "#{context.url}/app.js"
    page = "#{context.url}/docs"
    private = "#{context.url}/private"

    ReqTestSite.expect_once(context.site2, "GET", "/holder", fn conn ->
      html(conn, ~s|<script src="#{script}"></script>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      conn
      |> put_resp_header("location", "#{context.url2}/script-rules.txt")
      |> resp(302, "")
    end)

    ReqTestSite.expect_once(context.site2, "GET", "/script-rules.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nDisallow: /private\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/app.js", fn conn ->
      conn |> put_resp_header("content-type", "text/javascript") |> resp(200, "js")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/docs", fn conn ->
      html(conn, ~s|<a href="/private">p</a>|)
    end)

    first = crawl("#{context.url2}/holder", context, assets: ["js"], scope: scope)
    assert Store.find_processed({script, first.scope}).body == "js"

    opts = crawl(page, context, scope: scope)
    assert Store.find_processed({page, opts.scope})
    refute Store.find({private, opts.scope})
    refute Store.find({"#{context.url2}/script-rules.txt", opts.scope})
  end

  test "an unreadable robots file blocks this fetch and is requested again", context do
    calls = :counters.new(1, [:atomics])

    ReqTestSite.stub(context.site, "GET", "/robots.txt", fn conn ->
      :counters.add(calls, 1, 1)
      resp(conn, 200, <<0xFF>>)
    end)

    page = "#{context.url}/blocked"
    opts = crawl(page, context)
    refute Store.find({page, opts.scope})
    assert :counters.get(calls, 1) == 1

    crawl(page, context, scope: opts.scope, force: true)
    refute Store.find({page, opts.scope})
    assert :counters.get(calls, 1) == 2
  end

  test "an oversized robots response reports the root body limit", context do
    page = context.url <> "/robots-body-limit"
    max_body = 1_000
    body = "User-agent: *\nAllow: /\n" <> String.duplicate("#", 2_000)
    calls = :counters.new(1, [:atomics])

    assert byte_size(body) > max_body

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", &resp(&1, 200, body))

    ReqTestSite.stub(context.site, "GET", "/robots-body-limit", fn conn ->
      :counters.add(calls, 1, 1)
      html(conn, "root must stay unfetched")
    end)

    opts =
      crawl(page, context,
        max_body: max_body,
        max_control_bytes: 16_384,
        max_analysis_bytes: 2_097_152
      )

    assert opts.max_control_bytes > byte_size(body)

    assert %{status: :limited, reason: {:limit, :max_body}} =
             StoreInspection.target_outcome(opts.target_handle)

    assert {:ok,
            %{
              state: :limited,
              root_status: :limited,
              reported_limit: {:limit, :max_body},
              reason: {:limit, :max_body},
              terminal?: true,
              pending: 0,
              inflight: 0
            }} = Crawler.run_status(opts)

    assert :counters.get(calls, 1) == 0
    assert Store.ops_count(opts.scope) == 0
    refute Store.find({page, opts.scope})
    refute Store.find({context.url <> "/robots.txt", opts.scope})
    assert_robots_failure_cleanup(opts, Crawler.Site.origin(page))
    assert :sys.get_state(Store).scopes[opts.scope].control_bytes <= opts.max_control_bytes
  end

  test "a subresource redirect preserves the destination robots body limit", context do
    root = context.url <> "/redirect-limit-root"
    script = context.url <> "/redirect-limit.js"
    destination = context.url2 <> "/redirect-limit-destination.js"
    oversized = "User-agent: *\nAllow: /\n" <> String.duplicate("#", 2_000)
    destination_calls = :counters.new(1, [:atomics])

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nAllow: /\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/redirect-limit-root", fn conn ->
      html(conn, ~s|<script src="/redirect-limit.js"></script>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/redirect-limit.js", fn conn ->
      conn |> put_resp_header("location", destination) |> resp(302, "")
    end)

    ReqTestSite.expect_once(context.site2, "GET", "/robots.txt", &resp(&1, 200, oversized))

    ReqTestSite.stub(context.site2, "GET", "/redirect-limit-destination.js", fn conn ->
      :counters.add(destination_calls, 1, 1)
      conn |> put_resp_header("content-type", "text/javascript") |> resp(200, "blocked")
    end)

    opts =
      crawl(root, context,
        assets: ["js"],
        max_body: 1_000,
        max_control_bytes: 16_384,
        max_analysis_bytes: 2_097_152
      )

    assert byte_size(oversized) > opts.max_body
    assert opts.max_control_bytes > byte_size(oversized)
    assert Crawler.Site.origin(root) != Crawler.Site.origin(destination)
    assert Store.find_processed({root, opts.scope})
    refute Store.find({script, opts.scope})
    refute Store.find({destination, opts.scope})
    assert :counters.get(destination_calls, 1) == 0
    run = {opts.scope, opts.generation}
    state = :sys.get_state(Store)

    assert [{_, %{outcome: %{status: :limited, reason: {:limit, :max_body}}}}] =
             Enum.filter(state.scheduler.frontier.jobs, fn {_ref, record} ->
               record.job.logical_key == script and Crawler.Frontier.run_key(record.job) == run
             end)

    assert {:ok,
            %{
              state: :limited,
              root_status: :succeeded,
              reported_limit: {:limit, :max_body},
              reason: {:limit, :max_body},
              terminal?: true,
              pending: 0,
              inflight: 0
            }} = Crawler.run_status(opts)

    refute Map.has_key?(Map.get(state.robots, opts.scope, %{}), Crawler.Site.origin(destination))

    refute Map.has_key?(
             Map.get(StoreInspection.robots_receipts(state), run, %{}),
             Crawler.Site.origin(destination)
           )

    assert state.scopes[opts.scope].control_bytes <= opts.max_control_bytes
  end

  test "a robots owner overflow reaches its waiting target", context do
    reason = {:limit, :max_body}
    body = "User-agent: *\nAllow: /\n" <> String.duplicate("#", 2_000)
    calls = held_robots(context, fn conn -> resp(conn, 200, body) end)
    {first, second, handler} = waiting_pair(context, max_body: 1_000)
    origin = Crawler.Site.origin(context.url)
    send(handler, :release_robots_response)

    wait(fn ->
      for opts <- [first, second] do
        assert %{status: :limited, reason: ^reason} =
                 StoreInspection.target_outcome(opts.target_handle)

        assert {:ok,
                %{
                  state: :limited,
                  root_status: :limited,
                  reported_limit: ^reason,
                  reason: ^reason,
                  terminal?: true,
                  pending: 0,
                  inflight: 0
                }} = Crawler.run_status(opts)
      end
    end)

    assert :counters.get(calls, 1) == 1
    assert Store.ops_count(first.scope) == 0
    refute Store.find({first.url, first.scope})
    refute Store.find({second.url, first.scope})
    assert_robots_failure_cleanup(first, origin)
  end

  test "a page that waits asks for robots itself when the attempt of the owner ends", context do
    calls =
      held_robots(context, fn conn -> resp(conn, 200, "User-agent: *\nDisallow: /none\n") end)

    {first, second, _handler} =
      waiting_pair(context, [attempt_timeout: @expiry], attempt_timeout: 30_000)

    assert_receive {:robots_response_held, next}, 5_000
    on_exit(fn -> send(next, :release_robots_response) end)

    wait(fn ->
      assert %{status: :limited, reason: {:deadline, :attempt}} =
               StoreInspection.target_outcome(first.target_handle)
    end)

    send(next, :release_robots_response)
    wait(fn -> assert Store.find_processed({second.url, second.scope}) end)
    assert :counters.get(calls, 1) == 2
    refute Store.find({first.url, first.scope})
  end

  test "a page that waits for a slow robots file ends at its own deadline", context do
    calls =
      held_robots(context, fn conn -> resp(conn, 200, "User-agent: *\nDisallow: /none\n") end)

    {first, second, handler} =
      waiting_pair(context, [attempt_timeout: 30_000], attempt_timeout: @expiry)

    wait(fn ->
      assert %{status: :limited, reason: {:deadline, :attempt}} =
               StoreInspection.target_outcome(second.target_handle)
    end)

    assert {:loading, _, _, _, _} = robots_entry(first)
    send(handler, :release_robots_response)
    wait(fn -> assert Store.find_processed({first.url, first.scope}) end)
    assert :counters.get(calls, 1) == 1
    refute Store.find({second.url, second.scope})
  end

  test "a gzip sitemap above the body cap is not a page", context do
    page = "#{context.url}/start"
    listed = "#{context.url}/from-sitemap"
    xml = "<urlset><url><loc>#{listed}</loc></url></urlset>" <> String.duplicate(" ", 5_000)
    gzip = :zlib.gzip(xml)
    max_body = 1_000

    assert byte_size(gzip) < max_body
    assert byte_size(xml) > max_body

    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nSitemap: #{context.url}/big.xml\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/start", &html(&1, "start"))
    ReqTestSite.expect_once(context.site, "GET", "/big.xml", &resp(&1, 200, gzip))

    opts = crawl(page, context, max_body: max_body)

    assert Store.find_processed({page, opts.scope}).body == "start"
    refute Store.find({listed, opts.scope})
    refute Store.find({"#{context.url}/big.xml", opts.scope})
  end

  test "a missing robots file still allows a private path", context do
    page = "#{context.url}/open"
    private = "#{context.url}/private"

    ReqTestSite.expect_once(context.site, "GET", "/open", fn conn ->
      html(conn, ~s|<a href="/private">p</a>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/private", &html(&1, "private"))

    opts = crawl(page, context)
    assert Store.find_processed({private, opts.scope}).body == "private"
  end

  test "a dead robots owner does not allow a page that was waiting" do
    scope = unique_scope("robots-owner")
    origin = "http://robots-owner.test"
    generation = Store.generation(scope)
    parent = self()

    owner =
      spawn(fn ->
        send(parent, {:claimed, Store.claim_robots(scope, origin, generation, nil, nil, %{})})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:claimed, :owner}

    waiter = Task.async(fn -> Store.claim_robots(scope, origin, generation, nil, nil, %{}) end)
    wait(fn -> assert waiting_robots?(scope, origin) end)
    Process.exit(owner, :kill)

    assert {:ready, rules} = Task.await(waiter)
    refute Robots.Rules.allowed?(rules, origin <> "/private", "Crawler/1")
    assert Store.claim_robots(scope, origin, generation, nil, nil, %{}) == :owner

    assert Store.finish_robots(scope, origin, Robots.Rules.allow_all(), generation, nil, %{}) ==
             :ok
  end

  test "a sitemap on another host lists only same-site pages" do
    hosts = ReqTestSite.open(hosts: 3)
    [cdn, other] = Enum.take(hosts.sites, -2)
    page = "#{hosts.url}/start"
    listed = "#{hosts.url}/from-sitemap?a=1&b=2"
    secret = "#{hosts.url}/secret"

    xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
      <url>
        <loc>#{String.replace(listed, "&", "&amp;")}</loc>
        <lastmod>2020-01-01</lastmod>
        <priority>0.8</priority>
        <image:image><image:loc>#{cdn.url}/pic.jpg</image:loc></image:image>
      </url>
      <url><loc>#{secret}</loc></url>
      <url><loc>#{other.url}/out</loc></url>
    </urlset>
    """

    index = """
    <sitemapindex>
      <sitemap><loc>#{cdn.url}/child.xml</loc></sitemap>
    </sitemapindex>
    """

    ReqTestSite.expect_once(hosts.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, """
      User-agent: *
      Disallow: /secret
      Sitemap: #{cdn.url}/index.xml
      """)
    end)

    ReqTestSite.expect_once(hosts.site, "GET", "/start", &html(&1, "start"))
    ReqTestSite.expect_once(cdn, "GET", "/index.xml", &resp(&1, 200, index))

    ReqTestSite.expect_once(cdn, "GET", "/child.xml", fn conn ->
      resp(conn, 200, :zlib.gzip(xml))
    end)

    ReqTestSite.expect_once(hosts.site, "GET", "/from-sitemap", &html(&1, "listed"))

    opts = crawl(page, hosts)

    assert Store.find_processed({page, opts.scope}).body == "start"
    assert Store.find_processed({listed, opts.scope}).body == "listed"
    refute Store.find({secret, opts.scope})
    refute Store.find({"#{other.url}/out", opts.scope})
    refute Store.find({"#{cdn.url}/index.xml", opts.scope})
    refute Store.find({"#{cdn.url}/child.xml", opts.scope})
    refute Store.find({"#{cdn.url}/pic.jpg", opts.scope})
    assert Store.ops_count(opts.scope) == 2
  end

  test "respect_robots false does not fetch a sitemap", context do
    calls = :counters.new(1, [:atomics])

    ReqTestSite.stub(context.site, "GET", "/robots.txt", fn conn ->
      :counters.add(calls, 1, 1)
      resp(conn, 200, "User-agent: *\nSitemap: #{context.url2}/sitemap.xml\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/quiet", &html(&1, "quiet"))

    opts = crawl("#{context.url}/quiet", context, respect_robots: false)
    assert Store.find_processed({"#{context.url}/quiet", opts.scope})
    assert :counters.get(calls, 1) == 0
  end

  test "a redirect into a disallowed path is not fetched", context do
    ReqTestSite.expect_once(context.site, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, "User-agent: *\nDisallow: /private\n")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/start", fn conn ->
      html(conn, ~s|<a href="/go">g</a><script src="/app.js"></script>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/go", fn conn ->
      conn
      |> put_resp_header("location", "/private")
      |> resp(302, ~s|<a href="/after">x</a>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/app.js", fn conn ->
      conn
      |> put_resp_header("content-type", "text/javascript")
      |> put_resp_header("location", "/private/app.js")
      |> resp(302, "")
    end)

    opts = crawl("#{context.url}/start", context, assets: ["js"])

    assert Store.find_processed({"#{context.url}/start", opts.scope})
    refute Store.find({"#{context.url}/private", opts.scope})
    refute Store.find({"#{context.url}/after", opts.scope})
    refute Store.find({"#{context.url}/private/app.js", opts.scope})
  end

  test "respect_robots false still follows a redirect", context do
    ReqTestSite.expect_once(context.site, "GET", "/start", fn conn ->
      html(conn, ~s|<a href="/go">g</a><script src="/app.js"></script>|)
    end)

    ReqTestSite.expect_once(context.site, "GET", "/go", fn conn ->
      conn
      |> put_resp_header("location", "/private")
      |> resp(302, "")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/private", &html(&1, "private"))

    ReqTestSite.expect_once(context.site, "GET", "/app.js", fn conn ->
      conn
      |> put_resp_header("content-type", "text/javascript")
      |> put_resp_header("location", "/private/app.js")
      |> resp(302, "")
    end)

    ReqTestSite.expect_once(context.site, "GET", "/private/app.js", fn conn ->
      conn |> put_resp_header("content-type", "text/javascript") |> resp(200, "js")
    end)

    opts =
      crawl("#{context.url}/start", context, assets: ["js"], respect_robots: false)

    assert Store.find_processed({"#{context.url}/private", opts.scope}).body == "private"
    assert Store.find_processed({"#{context.url}/private/app.js", opts.scope}).body == "js"
  end

  test "an asset on another host does not import that host's sitemaps" do
    hosts = ReqTestSite.open(hosts: 2)
    cdn = hosts.site2

    ReqTestSite.expect_once(cdn, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, """
      User-agent: *
      Sitemap: #{cdn.url}/list.xml
      """)
    end)

    ReqTestSite.expect_once(hosts.site, "GET", "/start", fn conn ->
      html(conn, """
      <iframe src="#{cdn.url}/widget"></iframe>
      <script src="#{cdn.url}/app.js"></script>
      <img src="#{cdn.url}/pic.png">
      """)
    end)

    ReqTestSite.expect_once(cdn, "GET", "/widget", &html(&1, "widget"))

    ReqTestSite.expect_once(cdn, "GET", "/app.js", fn conn ->
      conn |> put_resp_header("content-type", "text/javascript") |> resp(200, "app")
    end)

    ReqTestSite.expect_once(cdn, "GET", "/pic.png", fn conn ->
      conn |> put_resp_header("content-type", "image/png") |> resp(200, "png")
    end)

    opts = crawl("#{hosts.url}/start", hosts, assets: ["js", "images"])

    assert Store.find_processed({"#{cdn.url}/widget", opts.scope}).body == "widget"
    assert Store.find_processed({"#{cdn.url}/app.js", opts.scope}).body == "app"
    assert Store.find_processed({"#{cdn.url}/pic.png", opts.scope})
    refute Store.find({"#{hosts.url}/injected", opts.scope})
    refute Store.find({"#{cdn.url}/only-on-cdn", opts.scope})
  end

  test "a disallowed asset on another host is not fetched and its sitemaps stay unread" do
    hosts = ReqTestSite.open(hosts: 2)
    cdn = hosts.site2

    ReqTestSite.expect_once(cdn, "GET", "/robots.txt", fn conn ->
      resp(conn, 200, """
      User-agent: *
      Disallow: /widget
      Sitemap: #{cdn.url}/list.xml
      """)
    end)

    ReqTestSite.expect_once(hosts.site, "GET", "/start", fn conn ->
      html(conn, """
      <iframe src="#{cdn.url}/widget"></iframe>
      <script src="#{cdn.url}/app.js"></script>
      """)
    end)

    ReqTestSite.expect_once(cdn, "GET", "/app.js", fn conn ->
      conn |> put_resp_header("content-type", "text/javascript") |> resp(200, "app")
    end)

    opts = crawl("#{hosts.url}/start", hosts, assets: ["js"])

    assert Store.find_processed({"#{cdn.url}/app.js", opts.scope}).body == "app"
    refute Store.find({"#{cdn.url}/widget", opts.scope})
    refute Store.find({"#{hosts.url}/injected", opts.scope})
  end

  defp assert_robots_failure_cleanup(opts, origin) do
    run = {opts.scope, opts.generation}

    wait(fn ->
      state = :sys.get_state(Store)
      refute Map.has_key?(Map.get(state.robots, opts.scope, %{}), origin)
      refute Map.has_key?(StoreInspection.robots_receipts(state), run)
      refute Map.has_key?(state.resources.runs, run)
      refute Enum.any?(state.resources.receipts, fn {_ref, receipt} -> receipt.run == run end)
      refute Enum.any?(state.scheduler.claims, fn {_ref, claim} -> claim.run == run end)

      refute Enum.any?(state.executions, fn {_ref, record} ->
               {record.opts.scope, record.opts.generation} == run
             end)
    end)
  end

  # The robots file answers each request when the test says so.
  defp held_robots(context, answer) do
    observer = self()
    calls = :counters.new(1, [:atomics])

    ReqTestSite.stub(context.site, "GET", "/robots.txt", fn conn ->
      :counters.add(calls, 1, 1)
      send(observer, {:robots_response_held, self()})
      receive do: (:release_robots_response -> answer.(conn))
    end)

    for path <- ["/robots-owner", "/robots-waiter"] do
      ReqTestSite.stub(context.site, "GET", path, &html(&1, "page"))
    end

    calls
  end

  # A page that fetches the robots file, and one of the same run that waits for it.
  defp waiting_pair(context, owner, waiter \\ []) do
    opts = [
      scope: unique_scope("robots-waiter"),
      workers: 2,
      store: Store,
      retries: 0,
      attempt_timeout: 30_000,
      req_options: context.req_options
    ]

    assert {:ok, first} =
             start_crawl(context.url <> "/robots-owner", Keyword.merge(opts, owner))

    assert_receive {:robots_response_held, handler}, 5_000
    on_exit(fn -> send(handler, :release_robots_response) end)
    assert {:loading, _, _, _, []} = robots_entry(first)

    assert {:ok, second} =
             start_crawl(context.url <> "/robots-waiter", Map.merge(first, Map.new(waiter)))

    assert second.generation === first.generation
    assert second.queue === first.queue
    refute second.target_handle === first.target_handle

    wait(fn -> assert {:loading, _, _, _, [_waiter]} = robots_entry(first) end)
    {first, second, handler}
  end

  defp robots_entry(opts) do
    get_in(:sys.get_state(Store).robots, [opts.scope, Crawler.Site.origin(opts.url)])
  end

  defp waiting_robots?(scope, origin) do
    state = :sys.get_state(Store)
    match?({:loading, _, _, _, [_ | _]}, get_in(state.robots, [scope, origin]))
  end

  defp crawl(url, context, extra \\ []) do
    scope = extra[:scope] || unique_scope("robots-crawl")

    opts =
      Keyword.merge(
        [
          store: Store,
          workers: 1,
          scope: scope,
          retries: 0,
          max_depths: 3,
          user_agent: "Crawler/1.5.0 (test)",
          req_options: context.req_options
        ],
        extra
      )

    {:ok, opts} = start_crawl(url, opts)
    await_idle(opts)
    opts
  end

  defp html(conn, body) do
    conn
    |> put_resp_header("content-type", "text/html")
    |> resp(200, body)
  end
end

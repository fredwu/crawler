defmodule Crawler.StoreScopeIdentityTest do
  use Crawler.TestCase, async: true

  alias Crawler.Store

  for event <- [:stop, :force] do
    test "#{event} uses a tuple scope as an exact value and preserves the Store", context do
      exercise_tuple_scope(unquote(event), context)
    end
  end

  test "dropping an integer scope preserves a numerically equal float scope", context do
    %{site: site, url: url, req_options: req_options} = context
    integer = System.unique_integer([:positive])
    float = integer * 1.0
    integer_key = {url <> "/numeric-scope", integer}
    float_key = {url <> "/numeric-scope", float}
    on_exit(fn -> Store.drop_scope(integer) end)
    on_exit(fn -> Store.drop_scope(float) end)
    store = Process.whereis(Store)
    integer_generation = Store.generation(integer)
    float_generation = Store.generation(float)

    assert {:ok, _} = Store.add(integer_key)
    assert {:ok, _} = Store.add(float_key)
    assert {_, _} = Store.add_page_data(integer_key, "INTEGER", %{})
    assert {_, _} = Store.add_page_data(float_key, "FLOAT", %{})
    assert :ok = Store.ops_inc(integer)
    assert :ok = Store.ops_inc(float)
    claim_url = url <> "/numeric-scope-claim"

    ReqTestSite.expect_once(site, "GET", "/numeric-scope-claim", fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, "CLAIM")
    end)

    assert {:ok, claim} =
             start_crawl(claim_url,
               scope: float,
               store: Store,
               parser: Crawler.HeldParser,
               hold_parser_url: claim_url,
               parser_observer: self(),
               count_page: false,
               max_pages: 2,
               max_body: 1_024,
               max_analysis_bytes: 2_097_152,
               respect_robots: false,
               retries: 0,
               req_options: req_options
             )

    assert_receive {:parser_held, executor, _page}, 2_000
    on_exit(fn -> send(executor, :release_parser) end)

    retired_integer = Store.drop_scope(integer)
    refute retired_integer == integer_generation
    refute Store.find(integer_key)
    assert Store.find(float_key).body == "FLOAT"
    assert Store.ops_count(integer) == 0
    assert Store.ops_count(float) == 1
    assert Store.generation(integer) == retired_integer
    assert Store.generation(float) == float_generation
    assert Process.whereis(Store) == store
    assert Store.pending_count(float) == 1
    assert Store.inflight_count(float) == 1
    send(executor, :release_parser)
    await_idle(claim)
    assert Store.pending_count(float) == 0
    assert Store.inflight_count(float) == 0
    assert Store.find(float_key).body == "FLOAT"

    refute Store.drop_scope(float) == float_generation
    refute Store.find(float_key)
    assert Process.whereis(Store) == store
  end

  # A match pattern would read these atoms as variables that match every scope.
  for scope <- [:_, :"$1", :"$2"] do
    test "dropping the scope #{inspect(scope)} keeps every other scope's pages", c do
      {scope, key, other, other_key} = pattern_scopes(c, unquote(scope))

      Store.drop_scope(scope)
      refute Store.find(key)
      assert Store.find(other_key)
      assert [{_url, _page}] = Store.DB.pages(other)
    end

    test "listing the scope #{inspect(scope)} returns only its own pages", c do
      {scope, {url, _}, other, _} = pattern_scopes(c, unquote(scope))

      assert [{^url, _page}] = Store.DB.pages(scope)
      assert [{^url, _page}] = Store.DB.pages(other)
    end
  end

  defp pattern_scopes(c, scope) do
    other = make_ref()
    url = c.url <> "/pattern-scope"

    on_exit(fn ->
      Store.dispose_scope(scope)
      Store.dispose_scope(other)
    end)

    assert {:ok, _} = Store.add({url, scope})
    assert {:ok, _} = Store.add({url, other})
    {scope, {url, scope}, other, {url, other}}
  end

  defp exercise_tuple_scope(event, %{site: site, url: url, req_options: req_options}) do
    scope = {:tenant, System.unique_integer([:positive])}
    unrelated = {:tenant, System.unique_integer([:positive])}
    key = {url <> "/tuple-scope", scope}
    unrelated_key = {url <> "/tuple-scope", unrelated}
    {:ok, attempts} = Agent.start_link(fn -> 0 end)
    store = Process.whereis(Store)
    on_exit(fn -> Store.drop_scope(unrelated) end)

    ReqTestSite.expect(site, "GET", "/tuple-scope", fn conn ->
      count = Agent.get_and_update(attempts, &{&1 + 1, &1 + 1})

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, "version #{count}")
    end)

    assert {:ok, _} = Store.add(unrelated_key)
    assert {_, _} = Store.add_page_data(unrelated_key, "UNRELATED", %{})
    assert :ok = Store.ops_inc(unrelated)
    unrelated_page = Store.find(unrelated_key)
    unrelated_generation = Store.generation(unrelated)

    assert {:ok, opts} =
             Crawler.crawl(elem(key, 0),
               scope: scope,
               workers: 1,
               max_pages: 1,
               retries: 0,
               store: Store,
               req_options: req_options
             )

    on_exit(fn -> Crawler.stop(opts) end)
    await_idle(opts)
    assert Store.find_processed(key).body == "version 1"
    assert Store.ops_count(scope) == 1
    exercise_action(event, opts, key, attempts)
    assert Process.whereis(Store) == store
    assert Process.alive?(store)
    assert Store.find(unrelated_key) == unrelated_page
    assert Store.ops_count(unrelated) == 1
    assert Store.generation(unrelated) == unrelated_generation
  end

  defp exercise_action(:stop, opts, key, attempts) do
    assert :ok = Crawler.stop(opts)
    refute Process.alive?(opts[:queue])
    refute Store.find(key)
    assert Store.ops_count(opts[:scope]) == 0
    assert Store.pending_count(opts[:scope]) == 0
    assert Store.inflight_count(opts[:scope]) == 0
    assert Agent.get(attempts, & &1) == 1
  end

  defp exercise_action(:force, opts, key, attempts) do
    assert {:ok, forced} = Crawler.crawl(elem(key, 0), Map.put(opts, :force, true))
    await_idle(forced)
    assert forced[:queue] == opts[:queue]
    refute forced[:generation] == opts[:generation]
    refute Store.current?(opts[:scope], opts[:generation])
    assert Store.current?(forced[:scope], forced[:generation], forced[:queue])
    assert Store.find_processed(key).body == "version 2"
    assert Store.ops_count(opts[:scope]) == 1
    assert Store.pending_count(opts[:scope]) == 0
    assert Store.inflight_count(opts[:scope]) == 0
    assert Agent.get(attempts, & &1) == 2
  end
end

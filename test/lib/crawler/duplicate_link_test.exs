defmodule Crawler.DuplicateLinkTest do
  # Only one test at a time can trace a function.
  use Crawler.TestCase, async: false

  import Crawler.TraceHelpers

  alias Crawler.Dispatcher
  alias Crawler.Fetcher.Requester
  alias Crawler.Frontier
  alias Crawler.Options
  alias Crawler.Parser
  alias Crawler.Store
  alias Crawler.Store.Protocol
  alias Crawler.Store.Resources
  alias Crawler.Store.Retained
  alias Crawler.Store.Server.Jobs
  alias Crawler.StoreInspection
  alias Crawler.URL

  defmodule LinkParser do
    @moduledoc false

    # Follows each link of the start page twice, and counts what the second time takes.
    def parse(%Store.Page{url: url, opts: %{link_owner: owner} = opts} = page) do
      if String.ends_with?(url, "/start") do
        link = String.replace_suffix(url, "/start", "/linked")
        dispatch = fn -> Dispatcher.dispatch({"a", link, nil, link}, opts) end
        {:ok, %{target_handle: target}} = dispatch.()

        counts =
          for {module, function, arity} = call <- opts.counted, into: %{} do
            {{:ok, %{target_handle: ^target}}, count} =
              Crawler.TraceHelpers.calls_to(module, function, arity, dispatch)

            {call, count}
          end

        send(owner, {:counts, counts})
      end

      {:ok, page}
    end

    def parse(input), do: Parser.parse(input)
  end

  test "a duplicate link takes one Store call and one canonical URL", context do
    for path <- ["/start", "/linked"] do
      ReqTestSite.expect_once(context.site, "GET", path, &Plug.Conn.resp(&1, 200, "page"))
    end

    {:ok, opts} =
      start_crawl(context.url <> "/start",
        scope: unique_scope("duplicate"),
        parser: LinkParser,
        link_owner: self(),
        counted: [{Protocol, :call, 3}, {URL, :canonical, 1}],
        req_options: context.req_options
      )

    assert_receive {:counts, counts}
    assert counts == %{{Protocol, :call, 3} => 1, {URL, :canonical, 1} => 1}
    await_idle(opts)
  end

  describe "the Store" do
    setup do
      opts =
        Options.assign_defaults(%{url: "https://duplicate.test/page", scope: make_ref(), depth: 2})

      opts = Map.merge(opts, %{queue: hold_queue(), max_depths: 5})
      {:ok, prepared} = Requester.prepare(opts)
      {:ok, admitted} = Store.admit_job(opts, prepared, :fetch, :reference)
      on_exit(fn -> Store.dispose_scope(opts.scope) end)

      %{
        opts: Map.put(opts, :generation, admitted.generation),
        prepared: prepared,
        target: admitted.target_handle
      }
    end

    # The work of the Store runs here, on a copy of its state, so that it can be traced.
    for {module, function, arity} <- [
          {Retained, :measure, 3},
          {URL, :canonical, 1},
          {Resources, :admission, 5},
          {Frontier, :admit, 4}
        ] do
      test "answers a duplicate without #{inspect(module)}.#{function}/#{arity}", c do
        for depth <- [c.opts.depth, c.opts.depth + 1] do
          {{:reply, {:ok, admitted}, _state}, calls} =
            calls_to(unquote(module), unquote(function), unquote(arity), fn ->
              admit(c, %{c.opts | depth: depth})
            end)

          assert admitted.target_handle == c.target
          assert calls == 0
        end
      end
    end

    test "refuses a duplicate of another run", c do
      stale = put_elem(c.opts.generation, 2, make_ref())
      assert {:reply, {:error, :stale}, _state} = admit(c, %{c.opts | generation: stale})
    end

    test "registers the queue of a duplicate", c do
      queue = hold_queue()
      opts = %{c.opts | queue: queue}
      refute StoreInspection.work_pending?(opts.scope, opts.generation, queue)
      {:ok, %{target_handle: target}} = Store.admit_job(opts, c.prepared, :fetch, :reference)
      assert target == c.target
      assert opts.scope in StoreInspection.queue_scopes(queue)
    end
  end

  defp admit(c, opts) do
    request = {:admit_job, opts, c.prepared, :fetch, :reference, "https://duplicate.test/page"}
    Jobs.handle(request, {self(), make_ref()}, :sys.get_state(Store), nil)
  end

  defp hold_queue do
    pid = spawn_link(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end
end

defmodule Crawler.CssChargeTest do
  use Crawler.TestCase, async: false

  import Crawler.StoreInspection, only: [owned_by: 2]
  import Crawler.TestHelpers, only: [wait: 1]

  alias Crawler.Parser.CssSheets
  alias Crawler.Store

  defmodule Site do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{path_info: [count]} = conn, _opts) do
      links = for id <- 1..String.to_integer(count), do: ~s(<a href="/page/#{id}">x</a>)
      html(conn, links)
    end

    def call(%{path_info: ["page", id]} = conn, _opts),
      do: html(conn, ~s(<link rel="stylesheet" href="/#{id}/site.css">x))

    def call(%{path_info: [_id, "site.css"]} = conn, _opts) do
      conn
      |> put_resp_content_type("text/css")
      |> send_resp(200, ":root{--a:url(/a.png)}b{background:var(--a)}i{color:red}")
    end

    def call(conn, _opts), do: conn |> put_resp_content_type("image/png") |> send_resp(200, "png")

    defp html(conn, body),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, ["<html>", body])
  end

  # A group has the registration of its sheet, its result, and its record in the Store.
  @group_bytes 12_288

  test "the groups that a run keeps are charged for, each by a small amount" do
    few = measure(4)
    many = measure(24)
    groups = many.groups - few.groups
    assert groups == 20

    cache = many.cache - few.cache
    charged = many.receipts - few.receipts
    assert charged >= cache
    assert charged <= groups * @group_bytes

    assert many.held - few.held >= many.records - few.records
    assert many.held >= many.options
  end

  # What `Frontier.hold/3` charges is the part of a run's contexts that no job has.
  defp measure(count) do
    {:ok, opts} =
      Crawler.crawl("http://css-charge.test/#{count}",
        scope: make_ref(),
        max_depths: 3,
        assets: ["css"],
        respect_robots: false,
        retries: 0,
        req_options: [plug: Site, retry: false]
      )

    on_exit(fn -> Crawler.stop(opts) end)
    run = {opts.scope, opts.generation}
    wait(fn -> refute Crawler.running?(opts) end)
    wait(fn -> assert owned_by(:sys.get_state(CssSheets).jobs, opts.scope) == [] end)

    cache = inspect_in(CssSheets, &kept(&1.scopes[run]))
    cache_pid = Process.whereis(CssSheets)

    inspect_in(Store, fn state ->
      records = for {{^run, _group}, record} <- state.css_jobs, do: record
      held = state.scheduler.frontier.runs[run]
      contexts = for {_key, {_context, bytes, _jobs}} <- held.contexts, do: bytes

      %{
        groups: length(records),
        cache: cache,
        receipts:
          state.resources.receipts
          |> Map.values()
          |> Enum.filter(&(is_map_key(&1.holders, cache_pid) and &1.run == run))
          |> Enum.map(&(&1.actual + &1.metadata + &1.holders[cache_pid].metadata))
          |> Enum.sum(),
        records: kept({records, state.css_options[run]}) - kept(state.css_options[run]),
        options: kept(state.css_options[run]),
        held: held.context_bytes - Enum.sum(contexts)
      }
    end)
  end

  # A copy of a term loses what its parts share, so the owner measures it.
  defp inspect_in(server, fun) do
    caller = self()
    ref = make_ref()

    :sys.replace_state(server, fn state ->
      send(caller, {ref, fun.(state)})
      state
    end)

    assert_receive {^ref, result}
    result
  end

  defp kept(term), do: 8 * :erts_debug.size_shared(term)
end

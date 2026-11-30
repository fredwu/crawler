defmodule Crawler.Store.CommitHoldersTest do
  # Sync because the test observes every request that the Store receives.
  use Crawler.TestCase, async: false

  import Crawler.ManagedSnapshotHelpers

  alias Crawler.Parser.CssSheets
  alias Crawler.Store

  @grants Crawler.Store.Resources

  # A commit gives back the credit between a receipt's capacity and its payload.
  # A process that the receipt was reserved for could still use that credit, so
  # the caller may commit only once the process has ended. The Store and the
  # stylesheet cache hold a receipt before they receive its payload, which the
  # caller sends after the commit.
  test "no commit narrows a receipt while a process that it was reserved for runs", c do
    prefix = "/commit-#{System.unique_integer([:positive])}"
    links = for n <- 1..12, do: ~s(<a href="#{prefix}/#{n}">#{n}</a>)
    head = ~s(<link rel="stylesheet" href="#{prefix}/style.css">)
    serve(c.site, "#{prefix}/", "text/html", head <> Enum.join(links))
    for n <- 1..12, do: serve(c.site, "#{prefix}/#{n}", "text/html", "<p>page #{n}</p>")
    serve(c.site, "#{prefix}/style.css", "text/css", "a{background:url(shown.png)}")
    serve(c.site, "#{prefix}/shown.png", "image/png", "shown")

    observe()

    assert {:ok, opts} =
             start_crawl(c.url <> prefix <> "/",
               scope: make_ref(),
               save_to: archive_root(),
               assets: ["css", "images"],
               workers: 4,
               req_options: c.req_options
             )

    on_exit(fn -> Crawler.stop(opts) end)
    export = ready_export(opts)
    assert length(export.manifest["resources"]) >= 14
    :ok = :sys.remove(Store, {__MODULE__, self()})

    {reserved, commits} = observations([], [])
    helpers = Enum.uniq(for {_kind, holder} <- reserved, do: holder)
    # One render helper for each rewritten page and stylesheet, at least.
    assert length(helpers) >= 14
    assert length(commits) > length(helpers)
    assert Enum.flat_map(commits, & &1) == []
  end

  # A process that gave its grant back can still use what it allocated.
  for release? <- [false, true] do
    test "a commit beside a running process is seen (released before: #{release?})" do
      scope = make_ref()
      on_exit(fn -> Store.dispose_scope(scope) end)
      observe()

      holder =
        spawn(fn ->
          receive do
            {:release, receipt, from} -> send(from, {:released, Store.release_resource(receipt)})
          end

          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(holder, :kill) end)

      opts = %{scope: scope, max_analysis_bytes: 1_000_000, attempt_timeout: 5_000}

      Crawler.Execution.run(opts, fn owned ->
        {:ok, receipt} = Store.reserve_resource(owned, :scratch, 1_000, holder)

        if unquote(release?) do
          send(holder, {:release, receipt, self()})
          assert_receive {:released, :ok}
        end

        Store.commit_resource(receipt, 500)
      end)

      :ok = :sys.remove(Store, {__MODULE__, self()})
      assert {[{:scratch, ^holder}], [[^holder] | _]} = observations([], [])
    end
  end

  defp observe do
    test = self()
    services = [Process.whereis(Store), Process.whereis(CssSheets)]

    observer = fn
      held, {:in, {:"$gen_call", {caller, _tag}, request}}, _process ->
        held = holders(held)

        for {:reserve, kind, _bytes, holder} <- operations(request),
            holder not in [caller | services],
            do: send(test, {:reserved, kind, holder})

        for {commit, receipt} <- commits(request) do
          send(test, {:commit, commit, running(held, receipt, [caller | services])})
        end

        held

      held, _event, _process ->
        held
    end

    :ok = :sys.install(Store, {{__MODULE__, test}, observer, MapSet.new()})
    on_exit(fn -> :sys.remove(Store, {__MODULE__, test}) end)
  end

  defp operations({:execution, _lease, request}), do: operations(request)
  defp operations({:execution, _lease, request, _release}), do: operations(request)
  defp operations({:resources, _authority, operations, _release}), do: operations
  defp operations({:reserve_resource, _, kind, size, pid}), do: [{:reserve, kind, size, pid}]
  defp operations(_request), do: []

  # A receipt that the same batch reserves is not shared yet.
  defp commits(request) do
    own =
      case request do
        {:commit_resource, _, receipt, _} -> [{:commit, receipt}]
        {:commit_response_resource, _, receipt, _, _} -> [{:commit_response, receipt}]
        _ -> []
      end

    batch =
      for operation <- operations(request),
          elem(operation, 0) in [:commit, :commit_response],
          is_reference(elem(operation, 1)),
          do: {elem(operation, 0), elem(operation, 1)}

    own ++ batch
  end

  # Every grant so far, with the holders that gave theirs back.
  defp holders(held) do
    for [receipt, holder] <- :ets.match(@grants, {{:grant, :"$1", :"$2"}, :_, :_, :_}),
        into: held,
        do: {receipt, holder}
  end

  defp running(held, receipt, known) do
    for {^receipt, holder} <- held, holder not in known and Process.alive?(holder), do: holder
  end

  defp observations(reserved, commits) do
    receive do
      {:reserved, kind, holder} -> observations([{kind, holder} | reserved], commits)
      {:commit, _commit, running} -> observations(reserved, [running | commits])
    after
      0 -> {reserved, commits}
    end
  end

  defp serve(site, path, type, body) do
    ReqTestSite.stub(site, "GET", path, fn conn ->
      conn |> Plug.Conn.put_resp_header("content-type", type) |> Plug.Conn.resp(200, body)
    end)
  end

  defp archive_root do
    parent = Path.join(physical_tmp(), "commit-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    Path.join(parent, "archive")
  end
end

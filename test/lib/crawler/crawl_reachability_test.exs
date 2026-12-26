defmodule Crawler.CrawlReachabilityTest do
  # A response that no job uses gives way when another crawl needs its room, and is then
  # requested again. So no other crawl runs beside these.
  use Crawler.TestCase, async: false

  import Crawler.ManagedSnapshotHelpers,
    only: [read_resource: 2, ready_export: 1, relative_reference: 2]

  # The start page reaches /shared by a long way and by a short way. Only the short
  # way leaves enough depth for /below/2, and none reaches /below/3.
  @links %{
    "/start" => ["/long/1", "/short"],
    "/long/1" => ["/long/2"],
    "/long/2" => ["/shared"],
    "/short" => ["/shared"],
    "/shared" => ["/below/1"],
    "/below/1" => ["/below/2"],
    "/below/2" => ["/below/3"],
    "/below/3" => []
  }
  @max_depths 5
  @reachable ~w(/below/1 /below/2 /long/1 /long/2 /shared /short /start)

  # The first path waits until the second one was requested.
  @orders [long_first: {"/short", "/below/1"}, short_first: {"/long/2", "/below/2"}]

  for {order, {held, awaited}} <- @orders, workers <- [2, 8] do
    test "#{order} with #{workers} workers fetches each reachable page once", context do
      requests = serve(context, unquote(held), unquote(awaited))
      opts = crawl(context, workers: unquote(workers))

      await_idle(opts)
      assert requested(requests) == @reachable
    end
  end

  for {order, {held, awaited}} <- @orders do
    test "#{order} archives each reachable page", context do
      requests = serve(context, unquote(held), unquote(awaited))
      # An archive leaves a claim beside it, so the parent directory is new too.
      suffix = Base.encode16(:crypto.strong_rand_bytes(8))
      parent = Path.join(physical_tmp(), "reachability-" <> suffix)
      File.mkdir!(parent)
      File.chmod!(parent, 0o700)
      on_exit(fn -> remove(parent) end)

      export =
        context |> crawl(workers: 2, save_to: Path.join(parent, "archive")) |> ready_export()

      assert requested(requests) == @reachable
      assert archived(export, context.url) == @reachable
      assert_links_local(export, context.url)
    end
  end

  defp crawl(context, opts) do
    {:ok, crawl} =
      start_crawl(
        context.url <> "/start",
        [
          scope: unique_scope("reachability"),
          max_depths: @max_depths,
          req_options: context.req_options
        ] ++ opts
      )

    crawl
  end

  defp serve(context, held, awaited) do
    {:ok, requests} = Agent.start_link(fn -> [] end)

    for {path, links} <- @links do
      body = Enum.map_join(links, &~s(<a href="#{&1}">#{&1}</a>))

      ReqTestSite.stub(context.site, "GET", path, fn conn ->
        Agent.update(requests, &[path | &1])
        if path == held, do: await_request(requests, awaited)

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/html")
        |> Plug.Conn.resp(200, body)
      end)
    end

    requests
  end

  defp await_request(requests, path), do: wait(fn -> assert path in requested(requests) end)

  defp requested(requests), do: requests |> Agent.get(& &1) |> Enum.sort()

  # Each link of an archived page to an archived page opens one copy of it. That of
  # /shared is the copy that links to as much as the short way reached.
  defp assert_links_local(export, url) do
    resources = Enum.group_by(export.manifest["resources"], &path_of(&1["url"], url))

    copies =
      for {path, sources} <- resources, source <- sources, link <- @links[path], reduce: %{} do
        copies ->
          reference = reference(export, source, url <> link)

          if link in @reachable do
            assert %{"outcome" => "succeeded", "target" => id} = reference
            target = Enum.find(resources[link], &(&1["id"] == id))

            assert read_resource(export, source) =~
                     ~s(href="#{relative_reference(source, target)}")

            Map.update(copies, link, [id], &Enum.uniq([id | &1]))
          else
            assert reference["target"] == nil
            assert read_resource(export, source) =~ ~s(href="#{url}#{link}")
            copies
          end
      end

    assert Map.keys(copies) == @reachable -- ["/start"]
    assert Enum.all?(copies, &match?({_path, [_id]}, &1))
  end

  defp reference(export, source, url) do
    assert [reference] =
             Enum.filter(
               export.manifest["references"],
               &(&1["from"] == source["id"] and &1["url"] == url)
             )

    reference
  end

  defp path_of(online, url), do: String.replace_prefix(online, url, "")

  defp archived(export, url) do
    export.manifest["resources"]
    |> Enum.map(&path_of(&1["url"], url))
    |> Enum.uniq()
    |> Enum.sort()
  end
end

defmodule Crawler.CrawlSnapshotTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers

  alias Crawler.Store
  alias Crawler.StoreInspection

  test "a retired slower export cannot replace a newer complete archive", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("lifecycle-slow-save")
    page = "#{url}/lifecycle/slow-save"
    root = tmp("lifecycle-slow-save-#{System.unique_integer([:positive])}")
    on_exit(fn -> cleanup_exports([scope], root) end)
    {:ok, hits} = Agent.start_link(fn -> 0 end)

    ReqTestSite.stub(site, "GET", "/lifecycle/slow-save", fn conn ->
      count = Agent.get_and_update(hits, fn count -> {count, count + 1} end)

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
      |> Plug.Conn.resp(200, if(count == 0, do: "OLD", else: "NEW"))
    end)

    options = [url: page, scope: scope, store: Store, retries: 0, req_options: req_options]
    assert {:ok, old} = stage_copy(options ++ [save_to: Path.join(root, "old")])
    {first, holder, receipt} = hold_finalizer(old)
    assert File.dir?(receipt.stage)
    refute File.exists?(old.save_to)

    generation = Store.drop_scope(scope)
    refute generation == old.generation
    assert {:ok, fresh} = stage_copy(options ++ [save_to: Path.join(root, "new")])
    assert {:ok, :committed} = finalize_copy(fresh)
    export = ready_export(fresh)
    resource = resource_for_url(export, page)
    assert read_resource(export, resource) == "NEW"
    assert %Store.Page{body: "NEW", processed: true} = Store.find_processed({page, scope})

    send(holder, :release_save)
    assert {:error, _} = Task.await(first, 5_000)

    wait(fn ->
      refute File.exists?(receipt.stage)
      refute Process.alive?(holder)
    end)

    refute File.exists?(old.save_to)
    assert read_resource(export, resource) == "NEW"
    assert ready_export(fresh) == export
    cleanup_exports([scope], root)
  end

  test "concurrent exports of one destination keep one complete archive", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    page = "#{url}/lifecycle/bodies"
    a_scope = unique_scope("lifecycle-body-a")
    b_scope = unique_scope("lifecycle-body-b")
    root = tmp("lifecycle-bodies-#{System.unique_integer([:positive])}")
    destination = Path.join(root, "archive")
    on_exit(fn -> cleanup_exports([a_scope, b_scope], root) end)
    {:ok, hits} = Agent.start_link(fn -> 0 end)

    ReqTestSite.stub(site, "GET", "/lifecycle/bodies", fn conn ->
      count = Agent.get_and_update(hits, fn count -> {count, count + 1} end)

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
      |> Plug.Conn.resp(200, "BODY-#{count}")
    end)

    options = [
      url: page,
      save_to: destination,
      store: Store,
      req_options: req_options,
      max_body: 1024,
      max_analysis_bytes: 2_097_152,
      max_manifest_bytes: 1_048_576
    ]

    assert {:ok, first} = stage_copy(options ++ [scope: a_scope])
    {task, holder, receipt} = hold_finalizer(first)
    refute File.exists?(destination)
    assert File.dir?(receipt.stage)

    assert {:error, reason} =
             stage_copy(options ++ [scope: b_scope])

    assert reason == {:snapshot, :destination_owned}
    send(holder, :release_save)
    assert {:ok, :committed} = Task.await(task, 5_000)
    export = ready_export(first)
    assert [resource] = export.manifest["resources"]
    assert resource == resource_for_url(export, page)
    assert read_resource(export, resource) == "BODY-0"
    refute File.exists?(receipt.stage)
    assert Enum.sort(File.ls!(destination)) == ["manifest.json", "resources"]
    cleanup_exports([a_scope, b_scope], root)
  end

  test "stopping an export before commit removes private staging", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("lifecycle-stop-save")
    page = "#{url}/lifecycle/stop-save"

    destination =
      Path.join(tmp("lifecycle-stop-save-#{System.unique_integer([:positive])}"), "archive")

    root = Path.dirname(destination)
    on_exit(fn -> cleanup_exports([scope], root) end)

    ReqTestSite.stub(site, "GET", "/lifecycle/stop-save", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
      |> Plug.Conn.resp(200, "PARTIAL")
    end)

    assert {:ok, opts} =
             stage_copy(
               url: page,
               scope: scope,
               store: Store,
               save_to: destination,
               req_options: req_options
             )

    {task, holder, receipt} = hold_finalizer(opts)
    assert File.dir?(receipt.stage)
    assert File.regular?(Path.join(receipt.stage, "archive/manifest.json"))
    refute File.exists?(destination)
    assert :ok = Crawler.stop(opts)
    send(holder, :release_save)
    assert {:error, _} = Task.await(task, 5_000)

    wait(fn ->
      refute File.exists?(receipt.stage)
      refute Process.alive?(holder)
    end)

    refute File.exists?(destination)
    refute Store.find({page, scope})
    cleanup_exports([scope], root)
  end

  defp cleanup_exports(scopes, root) do
    owned = fn {{scope, _generation}, _record} -> Enum.any?(scopes, &(&1 === scope)) end
    exports = Enum.filter(:sys.get_state(Store).exports, owned)
    Enum.each(scopes, &Store.dispose_scope/1)

    wait(fn ->
      refute Enum.any?(:sys.get_state(Store).exports, owned)
      Enum.each(exports, &assert_filesystem_released/1)
    end)

    File.rm_rf!(root)
  end

  defp assert_filesystem_released({_run, record}) do
    if is_pid(record.filesystem), do: refute(Process.alive?(record.filesystem))

    case record.receipt do
      %{stage: stage} ->
        refute File.exists?(stage)

      _ ->
        :ok
    end
  end

  defp hold_finalizer(opts) do
    parent = self()

    task =
      Task.async(fn ->
        finalize_copy(opts, fn %{filesystem: %{receipt: receipt}} ->
          send(parent, {:staged, self(), receipt})

          receive do
            :release_save -> :ok
          after
            5_000 -> flunk("publication gate was not released")
          end
        end)
      end)

    assert_receive {:staged, holder, receipt}
    on_exit(fn -> send(holder, :release_save) end)
    {task, holder, receipt}
  end

  test "a raised finalizer clears staged work and permits a fresh retry", context do
    scope = unique_scope("raised-publication")
    page = context.url <> "/publication/failure.bin"
    parent = tmp(scope)
    root = Path.join(parent, "archive")
    observer = self()
    store = Process.whereis(Store)
    requests = :counters.new(1, [:atomics])
    on_exit(fn -> File.rm_rf(parent) end)

    ReqTestSite.expect(context.site, "GET", "/publication/failure.bin", fn conn ->
      :counters.add(requests, 1, 1)

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
      |> Plug.Conn.resp(200, "COMPLETE BODY")
    end)

    assert {:ok, failed} =
             stage_copy(
               url: page,
               scope: scope,
               retries: 2,
               max_pages: 1,
               store: Store,
               save_to: root,
               req_options: context.req_options
             )

    on_exit(fn -> Crawler.stop(failed) end)

    before_commit = fn %{filesystem: filesystem} ->
      assert File.regular?(Path.join(filesystem.receipt.stage, "archive/manifest.json"))
      refute File.exists?(root)
      send(observer, {:prepared_failure, filesystem})
      raise "publication callback failed"
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert_raise RuntimeError, "publication callback failed", fn ->
          finalize_copy(failed, before_commit)
        end

        assert_receive {:prepared_failure, filesystem}

        wait(fn ->
          assert {:ok, %{state: :failed, ready?: false, reason: {:snapshot, :export_failed}}} =
                   Crawler.export_status(failed)

          refute Process.alive?(filesystem.filesystem)
          refute File.exists?(filesystem.receipt.stage)
          refute File.exists?(filesystem.receipt.claim)
        end)

        assert Process.whereis(Store) == store
        assert Process.alive?(store)
        assert Store.current?(scope, failed.generation, failed.queue)
        assert Store.generation(scope) == failed.generation
        assert StoreInspection.pending_count(scope) == 0
        assert StoreInspection.inflight_count(scope) == 0
        assert Store.ops_count(scope) == 1
        assert :counters.get(requests, 1) == 1
        assert Store.find_processed({page, scope}).body == "COMPLETE BODY"
        refute File.exists?(root)
        assert :ok = Crawler.stop(failed)

        assert {:ok, retry} =
                 start_crawl(page,
                   scope: scope,
                   workers: 1,
                   retries: 2,
                   max_pages: 1,
                   store: Store,
                   save_to: Path.join(parent, "retry"),
                   req_options: context.req_options
                 )

        refute retry.generation == failed.generation
        export = ready_export(retry)
        assert :counters.get(requests, 1) == 2
        assert Store.find_processed({page, scope}).body == "COMPLETE BODY"
        resource = resource_for_url(export, page)
        assert resource["content_type"] == "application/octet-stream"
        assert read_resource(export, resource) == "COMPLETE BODY"
        assert Store.ops_count(scope) == 1
        assert StoreInspection.pending_count(scope) == 0
        assert StoreInspection.inflight_count(scope) == 0
      end)

    refute log =~ "publication callback failed"
  end

  test "rewritten scripts and styles open saved bytes without their original integrity hashes", %{
    site: site,
    url: url,
    req_options: req_options
  } do
    scope = unique_scope("offline-integrity")
    root = Path.join(tmp(), scope <> "-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    on_exit(fn -> File.rm_rf(root) end)
    page = "#{url}/index.html"
    script = "#{url}/app.js"
    dependency = "#{url}/chunk.js"
    stylesheet = "#{url}/app.css"
    image = "#{url}/image.png"
    script_source = ~s|import "./chunk.js";|
    css_source = ~s|.x{background:url("image.png")}|
    script_integrity = integrity(:sha256, script_source)
    css_integrity = integrity(:sha384, css_source)

    ReqTestSite.expect_once(site, "GET", "/index.html", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/html")
      |> Plug.Conn.resp(200, """
      <script type="module" src="app.js" integrity="#{script_integrity}"></script>
      <link rel="modulepreload" href="app.js" integrity="#{script_integrity}">
      <link rel="stylesheet" href="app.css" integrity="#{css_integrity}">
      """)
    end)

    for {path, content_type, body} <- [
          {"/app.js", "application/javascript", script_source},
          {"/chunk.js", "application/javascript", "export const value = 1;"},
          {"/app.css", "text/css", css_source},
          {"/image.png", "image/png", "image bytes"}
        ] do
      ReqTestSite.expect_once(site, "GET", path, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", content_type)
        |> Plug.Conn.resp(200, body)
      end)
    end

    {:ok, opts} =
      start_crawl(page,
        scope: scope,
        workers: 2,
        max_body: 1_048_576,
        max_analysis_bytes: 16_000_000,
        max_css_work: 5_000,
        max_css_pictures: 1_000,
        retries: 0,
        store: Store,
        save_to: root,
        assets: ["css", "js", "images"],
        req_options: req_options
      )

    on_exit(fn -> Crawler.stop(opts) end)

    wait(fn ->
      refute Crawler.running?(opts)
      assert Store.find_processed({dependency, scope})
      assert Store.find_processed({image, scope})
    end)

    export = ready_export(opts)
    source = resource_for_url(export, page)
    script_resource = edge_target(export, source, 0)
    preload_resource = edge_target(export, source, 1)
    stylesheet_resource = edge_target(export, source, 2)
    assert script_resource["url"] == script
    assert preload_resource["url"] == script
    assert stylesheet_resource["url"] == stylesheet
    saved_js = read_resource(export, script_resource)
    saved_css = read_resource(export, stylesheet_resource)
    refute saved_js == script_source
    refute saved_css == css_source
    refute integrity(:sha256, saved_js) == script_integrity
    refute integrity(:sha384, saved_css) == css_integrity
    saved_page = read_resource(export, source)
    refute saved_page =~ "integrity="
    {:ok, document} = Floki.parse_document(saved_page)
    [script_href] = Floki.attribute(document, "script", "src")
    [preload_href] = Floki.attribute(document, "link[rel=modulepreload]", "href")
    [stylesheet_href] = Floki.attribute(document, "link[rel=stylesheet]", "href")
    assert_opens(export, source, script_resource, script_href)
    assert_opens(export, source, preload_resource, preload_href)
    assert_opens(export, source, stylesheet_resource, stylesheet_href)

    for resource <- Enum.uniq([script_resource, preload_resource]) do
      target = reference_target(export, resource, dependency)
      [_, href] = Regex.run(~r/import "([^"]+)";/, read_resource(export, resource))
      assert_opens(export, resource, target, href)
      assert read_resource(export, target) == "export const value = 1;"
    end

    target = reference_target(export, stylesheet_resource, image)
    [_, href] = Regex.run(~r/url\("([^"]+)"\)/, saved_css)
    assert_opens(export, stylesheet_resource, target, href)
    assert read_resource(export, target) == "image bytes"
  end

  defp integrity(algorithm, body) do
    Atom.to_string(algorithm) <> "-" <> Base.encode64(:crypto.hash(algorithm, body))
  end
end

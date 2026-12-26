defmodule Crawler.ManagedSnapshotHelpers do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Crawler.StageHelpers, only: [with_context: 2]
  import Crawler.TestHelpers, only: [unique_scope: 1, wait: 2, remove: 1]

  alias Crawler.Deadline
  alias Crawler.Execution
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Paths
  alias Crawler.Export.Runtime
  alias Crawler.ExportLifecycleHelpers
  alias Crawler.Fetcher
  alias Crawler.Fetcher.HeaderPreparer
  alias Crawler.Fetcher.Recorder
  alias Crawler.Options
  alias Crawler.Parser
  alias Crawler.Parser.Prepared
  alias Crawler.RequestLog
  alias Crawler.StageHelpers
  alias Crawler.Store

  defmodule GateParser do
    def parse(%Crawler.Store.Page{opts: opts} = page) do
      for {url, role, observer, key} <- opts[:managed_test_gates] || [],
          url == page.url and role == opts[:html_tag] do
        send(
          observer,
          {:managed_parser_held, key, self(), opts[:content_type], page.source_revision,
           page.target_handle}
        )

        receive do
          {:managed_parser_release, ^key} -> :ok
        after
          Crawler.Deadline.remaining(opts.crawler_deadline) ->
            raise "managed parser gate was not released"
        end
      end

      Crawler.Parser.parse(page)
    end

    def parse(other), do: Crawler.Parser.parse(other)
  end

  @doc "The finished archive of `page`, whose targets are each requested once."
  def export(root, page, source, targets) do
    File.rmdir!(root)
    root = root <> "-#{System.pid()}-#{System.unique_integer([:positive])}"
    requests = RequestLog.new()

    route_key = fn url ->
      uri = url |> Crawler.URL.canonical() |> URI.parse()
      URI.to_string(%{uri | query: uri.query || ""})
    end

    routes =
      Map.new([{page, source, "text/html"} | targets], fn {url, body, type} ->
        {route_key.(url), {body, type}}
      end)

    plug = fn conn ->
      key = conn |> Plug.Conn.request_url() |> route_key.()
      RequestLog.record(requests, key)
      {body, type} = Map.fetch!(routes, key)
      conn |> Plug.Conn.put_resp_header("content-type", type) |> Plug.Conn.resp(200, body)
    end

    assert {:ok, opts} =
             Crawler.crawl(page,
               scope: unique_scope("managed-snapshot"),
               save_to: root,
               store: nil,
               workers: 1,
               max_body: 1_048_576,
               max_analysis_bytes: 16_777_216,
               max_depths: 3,
               respect_robots: false,
               req_options: [plug: plug, retry: false]
             )

    on_exit(fn ->
      Crawler.stop(opts)
      remove(root)
    end)

    export = ready_export(opts)

    assert RequestLog.frequencies(requests) ==
             Map.new(routes, fn {url, _} -> {url, 1} end)

    export
  end

  def ready_export(opts) do
    assert {:ok, %Deadline{} = deadline} = Store.run_deadline(opts[:scope], opts.generation)
    timeout = Deadline.remaining(deadline)

    status =
      wait(timeout, fn ->
        assert {:ok, status} = Crawler.export_status(opts)
        assert status.state in [:ready, :failed, :limited, :cancelled], inspect(status)
        status
      end)

    assert %{state: :ready, ready?: true, running?: false} = status, inspect(status)

    manifest = opts.save_to |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
    assert {:ok, %{id: id, ready?: true}} = Crawler.export_status(opts)
    assert manifest["id"] == id
    %{root: opts.save_to, manifest: manifest}
  end

  def resource_for_url(export, url) do
    {:ok, online} = Paths.online(url)
    matches = Enum.filter(export.manifest["resources"], &(&1["url"] == online))

    assert [resource] = matches,
           "expected one manifest resource for #{online}, got #{length(matches)}"

    resource
  end

  def resource_by_id(export, id) do
    assert [resource] = Enum.filter(export.manifest["resources"], &(&1["id"] == id))
    resource
  end

  def artifact_path(export, resource) do
    assert resource_by_id(export, resource["id"]) == resource
    assert Paths.relative_file?(resource["path"])
    path = Path.expand(resource["path"], export.root)
    assert String.starts_with?(path, Path.expand(export.root) <> "/resources/")
    assert File.regular?(path)
    path
  end

  def read_resource(export, resource), do: File.read!(artifact_path(export, resource))

  def edge_target(export, source, index) do
    assert [edge] =
             Enum.filter(export.manifest["references"], fn edge ->
               edge["from"] == source["id"] and edge["edge"] == index
             end)

    assert edge["outcome"] == "succeeded"
    resource_by_id(export, edge["target"])
  end

  def reference_target(export, source, url) do
    {:ok, online} = Paths.online(url)

    edges =
      Enum.filter(export.manifest["references"], fn edge ->
        edge["from"] == source["id"] and edge["url"] == online
      end)

    assert edges != []
    assert Enum.all?(edges, &(&1["outcome"] == "succeeded"))
    assert [id] = edges |> Enum.map(& &1["target"]) |> Enum.uniq()
    resource_by_id(export, id)
  end

  def relative_reference(source, target, fragment \\ "") do
    assert {:ok, href} = Paths.relative(source["path"], target["path"])
    href <> fragment
  end

  def assert_opens(export, source, target, href, fragment \\ "") do
    uri = URI.parse(href)
    assert is_nil(uri.scheme) and is_nil(uri.host) and is_nil(uri.query)
    assert ((uri.fragment && "#" <> uri.fragment) || "") == fragment
    opened = Path.expand(URI.decode(uri.path), Path.dirname(artifact_path(export, source)))
    assert opened == artifact_path(export, target)
    assert File.read!(opened) == read_resource(export, target)
    target
  end

  def assert_points(body, from_url, target_url, export, fragment \\ "") do
    source = resource_for_url(export, from_url)
    target = reference_target(export, source, target_url)
    href = relative_reference(source, target, fragment)
    assert body =~ href
    assert_opens(export, source, target, href, fragment)
  end

  def assert_link_opens(export, source, target) when is_map(source) and is_map(target) do
    href = relative_reference(source, target)
    assert read_resource(export, source) =~ href
    assert_opens(export, source, target, href)
  end

  def stage_copy(options, context_transform \\ &Function.identity/1) do
    opts = options |> Map.new() |> Options.assign_defaults() |> Store.bind_run()
    assert is_map(opts)
    assert is_nil(opts.queue)

    result = Execution.run_job(opts, &produce_copy(&1, context_transform))

    case result do
      :ok -> {:ok, opts}
      error -> error
    end
  end

  defp produce_copy(owned, context_transform) do
    with {:ok, _} <- Recorder.admitted(owned),
         {:ok, response} <- Fetcher.control_request(owned) do
      opts =
        response
        |> Req.get_headers_list()
        |> HeaderPreparer.prepare(owned)
        |> Map.put(:source_revision, Req.Response.get_private(response, :crawler_source_revision))
        |> Map.put(:referrer_url, Req.Response.get_private(response, :crawler_url) || owned.url)

      assert not Crawler.MediaType.text?(opts.content_type)
      assert not Crawler.MediaType.javascript?(opts.content_type)
      assert Crawler.MediaType.document_mode(opts.content_type) != :xml
      assert {:ok, prepared} = Parser.prepare_for_parse(response.body, opts)

      credit = %{
        retained: [],
        backing: [Req.Response.get_private(response, :crawler_response_receipt)],
        unavailable: 0
      }

      with {:ok, _} <- Recorder.maybe_store_page(response.body, opts),
           :ok <-
             with_context(
               owned,
               &produce_copy_context(owned, prepared, credit, &1, context_transform)
             ) do
        Store.complete_page({owned.url, owned.scope}, owned.generation, owned.queue, nil, false)
        :ok
      end
    end
  end

  defp produce_copy_context(owned, prepared, credit, export, transform) do
    with {:ok, filesystem} <- Crawler.Export.Client.filesystem(owned, export.epoch) do
      runtime = transform.(Runtime.new(owned, export.epoch, export.job, filesystem))

      with :ok <- StageHelpers.source(runtime, prepared, credit, export.assignment) do
        with_context(owned, &stage_copy_current(runtime, prepared, credit, &1))
      end
    end
  end

  defp stage_copy_current(runtime, prepared, credit, current) do
    assert Prepared.emit_bound(prepared, fn _, _ -> flunk("opaque callback") end, fn _, _ ->
             flunk("opaque observation")
           end) == []

    case StageHelpers.stage(runtime, prepared, credit, current.assignment, %{}) do
      {:ok, _version} -> :ok
      error -> error
    end
  end

  def finalize_copy(opts, before_commit \\ fn _ -> :ok end) do
    with {:ok, closed} <- close_when_settled(opts) do
      Execution.run_finalizer(Map.merge(opts, closed), fn owned ->
        with_context(owned, &finalize_copy_context(owned, closed, &1, before_commit))
      end)
    end
  end

  # An export whose discovered work has not settled answers :busy, and closes
  # once that work settles.
  defp close_when_settled(opts) do
    wait(5_000, fn ->
      result = ExportLifecycleHelpers.close_export(opts)
      refute result == :busy
      result
    end)
  end

  defp finalize_copy_context(owned, closed, export, before_commit) do
    with {:ok, filesystem} <- Crawler.Export.Client.filesystem(owned, export.epoch) do
      runtime = Runtime.new(owned, export.epoch, export.job, filesystem)
      seal_copies(owned, closed, runtime, filesystem, before_commit)
    end
  end

  defp seal_copies(owned, closed, runtime, filesystem, before_commit) do
    with :ok <- prepare_copies(owned, closed, nil),
         {:ok, payload, receipt} <-
           Crawler.Export.Client.seal(owned, closed.epoch, closed.close_token) do
      try do
        commit_copies(owned, closed, runtime, filesystem, payload, before_commit)
      after
        Store.release_resource(receipt)
      end
    end
  end

  defp prepare_copies(owned, closed, cursor) do
    case Crawler.Export.Client.prepare(owned, closed.epoch, closed.close_token, cursor) do
      {:ok, {:more, next}} -> prepare_copies(owned, closed, next)
      {:ok, :done} -> :ok
      error -> error
    end
  end

  defp commit_copies(owned, closed, runtime, filesystem, payload, before_commit) do
    snapshot = payload.snapshot

    with :ok <- render_copies(owned, runtime, payload),
         {:ok, manifest_operation} <- public_manifest(owned, runtime, snapshot),
         {:ok, prepared} <- Runtime.prepare(runtime) do
      before_commit.(%{
        runtime: runtime,
        owned: owned,
        filesystem: filesystem,
        snapshot: snapshot,
        closed: closed,
        prepared: prepared,
        manifest_operation: manifest_operation
      })

      Crawler.Export.Client.commit(
        owned,
        closed.epoch,
        closed.close_token,
        snapshot.seal_token,
        prepared,
        manifest_operation
      )
    end
  end

  defp render_copies(owned, runtime, payload) do
    snapshot = payload.snapshot

    Enum.reduce_while(snapshot.artifacts, :ok, fn {target, artifact}, :ok ->
      assert artifact.render_mode == :copy
      bytes = payload.staged[artifact.source_handle].bytes
      rendered = {snapshot.seal_token, target}

      case workspace(
             owned,
             bytes,
             &StageHelpers.link(runtime, snapshot, target, payload.staged, rendered, &1)
           ) do
        {:ok, _operation} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Funds the manifest like `Crawler.Export.Runner`.
  defp public_manifest(owned, runtime, snapshot) do
    entries = Finalizer.add_entries(Finalizer.entries(), snapshot)

    workspace(
      owned,
      Finalizer.manifest_bytes(entries),
      &Runtime.public_manifest(runtime, snapshot.id, entries, &1)
    )
  end

  defp workspace(owned, bytes, consume) do
    with {:ok, receipt} <- Store.reserve_resource(owned, :snapshot, bytes) do
      try do
        credit = %{retained: [], backing: [], overlap: receipt, unavailable: 0}
        with {:ok, funding} <- Store.resource_funding(owned, credit), do: consume.(funding)
      after
        Store.release_resource(receipt)
      end
    end
  end
end

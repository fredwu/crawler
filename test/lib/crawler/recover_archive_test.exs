defmodule Crawler.RecoverArchiveTest do
  use ExUnit.Case, async: true

  import Crawler.FilesystemHelpers, only: [staging: 1]
  import Crawler.ManagedSnapshotHelpers, only: [ready_export: 1]
  import Crawler.TestHelpers

  alias Crawler.QuietVM
  alias Crawler.Snapper

  @after_compile QuietVM

  @page "https://example.test/"
  @id "recovered000000000000001"
  @snapshot "resources/#{@id}.html"

  setup do
    root = tmp(unique_scope("recover-archive"))
    on_exit(fn -> remove(root) end)
    %{root: root, archive: Path.join(root, "archive")}
  end

  test "frees the archive of a crawl whose VM was killed", %{root: root, archive: archive} do
    vm = start_vm()
    :ok = QuietVM.run(vm, fn -> held_crawl(archive) end)
    wait(fn -> assert [_ | _] = staged_files(root) end)
    QuietVM.kill(vm)

    assert {:ok, blocked} = Crawler.crawl(@page, options(archive, &page/1))
    reason = {:snapshot, :destination_owned}

    wait(fn ->
      assert {:ok, %{state: :failed, reason: ^reason}} = Crawler.export_status(blocked)
    end)

    Crawler.stop(blocked)

    assert Crawler.recover_archive(archive, owners_stopped: true) == {:ok, :recovered}
    assert staging(root) == []
    refute File.exists?(archive)

    assert {:ok, opts} = Crawler.crawl(@page, options(archive, &page/1))
    on_exit(fn -> Crawler.stop(opts) end)
    assert %{manifest: %{"resources" => [_ | _]}} = ready_export(opts)
    await_idle(opts)
    assert Crawler.recover_archive(archive, owners_stopped: true) == {:ok, :published}

    remove(archive)
    assert Crawler.recover_archive(archive, owners_stopped: true) == {:ok, :recovered}
    assert Crawler.recover_archive(archive, owners_stopped: true) == {:error, :not_found}
  end

  test "frees the file of a snapshot whose VM was killed", %{root: root} do
    assert {:ok, %{path: @snapshot}} = Snapper.snap("old", snapshot(root))
    old = File.read!(Path.join(root, @snapshot))

    vm = start_vm()
    :ok = QuietVM.run(vm, fn -> held_snapshot(root) end)
    QuietVM.kill(vm)

    owned = {:error, {:snapshot, :acquire, :destination_owned}}
    assert Snapper.snap("new", snapshot(root)) == owned
    options = [snapshot: @snapshot, owners_stopped: true]
    assert Crawler.recover_archive(root, options) == {:ok, :recovered}
    assert File.read!(Path.join(root, @snapshot)) == old
    assert staging(root) == []

    assert {:ok, %{path: @snapshot}} = Snapper.snap("new", snapshot(root))
    assert File.read!(Path.join(root, @snapshot)) =~ "new"
    assert Crawler.recover_archive(root, options) == {:error, :not_found}
  end

  test "does nothing without the confirmation, and refuses a live owner", %{root: root} do
    blocked = fn ->
      for options <- [[], [owners_stopped: false], [owners_stopped: "true"]] do
        options = [snapshot: @snapshot] ++ options
        assert Crawler.recover_archive(root, options) == {:error, :not_confirmed}
      end

      options = [snapshot: @snapshot, owners_stopped: true]
      assert Crawler.recover_archive(root, options) == {:error, :live_owner}
    end

    assert {:ok, _artifact} =
             Snapper.snap("live", Map.put(snapshot(root), :before_publish, blocked))

    assert Crawler.recover_archive(root) == {:error, :not_confirmed}
    assert_raise ArgumentError, fn -> Crawler.recover_archive(root, force: true) end
  end

  defp start_vm do
    vm = QuietVM.start(__MODULE__)
    on_exit(fn -> QuietVM.stop(vm) end)
    vm
  end

  defp held_crawl(archive) do
    {:ok, _started} = Application.ensure_all_started(:crawler)
    observer = self()

    plug = fn
      %{request_path: "/next"} ->
        send(observer, :requested)
        Process.sleep(:infinity)

      conn ->
        page(conn)
    end

    {:ok, _opts} = Crawler.crawl(@page, options(archive, plug))
    receive do: (:requested -> :ok)
  end

  defp held_snapshot(root) do
    observer = self()

    hold = fn ->
      send(observer, :staged)
      Process.sleep(:infinity)
    end

    spawn(fn -> Snapper.snap("cut off", Map.put(snapshot(root), :before_publish, hold)) end)
    receive do: (:staged -> :ok)
  end

  defp options(archive, plug) do
    [
      scope: unique_scope("recover-archive"),
      save_to: archive,
      respect_robots: false,
      req_options: [plug: plug, retry: false]
    ]
  end

  defp page(conn) do
    body = if conn.request_path == "/", do: ~s(<a href="/next">next</a>), else: "next"
    conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
  end

  defp snapshot(root),
    do: %{public_id: @id, save_to: root, url: @page, content_type: "text/html", html_tag: "a"}

  defp staged_files(root) do
    root
    |> Path.join(".crawler-fs-claims/archive/.crawler-fs-*/{source,archive}/**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
  end
end

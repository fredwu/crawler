defmodule Crawler.Snapper.SharedRootTest do
  # Snapshots that are saved below one root at the same time, and beside an archive.
  use ExUnit.Case, async: true

  import Crawler.FilesystemHelpers
  import Crawler.TestHelpers, only: [tmp: 1, unique_scope: 1, remove: 1]

  alias Crawler.Export.Filesystem, as: FS
  alias Crawler.Snapper

  setup do
    root = tmp(unique_scope("shared-root"))
    on_exit(fn -> remove(root) end)
    %{root: root}
  end

  test "four writers save 200 files", %{root: root} do
    saved =
      1..200
      |> Task.async_stream(&snap(root, &1), max_concurrency: 4, timeout: :infinity)
      |> Enum.map(fn {:ok, {:ok, artifact}} -> artifact.path end)

    assert length(Enum.uniq(saved)) == 200

    for {path, number} <- Enum.with_index(saved, 1),
        do: assert(File.read!(Path.join(root, path)) == "file #{number}")

    assert staging(root) == []
    assert File.ls!(Path.join(root, ".crawler-fs-claims")) == [".crawler-fs-owner"]
  end

  test "one of several writers of the same file holds it", %{root: root} do
    observer = self()

    writers =
      for number <- 1..4 do
        Task.async(fn ->
          receive do: (:go -> :ok)
          result = snap(root, 1, "writer #{number}", fn -> hold(observer) end)
          send(observer, :returned)
          result
        end)
      end

    for writer <- writers, do: send(writer.pid, :go)
    assert_receive {:held, holder}
    for _refused <- 1..3, do: assert_receive(:returned)
    send(holder, :release)

    results = Task.await_many(writers)
    owned = {:error, {:snapshot, :acquire, :destination_owned}}
    assert Enum.count(results, &(&1 == owned)) == 3
    assert [{:ok, %{path: path}}] = Enum.reject(results, &(&1 == owned))
    assert File.read!(Path.join(root, path)) =~ ~r/\Awriter \d\z/
  end

  test "a snapshot that fails leaves the ones beside it alone", %{root: root} do
    first = fn ->
      assert {:ok, _artifact} = snap(root, 2)

      assert_raise RuntimeError, fn -> snap(root, 3, "third", fn -> raise "failed" end) end
      assert File.ls!(Path.join(root, "resources")) == [name(2)]
    end

    assert {:ok, _artifact} = snap(root, 1, "file 1", first)
    assert Enum.sort(File.ls!(Path.join(root, "resources"))) == [name(1), name(2)]
    assert staging(root) == []
  end

  # The last step before a snapshot renames its file is the check of its directory.
  test "a snapshot that fails first leaves the directory for the live one", %{root: root} do
    {:ok, live, _receipt} = FS.acquire_file(root, "resources/live.bin")
    :ok = write_new(live, :archive, "resources/live.bin", "live")

    {:ok, failed, _receipt} = FS.acquire_file(root, "resources/failed.bin")
    :ok = write_new(failed, :archive, "resources/failed.bin", "failed")
    {:ok, _prepared} = FS.prepare(failed)
    {:ok, prepared} = FS.prepare(live)
    assert FS.abort(failed) == {:ok, :aborted}

    assert FS.promote(prepared) == :ok
    assert FS.abort(live) == {:ok, :promoted}
    assert File.ls!(Path.join(root, "resources")) == ["live.bin"]
  end

  test "spellings of one file on this filesystem are one claim", %{root: root} do
    for {name, alias_name} <- [{"resources/a.bin", "Resources/A.bin"}, {"é.bin", "e\u0301.bin"}] do
      {:ok, owner, _receipt} = FS.acquire_file(root, name)
      same? = same_name?(root, Path.basename(name), Path.basename(alias_name))

      case FS.acquire_file(root, alias_name) do
        {:error, reason} -> assert {same?, reason} == {true, :destination_owned}
        {:ok, other, _receipt} -> assert {same?, FS.abort(other)} == {false, {:ok, :aborted}}
      end

      assert FS.abort(owner) == {:ok, :aborted}
    end
  end

  test "a symlink above a claim takes nothing out of the registry", %{root: root} do
    claims = Path.join(root, ".crawler-fs-claims")
    outside = Path.join(root, "outside")
    file = "resources/one.bin"

    {:ok, owner, _receipt} = FS.acquire_file(root, "other/one.bin")
    assert FS.abort(owner) == {:ok, :aborted}

    for link <- ["resources", "resources/.crawler-fs-shared"] do
      File.mkdir_p!(Path.join(outside, ".crawler-fs-shared"))
      File.mkdir_p!(Path.dirname(Path.join(claims, link)))
      File.ln_s!(outside, Path.join(claims, link))

      assert FS.acquire_file(root, file) == {:error, :unsafe_path}
      assert acquire(root, "resources") == {:error, :destination_owned}
      assert File.ls!(outside) == [".crawler-fs-shared"]
      assert File.ls!(Path.join(outside, ".crawler-fs-shared")) == []
      File.rm!(Path.join(claims, link))
    end
  end

  test "an archive holds its name alone", %{root: root} do
    {:ok, archive, _receipt} = acquire(root, "resources")
    owned = {:error, {:snapshot, :acquire, :destination_owned}}
    assert snap(root, 1) == owned
    assert FS.abort(archive) == {:ok, :aborted}

    blocked = fn ->
      assert acquire(root, "resources") == {:error, :destination_owned}
      assert {:ok, _artifact} = snap(root, 2)
      assert acquire(root, "resources") == {:error, :destination_exists}
    end

    assert {:ok, _artifact} = snap(root, 1, "file 1", blocked)
  end

  test "an archive and a snapshot that race for one name exclude each other", %{root: root} do
    for round <- 1..30 do
      name = "name-#{round}"
      gate = make_ref()

      claims =
        for claim <- [
              fn -> acquire(root, name) end,
              fn -> FS.acquire_file(root, name <> "/one.bin") end,
              fn -> FS.acquire_file(root, name <> "/two.bin") end
            ] do
          Task.async(fn ->
            receive do: (^gate -> :ok)
            result = claim.()
            receive do: (:end -> :ok)
            with {:ok, owner, _receipt} <- result, do: FS.abort(owner)
          end)
        end

      for claim <- claims, do: send(claim.pid, gate)
      for claim <- claims, do: send(claim.pid, :end)
      [archive | snapshots] = Task.await_many(claims)
      assert archive in [{:ok, :aborted}, {:error, :destination_owned}]
      assert Enum.all?(snapshots, &(&1 in [{:ok, :aborted}, {:error, :destination_owned}]))
    end

    assert staging(root) == []
    assert File.ls!(Path.join(root, ".crawler-fs-claims")) == [".crawler-fs-owner"]
  end

  defp snap(root, number, body \\ nil, before_publish \\ fn -> :ok end) do
    Snapper.snap(body || "file #{number}", %{
      public_id: id(number),
      save_to: root,
      url: "https://example.test/#{number}",
      content_type: "application/octet-stream",
      before_publish: before_publish
    })
  end

  defp id(number), do: "shared" <> String.pad_leading(Integer.to_string(number), 20, "0")
  defp name(number), do: id(number) <> ".bin"

  defp hold(observer) do
    send(observer, {:held, self()})
    receive do: (:release -> :ok)
  end

  defp same_name?(root, name, alias_name) do
    probe = Path.join(root, "probe-" <> name)
    File.write!(probe, "")
    File.exists?(Path.join(root, "probe-" <> alias_name))
  end
end

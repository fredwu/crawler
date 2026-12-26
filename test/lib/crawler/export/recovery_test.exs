defmodule Crawler.Export.RecoveryTest do
  use ExUnit.Case, async: true

  import Crawler.FilesystemHelpers
  import Crawler.TestHelpers, only: [physical_tmp: 0, remove: 1]

  alias Crawler.Export.Filesystem, as: FS
  alias Crawler.Export.Filesystem.Journal
  alias Crawler.Export.Filesystem.Policy
  alias Crawler.Export.Filesystem.Record
  alias Crawler.Export.Filesystem.Recovery
  alias Crawler.QuietVM

  @after_compile QuietVM

  @file_path "resources/one.bin"

  # Where the VM of an owner can stop, and what a recovery finds there. The last one
  # leaves the file server of the VM blocked.
  @points [
    claimed: :recovered,
    file_written: :recovered,
    file_announced: :recovered,
    file_created: :recovered,
    frame_cut_off: :recovered,
    prepared: :recovered,
    promoted: :published,
    recovery_took_staging: :recovered,
    recovery_took_staging_after_promotion: :published,
    recovery_removed_a_file: :recovered,
    recovery_removed_staging: :recovered,
    directory_created: :recovered,
    directory_announced: :recovered
  ]

  setup_all do
    roots =
      for mode <- [:archive, :snapshot], into: %{} do
        roots = for {point, _expected} <- @points, do: {point, new_root(point)}
        vm = start_vm()
        for {point, root} <- roots, do: in_owner(vm, fn -> stop_at(point, root, mode) end)
        QuietVM.kill(vm)
        {mode, Map.new(roots)}
      end

    on_exit(fn -> for {_mode, of_mode} <- roots, {_, root} <- of_mode, do: remove(root) end)
    %{roots: roots}
  end

  setup do
    root = new_root(:own)
    on_exit(fn -> remove(root) end)
    %{root: root}
  end

  for mode <- [:archive, :snapshot], {point, expected} <- @points do
    test "#{mode}: recovers after the VM died at #{point}", %{roots: roots} do
      mode = unquote(mode)
      root = roots[mode][unquote(point)]
      saved = saved_file(root, mode)

      assert {:error, reason} = publish(root, mode)
      assert reason in [:destination_owned, :destination_exists]
      assert recover_claim(root, mode) == {:ok, unquote(expected)}
      assert staging(root) == []
      assert File.read!(Path.join(root, "resources/unrelated.bin")) == "keep"

      case {unquote(expected), mode} do
        {:recovered, _mode} ->
          refute File.exists?(saved)
          assert recover_claim(root, mode) == {:error, :not_found}
          assert publish(root, mode) == :ok

        {:published, :archive} ->
          assert File.read!(saved) == "one"
          assert recover_claim(root, mode) == {:ok, :published}
          assert publish(root, mode) == {:error, :destination_exists}

        {:published, :snapshot} ->
          assert File.read!(saved) == "one"
          assert recover_claim(root, mode) == {:error, :not_found}
          assert publish(root, mode) == :ok
      end

      assert staging(root) == []
    end
  end

  describe "a recovery that races a publication" do
    for mode <- [:archive, :snapshot] do
      test "#{mode}: the owner cannot publish once its staging is taken", %{root: root} do
        mode = unquote(mode)
        {receipt, prepared} = prepared(root, mode)

        assert {:ok, taken} = Recovery.take_staging(receipt)
        assert {:error, _reason} = FS.promote(prepared)
        assert Recovery.settle(taken) == {:ok, :aborted}
        refute File.exists?(saved_file(root, mode))
        assert staging(root) == []
      end

      test "#{mode}: a publication just before the takeover stays whole", %{root: root} do
        mode = unquote(mode)
        {receipt, prepared} = prepared(root, mode)

        assert :ok = FS.promote(prepared)
        assert {:ok, taken} = Recovery.take_staging(receipt)
        assert Recovery.settle(taken) == {:ok, :promoted}
        assert File.read!(saved_file(root, mode)) == "one"
        assert staging(root) == []
      end
    end

    test "a VM that was not stopped gets a whole archive or none", %{root: root} do
      vm = start_vm()

      for number <- 1..12 do
        destination = "archive-#{number}"

        in_owner(vm, fn ->
          {:ok, owner, _receipt} = acquire(root, destination)
          for name <- 1..5, do: :ok = write_new(owner, :archive, "dir/#{name}.bin", "one")
          {:ok, prepared} = FS.prepare(owner)
          Process.put(:prepared, prepared)
        end)
        |> then(fn {holder, _result} ->
          promotion =
            Task.async(fn -> ask(vm, holder, fn -> FS.promote(Process.get(:prepared)) end) end)

          recovery = FS.recover(Path.join(root, destination), nil)
          assert_whole(Path.join(root, destination), Task.await(promotion), recovery)
        end)
      end

      assert staging(root) == []
    end
  end

  defp assert_whole(archive, :ok, {:ok, :published}),
    do: assert(length(File.ls!(Path.join(archive, "dir"))) == 5)

  defp assert_whole(archive, {:error, _reason}, {:ok, :recovered}),
    do: refute(File.exists?(archive))

  describe "an owner in this VM" do
    for mode <- [:archive, :snapshot] do
      test "#{mode}: is refused while it lives", %{root: root} do
        mode = unquote(mode)
        {:ok, owner, receipt} = claim(root, mode)
        :ok = write_new(owner, :archive, @file_path, "one")
        before = tree(root)

        assert recover_claim(root, mode) == {:error, :live_owner}
        assert tree(root) == before

        {:ok, prepared} = FS.prepare(owner)
        assert recover_claim(root, mode) == {:error, :live_owner}
        assert :ok = FS.promote(prepared)
        assert recover_claim(root, mode) == {:error, :live_owner}
        assert FS.abort(owner) == {:ok, :promoted}
        assert File.read!(saved_file(root, mode)) == "one"
        refute File.exists?(receipt.stage)
      end

      test "#{mode}: is recovered after it was killed", %{root: root} do
        mode = unquote(mode)
        _receipt = dead_claim(root, mode)
        assert recover_claim(root, mode) == {:ok, :recovered}
        assert publish(root, mode) == :ok
      end
    end

    test "a process that only has the same name as the owner is not the owner", %{root: root} do
      receipt = dead_claim(root, :archive)
      rewrite(receipt, %{owner: List.to_string(:erlang.pid_to_list(self()))})
      assert recover_claim(root, :archive) == {:ok, :recovered}
    end

    test "one recovery of a claim at a time", %{root: root} do
      receipt = dead_claim(root, :archive)
      lock = {{Recovery, receipt.claim_id}, self()}
      assert :global.set_lock(lock, [node()], 0)

      recovery = Task.async(fn -> recover_claim(root, :archive) end)
      assert Task.await(recovery) == {:error, :live_owner}

      :global.del_lock(lock, [node()])
      assert recover_claim(root, :archive) == {:ok, :recovered}
    end
  end

  describe "a changed record" do
    for {name, content, reason} <- [
          {"garbage", "garbage", :invalid_record},
          {"a compressed term", :erlang.term_to_binary(List.duplicate(0, 9999), [:compressed]),
           :invalid_record},
          {"no record of this kind", :erlang.term_to_binary({2, %{id: "one"}}), :invalid_record},
          {"the version 1", :erlang.term_to_binary({1, "id", "archive"}), :unsupported_record},
          {"more than a record", String.duplicate("x", 5000), :oversized_record}
        ] do
      test "#{name} is refused", %{root: root} do
        receipt = dead_claim(root, :archive)
        File.write!(Path.join(receipt.claim, "owner"), unquote(content))
        assert_refused(root, :archive, unquote(reason))
      end
    end

    for {name, changes, reason} <- [
          {"a relative stage", quote(do: %{id: "../../unrelated"}), :invalid_record},
          {"no process", quote(do: %{owner: "somebody"}), :invalid_record},
          {"a node of its own", quote(do: %{owner: "<1.2.3>"}), :invalid_record},
          {"another archive", quote(do: %{destination: "other"}), :enoent},
          {"a path for a name", quote(do: %{destination: "../archive"}), :invalid_record},
          {"a snapshot", quote(do: %{file_path: "archive/one.bin"}), :invalid_record},
          {"other limits", quote(do: %{limits: %{max_files: 1}}), :invalid_record},
          {"no areas", quote(do: %{area_ids: %{}}), :invalid_record},
          {"another root", quote(do: %{root_id: {:directory, 1, 1, 1}}), :ownership_changed},
          {"another claim", quote(do: %{claim_id: {:directory, 1, 1, 1}}), :ownership_changed},
          {"another stage", quote(do: %{stage_id: {:directory, 1, 1, 1}}), :ownership_changed},
          {"another journal", quote(do: %{journal_id: {:regular, 1, 1, 1}}), :ownership_changed}
        ] do
      test "a record that names #{name} is refused", %{root: root} do
        root |> dead_claim(:archive) |> rewrite(unquote(changes))
        assert_refused(root, :archive, unquote(reason))
      end
    end

    test "a claim without a record is refused", %{root: root} do
      receipt = dead_claim(root, :archive)
      File.rm!(Path.join(receipt.claim, "owner"))
      assert_refused(root, :archive, :incomplete_record)

      snapshot = dead_claim(root, :snapshot)
      File.rm!(Path.join(snapshot.claim, "owner"))
      assert_refused(root, :snapshot, :incomplete_record)
    end

    test "symlinks in place of the claim, its record, journal or staging are refused", %{
      root: root
    } do
      for {name, reason} <- [
            claim: :unsafe_root,
            owner: :invalid_record,
            journal: :ownership_changed,
            stage: :ownership_changed
          ] do
        receipt = dead_claim(root, :archive)

        path =
          case name do
            :claim -> receipt.claim
            :stage -> receipt.stage
            file -> Path.join(receipt.claim, Atom.to_string(file))
          end

        moved = Path.join(root, "moved")
        File.rename!(path, moved)
        File.ln_s!(moved, path)
        assert_refused(root, :archive, reason)

        File.rm!(path)
        File.rename!(moved, path)
        assert recover_claim(root, :archive) == {:ok, :recovered}
      end
    end

    test "a registry that is not Crawler's is refused", %{root: root} do
      receipt = dead_claim(root, :archive)
      File.rm!(Path.join(Path.dirname(receipt.claim), ".crawler-fs-owner"))
      assert_refused(root, :archive, :destination_owned)
    end
  end

  describe "a changed journal" do
    for {name, frame} <- [
          {"an area of its own", {:path, :root, "resources/unrelated.bin"}},
          {"a path that leaves the area",
           {:path, :archive, "../../../../resources/unrelated.bin"}},
          {"an absolute path", {:path, :archive, "/etc/passwd"}},
          {"an identity without a path", {:created, {:regular, 1, 1, 1}}},
          {"an outcome without a promotion", {:outcome, :promoted}},
          {"a promotion of another path", {:promoting, "../../resources/unrelated.bin"}},
          {"another frame", {:delete, "resources"}}
        ] do
      test "#{name} is refused, and no file outside the staging area goes", %{root: root} do
        receipt = dead_claim(root, :archive)
        append(receipt, unquote(Macro.escape(frame)))
        assert_refused(root, :archive, :invalid_journal)
      end
    end

    test "an entry with another identity stays, with its claim", %{root: root} do
      receipt = dead_claim(root, :archive)
      staged = Path.join([receipt.stage, "archive", @file_path])
      File.rename!(staged, staged <> ".old")
      File.write!(staged, "somebody's")

      assert recover_claim(root, :archive) == {:error, {:refused, :ownership_changed}}
      assert File.read!(Path.join([receipt.stage <> "-taken", "archive", @file_path])) =~ "some"
      assert publish(root, :archive) == {:error, :destination_owned}
    end

    test "an entry without an identity goes only if it can be this claim's", %{root: root} do
      for create <- [&File.ln_s!(root, &1), &full_directory/1] do
        receipt = dead_claim(root, :archive)
        append(receipt, {:path, :source, "unknown"})
        create.(Path.join([receipt.stage, "source", "unknown"]))

        assert {:error, {:refused, _reason}} = recover_claim(root, :archive)
        assert File.read!(Path.join(root, "resources/unrelated.bin")) == "keep"
        assert publish(root, :archive) == {:error, :destination_owned}
        File.rm_rf!(receipt.claim)
      end
    end

    test "an entry without an identity stays when a directory above it is another one", %{
      root: root
    } do
      for {area, directory, spelling} <- [
            {:archive, "resources", "resources"},
            {:archive, "resources", "Resources"},
            {:source, "", ""}
          ] do
        receipt = dead_claim(root, :archive)
        append(receipt, {:path, area, Path.join(spelling, "unknown")})
        replaced = Path.join([receipt.stage, Atom.to_string(area), directory])
        File.rename!(replaced, Path.join(root, "moved-#{System.unique_integer([:positive])}"))
        File.mkdir!(replaced)
        File.write!(Path.join(replaced, "unknown"), "keep")

        assert recover_claim(root, :archive) == {:error, {:refused, :ownership_changed}}
        taken = Path.join([receipt.stage <> "-taken", Atom.to_string(area), directory])
        assert File.read!(Path.join(taken, "unknown")) == "keep"
        File.rm_rf!(receipt.claim)
      end
    end

    test "entries that the journal does not name stay, with their claim", %{root: root} do
      receipt = dead_claim(root, :archive)
      File.write!(Path.join([receipt.stage, "source", "unknown"]), "keep")

      assert {:error, {:refused, reason}} = recover_claim(root, :archive)
      assert reason in [:eexist, :enotempty]
      assert File.read!(Path.join([receipt.stage <> "-taken", "source", "unknown"])) == "keep"

      File.rm!(Path.join([receipt.stage <> "-taken", "source", "unknown"]))
      assert recover_claim(root, :archive) == {:ok, :recovered}
    end
  end

  describe "a published archive" do
    test "frees its name when it was deleted, and keeps it when it was replaced", %{root: root} do
      assert publish(root, :archive) == :ok
      archive = Path.join(root, "archive")
      File.rename!(archive, archive <> ".old")

      File.mkdir!(archive)
      assert recover_claim(root, :archive) == {:error, {:refused, :ownership_changed}}
      File.rmdir!(archive)

      assert recover_claim(root, :archive) == {:ok, :recovered}
      assert publish(root, :archive) == :ok
      assert File.exists?(Path.join(archive <> ".old", @file_path))
    end

    test "is uncertain when it went before its outcome was known", %{root: root} do
      {_receipt, prepared} = prepared(root, :archive)
      :ok = FS.promote(prepared)
      File.rename!(Path.join(root, "archive"), Path.join(root, "moved"))
      assert recover_claim(root, :archive) == {:error, {:refused, :promotion_uncertain}}

      File.rename!(Path.join(root, "moved"), Path.join(root, "archive"))
      assert recover_claim(root, :archive) == {:ok, :published}
    end
  end

  test "one stale claim is recovered beside another one and a live owner", %{root: root} do
    paths = ["resources/stale.bin", "resources/other.bin", "resources/live.bin"]
    [stale, other, live] = for path <- paths, do: elem(FS.acquire_file(root, path), 1)
    :ok = write_new(live, :archive, "resources/live.bin", "live")
    for owner <- [stale, other], do: kill_actor(owner)

    assert FS.recover(root, "resources/stale.bin") == {:ok, :recovered}
    assert publish_file(root, "resources/stale.bin", "new") == :ok
    assert publish_file(root, "resources/other.bin", "new") == {:error, :destination_owned}
    assert FS.recover(root, "resources/live.bin") == {:error, :live_owner}

    assert {:ok, prepared} = FS.prepare(live)
    assert FS.promote(prepared) == :ok
    assert FS.abort(live) == {:ok, :promoted}
    assert FS.recover(root, "resources/other.bin") == {:ok, :recovered}

    assert Enum.sort(File.ls!(Path.join(root, "resources"))) ==
             ~w(live.bin stale.bin unrelated.bin)

    assert staging(root) == []
  end

  test "a path without a claim has nothing to recover", %{root: root} do
    assert FS.recover(Path.join(root, "archive"), nil) == {:error, :not_found}
    assert FS.recover(Path.join(root, "missing/archive"), nil) == {:error, :not_found}
    assert FS.recover(root, @file_path) == {:error, :not_found}

    {:ok, owner, _receipt} = claim(root, :snapshot)
    kill_actor(owner)
    assert FS.recover(Path.join(root, "resources"), nil) == {:error, :not_found}
    assert FS.recover(root, "resources/other.bin") == {:error, :not_found}
    assert recover_claim(root, :snapshot) == {:ok, :recovered}

    for path <- ["", nil, "a\0b", "/"],
        do: assert({:error, {:refused, _reason}} = FS.recover(path, nil))

    for path <- ["../one.bin", "/one.bin", :one, ""],
        do: assert(FS.recover(root, path) == {:error, {:refused, :invalid_path}})
  end

  defp new_root(name) do
    root = Path.join(physical_tmp(), "recovery-#{name}-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    File.mkdir!(Path.join(root, "resources"))
    File.chmod!(Path.join(root, "resources"), 0o755)
    File.write!(Path.join(root, "resources/unrelated.bin"), "keep")
    root
  end

  defp claim(root, :archive), do: acquire(root, "archive")
  defp claim(root, :snapshot), do: FS.acquire_file(root, @file_path)

  defp recover_claim(root, :archive), do: FS.recover(Path.join(root, "archive"), nil)
  defp recover_claim(root, :snapshot), do: FS.recover(root, @file_path)

  defp saved_file(root, :archive), do: Path.join([root, "archive", @file_path])
  defp saved_file(root, :snapshot), do: Path.join(root, @file_path)

  defp publish(root, :snapshot), do: publish_file(root, @file_path, "one")

  defp publish(root, :archive) do
    with {:ok, owner, _receipt} <- claim(root, :archive) do
      :ok = write_new(owner, :archive, @file_path, "one")
      {:ok, prepared} = FS.prepare(owner)
      result = FS.promote(prepared)
      {:ok, :promoted} = FS.abort(owner)
      result
    end
  end

  # An owner whose actor is gone, while this process could still publish.
  defp prepared(root, mode) do
    {:ok, owner, receipt} = claim(root, mode)
    :ok = write_new(owner, :archive, @file_path, "one")
    {:ok, prepared} = FS.prepare(owner)
    kill_actor(owner)
    {receipt, prepared}
  end

  defp dead_claim(root, mode) do
    {:ok, owner, receipt} = claim(root, mode)
    :ok = write_new(owner, :archive, @file_path, "one")
    kill_actor(owner)
    receipt
  end

  defp kill_actor(owner) do
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    receive do: ({:DOWN, ^monitor, :process, ^owner, _reason} -> :ok)
  end

  defp full_directory(path) do
    File.mkdir!(path)
    File.write!(Path.join(path, "file"), "keep")
  end

  defp rewrite(receipt, changes),
    do: File.write!(Path.join(receipt.claim, "owner"), Record.encode(Map.merge(receipt, changes)))

  defp append(receipt, term) do
    bytes = :erlang.term_to_binary(term)
    journal = Path.join(receipt.claim, "journal")
    File.write!(journal, <<byte_size(bytes)::32, bytes::binary>>, [:append])
  end

  defp assert_refused(root, mode, reason) do
    before = tree(root)
    assert recover_claim(root, mode) == {:error, {:refused, reason}}
    assert tree(root) == before
  end

  defp tree(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        do: {path, File.lstat!(path).inode}
  end

  defp start_vm do
    vm = QuietVM.start(__MODULE__)
    on_exit(fn -> QuietVM.stop(vm) end)
    vm
  end

  # Runs `fun` in a process of the other VM that then lives as long as the VM.
  defp in_owner(vm, fun) do
    QuietVM.run(vm, fn ->
      caller = self()
      holder = spawn(fn -> hold(caller, fun) end)
      await_answer(holder)
    end)
  end

  defp ask(vm, holder, fun) do
    QuietVM.run(vm, fn ->
      send(holder, {:ask, self(), fun})
      holder |> await_answer() |> elem(1)
    end)
  end

  defp await_answer(holder) do
    monitor = Process.monitor(holder)

    receive do
      {^holder, result} ->
        Process.demonitor(monitor, [:flush])
        {holder, result}

      {:DOWN, ^monitor, :process, ^holder, reason} ->
        exit(reason)
    end
  end

  defp hold(caller, fun) do
    send(caller, {self(), fun.()})
    receive do: ({:ask, next, fun} -> hold(next, fun))
  end

  defp stop_at(:claimed, root, mode), do: claim(root, mode)

  defp stop_at(point, root, mode) when point in [:directory_created, :directory_announced] do
    {:ok, owner, receipt} = claim(root, mode)
    directory = Path.join([receipt.stage, "archive", "resources"])
    block_file_server(owner, &(&1 == {:make_dir, directory}))
    spawn(fn -> write_new(owner, :archive, @file_path, "one") end)
    receive do: ({:file_server_blocked, ^owner} -> :ok)

    if point == :directory_created do
      kill_actor(owner)
      send(Process.whereis(:file_server_2), :release)
      true = File.dir?(directory)
    end
  end

  defp stop_at(point, root, mode) do
    {:ok, owner, receipt} = claim(root, mode)
    :ok = write_new(owner, :archive, @file_path, "one")
    continue(point, owner, receipt)
  end

  defp continue(:file_written, _owner, _receipt), do: :ok

  defp continue(:file_announced, _owner, receipt) do
    {:ok, journal} = Journal.open(receipt, Policy.journal_path(receipt.claim))
    {:ok, _journal} = Journal.path(journal, :archive, "resources/two.bin")
  end

  defp continue(:file_created, owner, receipt) do
    continue(:file_announced, owner, receipt)
    File.write!(Path.join([receipt.stage, "archive", "resources/two.bin"]), "t")
  end

  defp continue(:frame_cut_off, _owner, receipt),
    do: File.write!(Policy.journal_path(receipt.claim), <<0, 0, 0, 40, 131>>, [:append])

  defp continue(:prepared, owner, _receipt), do: {:ok, _prepared} = FS.prepare(owner)

  defp continue(:promoted, owner, _receipt) do
    {:ok, prepared} = FS.prepare(owner)
    :ok = FS.promote(prepared)
  end

  defp continue(:recovery_took_staging, owner, receipt) do
    continue(:prepared, owner, receipt)
    {:ok, _taken} = Recovery.take_staging(receipt)
  end

  defp continue(:recovery_took_staging_after_promotion, owner, receipt) do
    continue(:promoted, owner, receipt)
    {:ok, _taken} = Recovery.take_staging(receipt)
  end

  defp continue(:recovery_removed_a_file, owner, receipt) do
    {:ok, taken} = continue(:recovery_took_staging, owner, receipt)
    {:ok, steps} = Journal.read(taken)
    :ok = Journal.outcome(taken, steps, :aborted)
    File.rm!(Path.join([taken.stage, "archive", @file_path]))
  end

  defp continue(:recovery_removed_staging, owner, receipt) do
    continue(:recovery_removed_a_file, owner, receipt)
    File.rm_rf!(receipt.stage <> "-taken")
  end

  # Holds the file server on the first request of `pid` that matches.
  defp block_file_server(pid, match) do
    observer = self()

    hold = fn
      :armed, {:in, {:"$gen_call", {^pid, _tag}, request}}, _name ->
        if match.(request) do
          send(observer, {:file_server_blocked, pid})
          receive do: (:release -> :done)
        else
          :armed
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(:file_server_2, {hold, :armed})
  end
end

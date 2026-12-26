defmodule Crawler.Export.FilesystemTraceTest do
  # Sync because VM-wide trace patterns on File, :file, :prim_file, System, IO,
  # and :os would reach call tracers in other modules.
  use ExUnit.Case, async: false

  import Crawler.FilesystemHelpers

  alias Crawler.Export.Filesystem, as: FS

  setup do
    root = Path.join(Crawler.TestHelpers.physical_tmp(), "crawler-fs-test-" <> random())
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(root) end)
    %{root: root}
  end

  test "dormant acquisition does no IO before exact activation and keeps one actor", %{root: root} do
    owner = self()
    nonce = make_ref()
    tracer = spawn(fn -> acquisition_trace([]) end)
    on_exit(fn -> Process.exit(tracer, :kill) end)
    modules = [File, :file, :prim_file, System, IO, :os]

    for module <- modules do
      {:module, ^module} = Code.ensure_loaded(module)
      :erlang.trace_pattern({module, :_, :_}, true, [:local])
    end

    {filesystem, monitor} =
      try do
        :erlang.trace(self(), true, [:call, :send, :procs, :set_on_spawn, {:tracer, tracer}])
        assert {:error, :not_owner} = FS.spawn_acquisition(root, "archive", nonce, owner: tracer)
        {:ok, filesystem, monitor} = FS.spawn_acquisition(root, "archive", nonce, owner: owner)
        {:flags, flags} = :erlang.trace_info(filesystem, :flags)
        assert :call in flags and :send in flags
        send(filesystem, {:crawler_filesystem_activate, make_ref(), owner})
        send(filesystem, {:crawler_filesystem_activate, nonce, filesystem})
        await_dormant_acquisition(filesystem, owner, 1000)
        delivered = :erlang.trace_delivered(filesystem)
        assert_receive {:trace_delivered, ^filesystem, ^delivered}
        reference = make_ref()
        send(tracer, {:events, self(), reference})
        assert_receive {^reference, events}

        assert Enum.any?(events, &match?({:trace, ^owner, :spawn, ^filesystem, _}, &1))

        refute Enum.any?(events, fn
                 {:trace, _, :call, _} -> true
                 {:trace, ^filesystem, :send, _, _} -> true
                 _ -> false
               end)

        assert File.ls!(root) == []
        refute_received {:crawler_filesystem_acquired, _, ^filesystem, _}
        :erlang.trace(filesystem, false, [:all])
        {filesystem, monitor}
      after
        :erlang.trace(self(), false, [:all])
        for module <- modules, do: :erlang.trace_pattern({module, :_, :_}, false, [:local])
        send(tracer, :stop)
      end

    send(filesystem, {:crawler_filesystem_activate, nonce, owner})
    send(filesystem, {:crawler_filesystem_activate, nonce, owner})
    assert_receive {:crawler_filesystem_acquired, ^nonce, ^filesystem, {:ok, receipt}}, 5000
    assert :ok = write_new(filesystem, :archive, "one.bin", "one")
    send(filesystem, {:crawler_filesystem_activate, make_ref(), owner})
    {:ok, prepared} = FS.prepare(filesystem)
    assert FS.prepared_for?(prepared, receipt)
    assert :ok = FS.promote(prepared)
    refute FS.prepared_for?(prepared, receipt)
    assert {:ok, :promoted} = finish(filesystem)
    assert_receive {:DOWN, ^monitor, :process, ^filesystem, :normal}, 5000
    refute_received {:crawler_filesystem_acquired, _, ^filesystem, _}
    assert File.read!(Path.join(root, "archive/one.bin")) == "one"
    assert {:ok, :published} = recover(receipt)
  end

  defp acquisition_trace(events) do
    receive do
      {:events, caller, reference} ->
        send(caller, {reference, Enum.reverse(events)})
        acquisition_trace(events)

      :stop ->
        :ok

      event ->
        acquisition_trace([event | events])
    end
  end

  defp await_dormant_acquisition(filesystem, owner, attempts) when attempts > 0 do
    case Process.info(filesystem, [:status, :message_queue_len, :monitors]) do
      [status: :waiting, message_queue_len: 0, monitors: [{:process, ^owner}]] ->
        :ok

      _ ->
        Process.sleep(1)
        await_dormant_acquisition(filesystem, owner, attempts - 1)
    end
  end

  defp await_dormant_acquisition(_, _, 0), do: flunk("acquisition did not wait for activation")

  defp random, do: Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
end

defmodule Crawler.Store.ExportFundingTest do
  # Sync because the tests narrow the Store-wide retained budget.
  use ExUnit.Case, async: false

  import Crawler.TestHelpers, only: [wait: 1]

  alias Crawler.Execution
  alias Crawler.Export.Client
  alias Crawler.Export.StagedIO
  alias Crawler.Store
  alias Crawler.Store.ResourceManager
  alias Crawler.StoreInspection

  @body "export funding fixture"

  setup do
    root =
      Path.join(
        Crawler.TestHelpers.physical_tmp(),
        "export-funding-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    scope = make_ref()
    limit = :sys.get_state(Store).resources.limit

    on_exit(fn ->
      :sys.replace_state(Store, &put_in(&1.resources.limit, limit))
      Store.dispose_scope(scope)
      File.rm_rf!(root)
    end)

    opts = %{
      url: "https://example.test/funding.bin",
      scope: scope,
      save_to: Path.join(root, "archive"),
      respect_robots: false,
      attempt_timeout: 20_000
    }

    %{opts: opts, limit: limit}
  end

  for cap <- [:global, :run] do
    test "a write reserves its owner growth together with custody under the #{cap} cap", c do
      assert :ok =
               run(c.opts, fn owned ->
                 {:ok, export} = Client.context(owned)
                 {:ok, _filesystem} = Client.filesystem(owned, export.epoch)
                 backing = committed(owned, :source, byte_size(@body))
                 overlap = committed(owned, :snapshot, 0)
                 credit = %{retained: [], backing: [backing], overlap: overlap, unavailable: 0}
                 path = "sources/" <> String.duplicate("a", 64)
                 {:ok, plan} = StagedIO.plan_source(path, @body, make_ref(), :borrowed)
                 command = {:write, export.epoch, make_ref(), plan, credit}
                 send_with_rising_credit(c, owned, unquote(cap), 512, command)
                 :ok
               end)
    end

    test "a seal reserves its snapshot charge under the #{cap} cap", c do
      assert_sealed(c, unquote(cap), 1, 1_024)
    end

    test "a seal reserves its snapshot charge together with reply credit under the #{cap} cap",
         c do
      # The reply of this many targets outgrows the receipt reserved for it.
      assert_sealed(c, unquote(cap), 300, 8_192)
    end
  end

  defp assert_sealed(c, cap, targets, step) do
    opts = failed_targets(c.opts, targets)
    assert {:ok, closed} = StoreInspection.close_export(opts)

    assert {:ok, :sealed} =
             Execution.run_finalizer(Map.merge(opts, closed), fn owned ->
               {:ok, _context} = Client.context(owned)
               {:ok, _filesystem} = Client.filesystem(owned, closed.epoch)
               {:ok, :done} = prepare_all(owned, closed, nil)
               {:ok, receipt} = Store.reserve_resource(owned, :snapshot, 65_536)
               command = {:funded_reply, receipt, {:seal, closed.epoch, closed.close_token}}
               {:ok, payload} = send_with_rising_credit(c, owned, cap, step, command)
               assert map_size(payload.snapshot.targets) == targets
               {:ok, :sealed}
             end)
  end

  # Sends `command` with credit rising from none until it applies. Until then
  # it changes nothing, and it never takes the ledger over its cap.
  defp send_with_rising_credit(c, owned, cap, step, command, headroom \\ 0) do
    run = {owned.scope, owned.generation}
    before = narrow(run, cap, headroom)
    reply = Store.request({:export, Client.options(owned), command})
    state = :sys.get_state(Store)
    widen(c, run)
    assert headroom(state, run, cap) >= 0

    case reply do
      {:error, reason} ->
        assert reason in [{:limit, :max_retained_bytes}, :credit_busy]
        assert headroom < 2_097_152
        assert state.exports[run] == before.exports[run]
        assert state.export_bytes == before.export_bytes
        assert state.resources.used == before.resources.used
        assert state.resources.receipts == before.resources.receipts
        assert state.holds == before.holds
        send_with_rising_credit(c, owned, cap, step, command, headroom + step)

      applied ->
        # Credit for less than the whole command was refused first.
        assert headroom > 0
        applied
    end
  end

  # Leaves `headroom` bytes of `cap`, and all of the other cap.
  defp narrow(run, cap, headroom) do
    :sys.replace_state(Store, fn state ->
      used = limit(state, run, cap) - headroom(state, run, cap)

      case cap do
        :global -> put_in(state.resources.limit, used + headroom)
        :run -> put_in(state.resources.runs[run].limit, used + headroom)
      end
    end)
  end

  defp widen(c, run) do
    :sys.replace_state(Store, fn state ->
      state = put_in(state.resources.limit, c.limit)
      put_in(state.resources.runs[run].limit, c.limit)
    end)
  end

  defp limit(state, _run, :global), do: state.resources.limit
  defp limit(state, run, :run), do: state.resources.runs[run].limit

  defp headroom(state, run, cap) do
    ledger = ResourceManager.ledger(state)

    case cap do
      :global ->
        ledger.limit - ledger.used - ledger.budget.global

      :run ->
        ledger.runs[run].limit - ledger.runs[run].used - ledger.budget.run.(run)
    end
  end

  defp committed(opts, kind, bytes) do
    {:ok, receipt} = Store.reserve_resource(opts, kind, bytes)
    :ok = Store.commit_resource(receipt, bytes)
    receipt
  end

  defp run(opts, callback) do
    opts
    |> Crawler.Options.assign_defaults()
    |> Store.bind_run()
    |> Execution.run_job(callback)
  end

  defp failed_targets(opts, count) do
    test = self()
    opts = opts |> Crawler.Options.assign_defaults() |> Store.bind_run()

    for n <- 1..count do
      assert {:error, :fixture_failure} =
               Execution.run_job(%{opts | url: opts.url <> "?#{n}"}, fn owned ->
                 if n == 1, do: send(test, {:owned, owned})
                 {:error, :fixture_failure}
               end)
    end

    assert_receive {:owned, owned}
    run = {owned.scope, owned.generation}

    wait(fn ->
      assert Crawler.Store.ExportRun.quiescent?(:sys.get_state(Store), run)
    end)

    Map.drop(owned, [:execution_lease, :crawler_deadline, :scheduler_claim])
  end

  defp prepare_all(owned, closed, cursor) do
    case Client.prepare(owned, closed.epoch, closed.close_token, cursor) do
      {:ok, {:more, next}} -> prepare_all(owned, closed, next)
      result -> result
    end
  end
end

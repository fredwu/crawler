defmodule Crawler.Store.ExportFundingTest do
  # Sync because the tests narrow the Store-wide retained budget.
  use ExUnit.Case, async: false

  import Crawler.ParseHelpers, only: [resolve_stylesheet: 2]
  import Crawler.TestHelpers, only: [wait: 1, remove: 1]

  alias Crawler.Execution
  alias Crawler.Export.Client
  alias Crawler.Export.Runtime
  alias Crawler.Export.StagedIO
  alias Crawler.ExportLifecycleHelpers
  alias Crawler.Frontier
  alias Crawler.StageHelpers
  alias Crawler.Store
  alias Crawler.Store.ResourceManager
  alias Crawler.StoreInspection

  @body "export funding fixture"

  setup do
    Crawler.TestHelpers.empty_store()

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
      dispose(scope)
      remove(root)
    end)

    opts = %{
      url: "https://example.test/funding.bin",
      scope: scope,
      save_to: Path.join(root, "archive"),
      respect_robots: false,
      attempt_timeout: 20_000,
      retries: 0,
      req_options: [plug: &plug/1]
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
                 command = {:write, export.epoch, make_ref(), plan, credit, nil}
                 send_with_rising_credit(c, owned, unquote(cap), 512, command)
                 :ok
               end)
    end

    test "a seal reserves its snapshot charge under the #{cap} cap", c do
      assert_sealed(c, unquote(cap), 65_536)
    end

    test "a seal reserves its snapshot charge together with reply credit under the #{cap} cap",
         c do
      # The reply outgrows the receipt reserved for it.
      assert_sealed(c, unquote(cap), 128)
    end
  end

  for cap <- [:global, :run] do
    test "closing reserves the finalizer that it records under the #{cap} cap", c do
      # The finalizer's charge follows the scope, so a wide scope makes it large.
      # The run's published response keeps the run's own record paid, so closing
      # checks no other room that could hide the finalizer.
      scope = {:wide, make_ref(), String.duplicate("s", 3_000)}
      on_exit(fn -> dispose(scope) end)
      opts = %{c.opts | scope: scope}

      assert {:error, :fixture_failure} =
               run(opts, fn owned ->
                 {:ok, _response} = Crawler.Fetcher.control_request(owned)
                 {:error, :fixture_failure}
               end)

      opts = failed_targets(opts, 1)
      assert Map.has_key?(:sys.get_state(Store).resources.runs, {scope, opts.generation})
      assert {:ok, %{close_token: _}} = close_with_rising_credit(c, opts, unquote(cap))
    end

    test "a source role is reserved before it is recorded under the #{cap} cap", c do
      assert :ok =
               run(c.opts, fn owned ->
                 {:ok, export} = Client.context(owned)
                 {:ok, _response} = Crawler.Fetcher.control_request(owned)
                 {:ok, receipt} = Store.reserve_resource(owned, :snapshot, 65_536)
                 command = {:target_reply, receipt, {:source_info, export.epoch}}
                 assert {:ok, nil} = send_with_rising_credit(c, owned, unquote(cap), 512, command)
                 :ok
               end)
    end

    test "a refresh selection is reserved before it is recorded under the #{cap} cap", c do
      assert :ok = run(c.opts, &stage_dirty_copy/1)

      assert :ok =
               run(%{c.opts | url: c.opts.url <> "?refresh"}, fn owned ->
                 {:ok, export} = Client.context(owned)
                 run = {owned.scope, owned.generation}

                 {command, [metadata, _receipt] = receipts} =
                   refresh_command(owned, export.epoch)

                 # The Store takes the metadata hold over, which frees the
                 # executor's share. Nothing else is left for the row to grow.
                 share = :sys.get_state(Store).resources.receipts[metadata].holders[self()]
                 before = narrow(run, unquote(cap), -share.metadata)
                 reply = Store.request({:export, Client.options(owned), command})
                 state = :sys.get_state(Store)
                 widen(c, run)
                 assert reply in [{:error, {:limit, :max_retained_bytes}}, {:error, :credit_busy}]
                 assert state.exports[run] == before.exports[run]
                 StoreInspection.assert_totals(state)
                 Enum.each(receipts, &Store.release_resource/1)

                 charged = state.exports[run].reserved_bytes
                 {command, _receipts} = refresh_command(owned, export.epoch)

                 assert {:ok, {:batch, [_row], _visited}} =
                          Store.request({:export, Client.options(owned), command})

                 assert :sys.get_state(Store).exports[run].reserved_bytes > charged
                 :ok
               end)
    end
  end

  for result <- [{:error, :fixture_failure}, {:warn, :fixture_rejection}, :ok] do
    test "settling #{inspect(result)} adds nothing to the charge that admission reserved", c do
      test = self()
      result = unquote(Macro.escape(result))

      assert run(c.opts, fn owned ->
               run = {owned.scope, owned.generation}

               send(
                 test,
                 {:admitted, run, owned.target_handle, :sys.get_state(Store).exports[run]}
               )

               result
             end) == result

      assert_receive {:admitted, run, target, admitted}
      wait(fn -> assert Crawler.Store.ExportRun.quiescent?(:sys.get_state(Store), run) end)
      settled = :sys.get_state(Store).exports[run]
      refute Map.has_key?(admitted.helper.manifest.targets, target)
      assert Map.has_key?(settled.helper.manifest.targets, target)
      assert settled.reserved_bytes <= admitted.reserved_bytes
    end
  end

  test "an admitted target's reservation is spent when its source admits it", c do
    assert :ok =
             run(c.opts, fn owned ->
               run = {owned.scope, owned.generation}
               before = :sys.get_state(Store).exports[run]
               assert Map.keys(before.settling) == [owned.target_handle]
               stage_dirty_copy(owned)
               current = :sys.get_state(Store).exports[run]
               assert Map.has_key?(current.helper.targets, owned.target_handle)
               assert current.settling == %{}
               assert current.settling_bytes == 0
               :ok
             end)
  end

  test "a refused settlement frees every settlement reservation but no write custody", c do
    opts = Map.put(%{c.opts | url: c.opts.url <> "?writer"}, :max_interpretations, 4)
    {opts, writer, backing, filesystem} = hold_write(opts)
    run = {opts.scope, opts.generation}
    true = :erlang.suspend_process(filesystem)

    # The export admits one target. The second settlement is refused.
    :sys.replace_state(
      Store,
      &put_in(&1.exports[run].helper.manifest.limits.max_targets, 1)
    )

    for n <- 1..2 do
      assert {:error, :fixture_failure} =
               Execution.run_job(%{opts | url: c.opts.url <> "?#{n}"}, fn _owned ->
                 {:error, :fixture_failure}
               end)
    end

    wait(fn ->
      assert :sys.get_state(Store).exports[run].failure == {:limit, :max_targets}
    end)

    assert_only_custody_charged(run, backing)
    charged = :sys.get_state(Store).exports[run].reserved_bytes
    writer.()

    # The writer's own settlement finds no reservation left, and grows nothing.
    wait(fn -> assert Crawler.Store.ExportRun.quiescent?(:sys.get_state(Store), run) end)
    assert_only_custody_charged(run, backing)
    assert :sys.get_state(Store).exports[run].reserved_bytes == charged
    :erlang.resume_process(filesystem)
    wait(fn -> assert :sys.get_state(Store).exports[run].custody == %{} end)
  end

  test "retirement frees every settlement reservation but no write custody", c do
    {opts, writer, backing, filesystem} = hold_write(c.opts)
    run = {opts.scope, opts.generation}
    true = :erlang.suspend_process(filesystem)
    charged = :sys.get_state(Store).exports[run].reserved_bytes
    reserved = :sys.get_state(Store).exports[run].settling_bytes
    assert reserved > 0
    Store.dispose_scope(opts.scope)
    assert_only_custody_charged(run, backing)
    # What the record itself retains stays charged until it is dropped.
    assert :sys.get_state(Store).exports[run].reserved_bytes == charged - reserved
    :erlang.resume_process(filesystem)
    writer.()
    wait(fn -> refute Map.has_key?(:sys.get_state(Store).exports, run) end)
  end

  test "arming a finalizer adds nothing to the charge", c do
    assert :ok =
             run(c.opts, fn owned ->
               {:ok, export} = Client.context(owned)
               stage_dirty_copy(owned)
               run = {owned.scope, owned.generation}
               before = :sys.get_state(Store)
               assert :ok = Client.arm(owned, export.epoch)
               state = :sys.get_state(Store)
               assert state.exports[run].automatic
               assert state.exports[run].reserved_bytes == before.exports[run].reserved_bytes
               StoreInspection.assert_totals(state)
               :ok
             end)
  end

  for known? <- [false, true] do
    test "a CSS revision pays its own growth from the credit it carries (known: #{known?})", c do
      group = {"style", make_ref(), String.duplicate("g", 400)}

      assert :ok =
               run(c.opts, fn owned ->
                 css = Map.merge(owned, %{mode: :stylesheet, style_group: group})
                 run = {owned.scope, owned.generation}

                 if unquote(known?) do
                   assert {:ok, _} = resolve_stylesheet(css, css_body(1))
                   wait(fn -> assert :sys.get_state(Store).exports[run].css_epoch == 1 end)
                   drain_fanouts(owned)
                 end

                 {before, state} = css_cast(fn -> resolve_stylesheet(css, css_body(2)) end)
                 released = replaced_hold(before, {run, group})
                 record = state.exports[run]
                 assert record.failure == nil
                 assert record.css_epoch == before.exports[run].css_epoch + 1
                 assert record.helper.pending_fanouts == 1
                 assert record.reserved_bytes > before.exports[run].reserved_bytes

                 for cap <- [:global, :run] do
                   assert headroom(state, run, cap) >= headroom(before, run, cap) + released
                 end

                 :ok
               end)
    end
  end

  defp plug(conn),
    do: conn |> Plug.Conn.put_resp_content_type("image/png") |> Plug.Conn.resp(200, @body)

  defp css_body(n), do: ".x{--i:url(image-#{n}.png);background:var(--i)}"

  # The charge of the Store's hold that a new revision of the group replaces.
  defp replaced_hold(state, key) do
    with %{receipt: receipt} when not is_nil(receipt) <- state.css_jobs[key],
         %{holders: holders} <- state.resources.receipts[receipt],
         %{metadata: bytes} <- holders[Process.whereis(Store)] do
      bytes
    else
      _ -> 0
    end
  end

  # Runs `resolve` in this execution, and applies the revision that it casts to
  # the Store by itself, between two states that differ only by that message.
  defp css_cast(resolve) do
    store = Process.whereis(Store)
    cache = Process.whereis(Crawler.Parser.CssSheets)
    hook = make_ref()
    helper = Task.async(fn -> apply_css_cast(store, cache, hook) end)

    hold = fn
      :armed, {:in, {:crawler_resource_delivery, _, _, _, _, payload}}, _name
      when elem(payload, 0) == :register ->
        send(helper.pid, {hook, :registering})

        receive do
          {^hook, :register} -> :done
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(cache, {hook, hold, :armed})
    assert {:ok, _} = resolve.()
    Task.await(helper)
  end

  defp apply_css_cast(store, cache, hook) do
    receive do
      {^hook, :registering} -> :ok = :sys.suspend(store)
    end

    send(cache, {hook, :register})

    wait(fn ->
      {:messages, messages} = Process.info(store, :messages)
      assert Enum.any?(messages, &match?({:"$gen_cast", {:css_revision, _, _, _, _, _}}, &1))
    end)

    helper = self()

    :sys.replace_state(store, fn before ->
      receive do
        {:"$gen_cast", {:css_revision, _, _, _, _, _} = message} ->
          {:noreply, state} = Crawler.Store.Server.Css.cast(message, before)
          send(helper, {hook, :states, before, state})
          state
      end
    end)

    :ok = :sys.resume(store)
    assert_receive {^hook, :states, before, state}
    {before, state}
  end

  defp drain_fanouts(owned) do
    {:ok, export} = Client.context(owned)

    case Client.refresh_batch(owned, export.epoch) do
      {:ok, {:batch, [], _visited}, receipt} ->
        Store.release_resource(receipt)
        drain_fanouts(owned)

      status when status in [:waiting, :done] ->
        status
    end
  end

  # Stages this execution's copied target with a candidate that awaits discovery.
  defp stage_dirty_copy(owned) do
    {:ok, export} = Client.context(owned)
    {:ok, filesystem} = Client.filesystem(owned, export.epoch)
    runtime = Runtime.new(owned, export.epoch, export.job, filesystem)
    {:ok, response} = Crawler.Fetcher.control_request(owned)
    revision = Req.Response.get_private(response, :crawler_source_revision)
    backing = Req.Response.get_private(response, :crawler_response_receipt)
    overlap = committed(owned, :snapshot, 0)
    credit = %{retained: [], backing: [backing], overlap: overlap, unavailable: 0}
    {:ok, funding} = Store.resource_funding(owned, credit)
    path = export.assignment.source_path

    {:ok, operation} =
      StageHelpers.stage_source(runtime, path, response.body, revision, :borrowed, funding)

    :ok = Client.source(owned, export.epoch, operation, "image/png", owned.url)

    descriptor = %{
      source_operation: operation,
      source_revision: revision,
      lexical_operation: nil,
      analysis_revision: nil,
      public_id: export.assignment.public_id,
      render_mode: :copy
    }

    {:ok, 1} = Client.candidate(owned, export.epoch, 0, descriptor, %{})
    :ok
  end

  defp refresh_command(owned, epoch) do
    store = Process.whereis(Store)
    {:ok, metadata} = Store.reserve_resource(owned, :snapshot, 8_192, store)
    {:ok, receipt} = Store.reserve_resource(owned, :snapshot, 65_536)
    {{:funded_reply, receipt, {:refresh_batch, epoch, 16, metadata}}, [metadata, receipt]}
  end

  defp run_charge(state, run),
    do: state.resources.runs[run].used + ResourceManager.ledger(state).budget.run.(run)

  # A finalizer has no execution yet, so its run's own cap is an option.
  defp close_with_rising_credit(c, opts, cap, headroom \\ 0) do
    run = {opts.scope, opts.generation}
    state = :sys.get_state(Store)
    charged = fn state -> run_charge(state, run) end
    limit = charged.(state) + headroom

    {before, opts} =
      case cap do
        :global -> {narrow(run, :global, headroom), opts}
        :run -> {state, %{opts | max_retained_bytes: limit}}
      end

    reply = ExportLifecycleHelpers.close_export(opts)
    state = :sys.get_state(Store)
    :sys.replace_state(Store, &put_in(&1.resources.limit, c.limit))

    case cap do
      :global -> assert headroom(state, run, :global) >= 0
      :run -> assert charged.(state) <= limit
    end

    case reply do
      {:error, _reason} ->
        assert headroom < 2_097_152
        assert state.exports[run] == before.exports[run]
        StoreInspection.assert_totals(state)
        assert run_frontier(state, run) == run_frontier(before, run)
        close_with_rising_credit(c, opts, cap, headroom + 1_024)

      applied ->
        applied
    end
  end

  # The run's own part: other runs can retire at any time.
  defp run_frontier(state, run) do
    frontier = state.scheduler.frontier
    jobs = Map.filter(frontier.jobs, fn {_id, %{job: job}} -> Frontier.run_key(job) == run end)
    assert map_size(jobs) > 0
    {Map.fetch!(frontier.runs, run), jobs}
  end

  # An execution whose write is in custody and whose target is not settled.
  # The answered function ends it.
  defp hold_write(opts) do
    test = self()
    opts = opts |> Crawler.Options.assign_defaults() |> Store.bind_run()

    task =
      Task.async(fn ->
        Execution.run_job(opts, fn owned ->
          {:ok, export} = Client.context(owned)
          {:ok, %{filesystem: filesystem}} = Client.filesystem(owned, export.epoch)
          backing = committed(owned, :source, byte_size(@body))
          overlap = committed(owned, :snapshot, 0)
          credit = %{retained: [], backing: [backing], overlap: overlap, unavailable: 0}
          {:ok, plan} = StagedIO.plan_source("held.bin", @body, make_ref(), :borrowed)
          :ok = Client.write(owned, export.epoch, make_ref(), plan, credit, nil)
          send(test, {:held, backing, filesystem})

          receive do
            :finish -> {:error, :fixture_failure}
          end
        end)
      end)

    assert_receive {:held, backing, filesystem}, 5_000
    state = :sys.get_state(Store)
    run = {opts.scope, opts.generation}
    executions = StoreInspection.owned_by(state.executions, opts.scope)
    {_lease, execution} = Enum.find(executions, &match?({_, %{export_operation: _}}, &1))
    assert map_size(state.exports[run].settling) == 1

    finish = fn ->
      send(execution.worker, :finish)
      Task.await(task)
    end

    {opts, finish, backing, filesystem}
  end

  defp assert_only_custody_charged(run, backing) do
    state = :sys.get_state(Store)
    record = state.exports[run]
    assert record.settling == %{}
    assert record.settling_bytes == 0
    StoreInspection.assert_totals(state)
    assert map_size(record.custody) == 1
    assert Map.has_key?(state.resources.receipts[backing].holders, Process.whereis(Store))
  end

  defp assert_sealed(c, cap, reserved) do
    opts = failed_targets(c.opts, 1)
    assert {:ok, closed} = ExportLifecycleHelpers.close_export(opts)

    assert {:ok, :sealed} =
             Execution.run_finalizer(Map.merge(opts, closed), fn owned ->
               {:ok, _context} = Client.context(owned)
               {:ok, _filesystem} = Client.filesystem(owned, closed.epoch)
               {:ok, :done} = prepare_all(owned, closed, nil)
               {:ok, receipt} = Store.reserve_resource(owned, :snapshot, reserved)
               command = {:funded_reply, receipt, {:seal, closed.epoch, closed.close_token}}
               trace = trace_seals()
               {:ok, payload} = send_with_rising_credit(c, owned, cap, 128, command)
               assert payload.snapshot.artifacts == %{}
               # Every refused command was refused before it built the snapshot.
               assert seals(trace) == 1
               {:ok, :sealed}
             end)
  end

  # Counts the snapshots that the Store builds.
  defp trace_seals do
    store = Process.whereis(Store)
    seal = {Crawler.Export.Manifest, :seal, 3}
    Code.ensure_loaded!(Crawler.Export.Manifest)
    assert :erlang.trace_pattern(seal, true, [:local]) == 1
    assert :erlang.trace(store, true, [:call, {:tracer, self()}]) == 1
    {store, seal}
  end

  defp seals({store, seal}) do
    ref = :erlang.trace_delivered(store)
    assert_receive {:trace_delivered, ^store, ^ref}
    :erlang.trace(store, false, [:call])
    :erlang.trace_pattern(seal, false, [:local])
    count_seals(store, 0)
  end

  defp count_seals(store, count) do
    receive do
      {:trace, ^store, :call, {Crawler.Export.Manifest, :seal, _}} ->
        count_seals(store, count + 1)
    after
      0 -> count
    end
  end

  # A disposed run returns its credit later. Returned during another test, it
  # would move the ledger between the states that the test compares.
  defp dispose(scope) do
    Store.dispose_scope(scope)

    wait(fn ->
      state = :sys.get_state(Store)
      refute Enum.any?(state.resources.runs, &match?({{^scope, _generation}, _record}, &1))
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
        assert ledger(run, state) == ledger(run, before)
        StoreInspection.assert_totals(state)
        send_with_rising_credit(c, owned, cap, step, command, headroom + step)

      applied ->
        # Credit for less than the whole command was refused first.
        assert headroom > 0
        applied
    end
  end

  # The test moves the run's own limit.
  defp ledger(run, state), do: StoreInspection.run_ledger(run, state) |> put_in([:run, :limit], 0)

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
      assert {:warn, :fixture_rejection} =
               Execution.run_job(%{opts | url: opts.url <> "?#{n}"}, fn owned ->
                 if n == 1, do: send(test, {:owned, owned})
                 {:warn, :fixture_rejection}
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

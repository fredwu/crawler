defmodule Crawler.Export.StageTest do
  # In a VM of its own because the tests hold and trace the calls to the Store.
  use Crawler.OwnVM

  import Crawler.TestHelpers, only: [wait: 1]

  import Crawler.ParseHelpers

  alias Crawler.Execution
  alias Crawler.Export.Plan
  alias Crawler.Export.Runtime
  alias Crawler.Export.Stage
  alias Crawler.ExportLifecycleHelpers
  alias Crawler.Fetcher
  alias Crawler.Parser
  alias Crawler.Parser.Prepared
  alias Crawler.StageHelpers
  alias Crawler.Store
  alias Crawler.Store.Export
  alias Crawler.Store.ExportRun

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    File.chmod!(root, 0o700)
    Req.Test.set_req_test_to_shared()
    scope = make_ref()

    Req.Test.stub(__MODULE__, fn conn ->
      {type, body} =
        case conn.request_path do
          "/copy" ->
            {"image/png", <<0, 255, 1, 128>>}

          _ ->
            {"text/html",
             ~s|<a href="child#one">one</a><a href="child#one">two</a><img src="missing.png">|}
        end

      conn |> Plug.Conn.put_resp_content_type(type) |> Plug.Conn.resp(200, body)
    end)

    on_exit(fn ->
      Store.dispose_scope(scope)

      wait(fn ->
        assert(
          not Enum.any?(
            :sys.get_state(Store).exports,
            fn {{owner, _generation}, _record} -> owner === scope end
          )
        )
      end)

      Req.Test.set_req_test_to_private()
    end)

    %{root: root, scope: scope}
  end

  test "opaque source and copy metadata use the canonical assignment and real operations", c do
    with_page(c, "/copy", fn runtime, page, export ->
      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      assert {:ok, fresh} = Crawler.Export.Client.context(runtime.opts)
      assert fresh.assignment.dispatch_context.depth == runtime.opts.depth + 1
      assert fresh.assignment.dispatch_context.force == false
      assert fresh.assignment.dispatch_context[:execution_lease] == nil
      Store.release_resource(fresh.context_receipt)

      assert {:ok, 1} =
               StageHelpers.stage(
                 runtime,
                 page.interpretation,
                 page.credit,
                 export.assignment,
                 %{}
               )

      row = row(runtime)
      assert row.descriptor.public_id == export.assignment.public_id
      assert row.descriptor.render_mode == :copy
      assert row.bound.operation === row.descriptor.source_operation
      assert row.dirty? == false
      source = helper(runtime).staged[row.descriptor.source_operation]
      assert source.path == export.assignment.source_path
      assert source.root_ownership == :borrowed
      assert read(runtime, source) == <<0, 255, 1, 128>>
      assert :done = Crawler.Export.Client.refresh_batch(runtime.opts, export.epoch)
      :ok
    end)
  end

  test "authoritative collection stages one metadata ETF as its lexical and bound version", c do
    with_page(c, "/html", fn runtime, page, export ->
      prepared = %{page.interpretation | occurrences: []}
      assert :ok = StageHelpers.source(runtime, prepared, page.credit, export.assignment)
      before = owned_receipts()
      assert {:ok, 1} = StageHelpers.stage(runtime, prepared, page.credit, export.assignment, %{})
      assert owned_receipts() == before
      row = row(runtime)
      assert row.bound.operation === row.descriptor.lexical_operation
      bound = helper(runtime).staged[row.bound.operation]
      lexical = bound
      assert bound.path == export.assignment.lexical_path
      assert bound.source_path == export.assignment.source_path
      assert row.edges == %{{nil, "https://stage.test/child"} => [1, 0]}

      assert [_one] =
               Path.wildcard(Path.join([runtime.recovery_receipt.stage, "metadata", "**", "*"]))
               |> Enum.filter(&File.regular?/1)

      assert lexical.analysis_revision === prepared.analysis.revision
      assert bound.occurrences === prepared.collection.budget.counts.occurrences
      assert bound.unavailable === page.credit.unavailable
      assert bound.limit === prepared.analysis.budget.limit
      assert bound.edges_digest === Plan.edge_digest(row.edges)
      assert bound.source_revision === page.source_revision
      refute bound.analysis_revision === page.source_revision
      assert row.bound.css_stamp === prepared.css_revision
      assert row.dirty? == false
      :ok
    end)
  end

  test "refresh replies use available arena capacity and release unused metadata", c do
    with_page(
      c,
      "/copy",
      fn runtime, page, export ->
        opts = runtime.opts

        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        assert {:ok, 1} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   export.assignment,
                   %{}
                 )

        resources = fn ->
          state = :sys.get_state(Store)
          arena = state.executions[opts.execution_lease].arena

          %{
            arena: state.resources.arenas[arena],
            run: state.resources.runs[{opts.scope, opts.generation}],
            receipts:
              Map.filter(state.resources.receipts, fn {_ref, record} -> record.arena == arena end)
          }
        end

        before = resources.()
        assert :done = Crawler.Export.Client.refresh_batch(opts, export.epoch)
        assert resources.() == before

        assert {:error, :stale_export} = Crawler.Export.Client.refresh_batch(opts, make_ref())
        assert resources.() == before
        :ok
      end,
      %{max_manifest_bytes: 33_554_432}
    )
  end

  test "a funded command fits one measurement workspace under retained arena pressure", c do
    with_page(c, "/copy", fn runtime, page, export ->
      opts = runtime.opts

      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      assert {:ok, 1} =
               StageHelpers.stage(
                 runtime,
                 page.interpretation,
                 page.credit,
                 export.assignment,
                 %{}
               )

      assert {:ok, retained, capacity} =
               Store.reserve_resource_up_to(opts, :scratch, opts.max_retained_bytes)

      try do
        assert capacity > 196_608
        assert :ok = Store.commit_resource(retained, capacity - 196_608)
        before = owned_receipts()
        assert :ok = Crawler.Export.Client.arm(opts, export.epoch)
        assert owned_receipts() == before
      after
        Store.release_resource(retained)
      end

      :ok
    end)
  end

  for privacy <- [:candidate, :private] do
    test "UTF16 #{privacy} decoded source retains its canonical physical witness", c do
      text = "<root><title>café</title></root>"
      wire = <<255, 254>> <> :unicode.characters_to_binary(text, :utf8, {:utf16, :little})

      req_options =
        if unquote(privacy) == :private do
          [
            adapter: fn request ->
              {request,
               Req.Response.new(
                 status: 200,
                 headers: [{"content-type", "application/xml"}],
                 body: wire
               )}
            end
          ]
        else
          Req.Test.stub(__MODULE__, fn conn ->
            conn
            |> Plug.Conn.put_resp_content_type("application/xml")
            |> Plug.Conn.resp(200, wire)
          end)

          [plug: {Req.Test, __MODULE__}, retry: false]
        end

      with_page(
        c,
        "/utf16",
        fn runtime, page, export ->
          assert page.body === text
          witness = :sys.get_state(Store).executions[runtime.opts.execution_lease]
          assert witness.physical_witness.digest === :crypto.hash(:sha256, wire)
          assert witness.decoded_witness.digest === :crypto.hash(:sha256, text)

          assert :ok =
                   StageHelpers.source(
                     runtime,
                     page.interpretation,
                     page.credit,
                     export.assignment
                   )

          assert {:ok, 1} =
                   StageHelpers.stage(
                     runtime,
                     page.interpretation,
                     page.credit,
                     export.assignment,
                     %{}
                   )

          source = helper(runtime).staged[row(runtime).descriptor.source_operation]
          assert read(runtime, source) === text
          assert source.source_revision === witness.physical_witness.revision
          assert source.digest === witness.decoded_witness.digest
          :ok
        end,
        %{req_options: req_options}
      )
    end
  end

  test "foreign occurrence bindings fail before lexical metadata is written", c do
    with_page(c, "/html", fn runtime, page, export ->
      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      before = owned_receipts()

      assert {:error, :invalid_bindings} =
               StageHelpers.stage(runtime, page.interpretation, page.credit, export.assignment, %{
                 make_ref() => make_ref()
               })

      assert owned_receipts() == before
      assert map_size(helper(runtime).staged) == 1
      :ok
    end)
  end

  test "function-valued bindings refuse before any producer Retained copy measurement", c do
    observer = self()
    key = make_ref()

    with_page(c, "/html", fn runtime, page, export ->
      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      [occurrence | _] = page.interpretation.collection.occurrences
      invalid = %{occurrence.id => fn -> send(observer, {key, :invoked}) end}
      before = owned_receipts()
      assert :erlang.trace_pattern({Crawler.Store.Retained, :_, :_}, true, [:local]) > 0
      assert 1 = :erlang.trace(self(), true, [:call, {:tracer, observer}])

      try do
        assert {:error, :invalid_bindings} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   export.assignment,
                   invalid
                 )
      after
        :erlang.trace(self(), false, [:call])
        :erlang.trace_pattern({Crawler.Store.Retained, :_, :_}, false, [:local])
      end

      delivered = :erlang.trace_delivered(self())

      receive do
        {:trace_delivered, _producer, ^delivered} -> :ok
      end

      assert owned_receipts() == before
      assert map_size(helper(runtime).staged) == 1
      send(observer, {key, :producer, self()})
      :ok
    end)

    assert_receive {^key, :producer, producer}
    refute_received {:trace, ^producer, :call, {Crawler.Store.Retained, _function, _args}}
    refute_received {^key, :invoked}
  end

  test "source substitution with the real revision fails the first-source witness", c do
    with_page(c, "/copy", fn runtime, page, export ->
      prepared = %{page.interpretation | source: <<2, 3, 4, 5>>}

      assert {:error, :source_witness_mismatch} =
               StageHelpers.source(runtime, prepared, page.credit, export.assignment)

      assert {:ok, nil, receipt} = Crawler.Export.Client.source_info(runtime.opts, export.epoch)
      Store.release_resource(receipt)
      :ok
    end)
  end

  test "missing source and changed owner assignment refuse before candidate writes", c do
    with_page(c, "/html", fn runtime, page, export ->
      assert {:error, :missing_target_source} =
               StageHelpers.stage(
                 runtime,
                 page.interpretation,
                 page.credit,
                 export.assignment,
                 %{}
               )

      assert {:error, :stale_assignment} =
               StageHelpers.source(runtime, page.interpretation, page.credit, %{
                 export.assignment
                 | public_id: String.duplicate("a", 24)
               })

      assert helper(runtime).staged == %{}
      :ok
    end)
  end

  test "one bounded copy refresh preserves waiting, empty progress and done", c do
    caller = self()
    key = make_ref()

    with_page(c, "/copy", fn runtime, page, export ->
      assert {:ok, 1} =
               Stage.refresh_with_epoch(runtime, runtime.epoch, {:batch, [], 1}, fn _, _, _, _ ->
                 flunk("unexpected callback")
               end)

      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      assert {:ok, info, receipt} = Crawler.Export.Client.source_info(runtime.opts, export.epoch)

      descriptor = %{
        source_operation: info.response.source_handle,
        source_revision: page.source_revision,
        lexical_operation: nil,
        analysis_revision: nil,
        public_id: export.assignment.public_id,
        render_mode: :copy
      }

      assert {:ok, 1} =
               Crawler.Export.Client.candidate(runtime.opts, export.epoch, 0, descriptor, %{})

      Store.release_resource(receipt)

      assert {:ok, {:batch, [], 1}, skipped_receipt} =
               Crawler.Export.Client.refresh_batch(runtime.opts, export.epoch, 1)

      Store.release_resource(skipped_receipt)
      assert :waiting = Crawler.Export.Client.refresh_batch(runtime.opts, export.epoch, 1)
      assert row(runtime).dirty?
      send(caller, {key, runtime.opts.generation, runtime.job.id})
      :ok
    end)

    assert_receive {^key, generation, target}

    assert :ok =
             Execution.run_job(
               Map.put(options(c, "/refresh"), :generation, generation),
               fn owned ->
                 assert {:ok, export} = Crawler.Export.Client.context(owned)
                 assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)

                 try do
                   with_runtime(context(owned, export, filesystem), fn runtime ->
                     assert {:ok, {:batch, [refresh], 1} = batch, batch_receipt} =
                              Crawler.Export.Client.refresh_batch(owned, export.epoch, 1)

                     assert refresh.target === target

                     try do
                       assert {:ok, 1} =
                                Stage.refresh_with_epoch(runtime, runtime.epoch, batch, fn _,
                                                                                           _,
                                                                                           _,
                                                                                           _ ->
                                  flunk("copy must not reparse")
                                end)

                       assert export_record(runtime).helper.targets[target].dirty? == false
                     after
                       assert {:ok, true} =
                                Crawler.Export.Client.release_refresh(
                                  owned,
                                  export.epoch,
                                  batch_receipt
                                )

                       Store.release_resource(batch_receipt)
                     end

                     assert :done = Crawler.Export.Client.refresh_batch(owned, export.epoch, 1)
                     :ok
                   end)
                 after
                   Store.release_resource(export.context_receipt)
                 end
               end
             )
  end

  test "emit_bound preserves raw callback results and deduplicated member bindings", c do
    body = ~s|<img src="missing.png" srcset="child.png 1x, child.png 2x">|

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
    end)

    with_page(
      c,
      "/html",
      fn runtime, page, export ->
        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        assert {:ok, fresh} = Crawler.Export.Client.context(runtime.opts)

        assert {:ok, index_receipt} =
                 Store.reserve_resource(runtime.opts, :scratch, 65_536)

        try do
          owner = self()
          observed = make_ref()

          handler = fn request, opts ->
            url = elem(request, tuple_size(request) - 1)

            if String.ends_with?(url, "missing.png") do
              {:error, :rejected}
            else
              opts = Map.merge(fresh.assignment.dispatch_context, Map.take(opts, [:html_tag]))
              opts = Map.put(opts, :url, url)
              assert {:ok, prepared} = Fetcher.Requester.prepare(opts)

              assert {:ok, claim, :fetch, admitted} =
                       Store.admit_direct(
                         opts,
                         prepared,
                         runtime.opts.crawler_deadline,
                         :fetch,
                         nil
                       )

              send(owner, {{observed, :claim}, claim})
              {:ok, admitted}
            end
          end

          results =
            Prepared.emit_bound(page.interpretation, handler, fn occurrence, raw ->
              send(owner, {observed, occurrence.id, raw})
              :ok
            end)

          refute match?({:error, _}, results)
          bindings = collect_bindings(observed, %{})
          assert map_size(bindings) == 3
          [missing, first, second] = page.interpretation.collection.occurrences
          assert is_reference(bindings[first.id])
          assert bindings[second.id] === bindings[first.id]
          assert bindings[missing.id] == nil

          assert {:ok, 1} =
                   StageHelpers.stage(
                     runtime,
                     page.interpretation,
                     page.credit,
                     export.assignment,
                     bindings
                   )

          assert row(runtime).bound.edges_digest ===
                   page.interpretation.collection.occurrences
                   |> Enum.map(&%{&1 | target: bindings[&1.id]})
                   |> edges()
                   |> Plan.edge_digest()

          assert_receive {{^observed, :claim}, claim}

          assert :ok =
                   Store.complete_job(
                     claim,
                     Crawler.Job.Outcome.new(:failed, :fixture),
                     :completion
                   )

          refute_receive {{^observed, :claim}, _claim}
        after
          Store.release_resource(index_receipt)
          Store.release_resource(fresh.context_receipt)
        end

        :ok
      end,
      %{assets: ["images"]}
    )
  end

  test "resolved CSS uses the exact owner vector without a second scan", c do
    body =
      ~s|<style>.x{--icon:url(icon.png);background:var(--icon)}</style><img class="x" src="own.png">|

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
    end)

    with_page(
      c,
      "/css",
      fn runtime, page, export ->
        prepared = page.interpretation
        assert [_] = prepared.css_collection.groups
        assert [_] = prepared.css_revision
        assert :ok = StageHelpers.source(runtime, prepared, page.credit, export.assignment)

        assert {:ok, 1} =
                 StageHelpers.stage(runtime, prepared, page.credit, export.assignment, %{})

        assert row(runtime).bound.css_stamp === prepared.css_revision
        [group] = prepared.css_collection.groups

        assert row(runtime).memberships[group.style_group].version.revision ===
                 hd(prepared.css_revision)

        :ok
      end,
      %{assets: ["images", "css"]}
    )
  end

  test "cached interpretation registers the existing validated source for its own target", c do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/javascript")
      |> Plug.Conn.resp(200, "const x = 1;")
    end)

    owner = self()
    key = make_ref()

    with_page(
      c,
      "/cached.js",
      fn runtime, page, export ->
        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        assert {:ok, 1} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   export.assignment,
                   %{}
                 )

        send(
          owner,
          {key, :source, row(runtime).descriptor.source_operation, runtime.opts.generation}
        )

        :ok
      end,
      %{javascript_goal: :script, store: Store}
    )

    assert_receive {^key, :source, operation, generation}

    with_page(
      c,
      "/cached.js",
      fn runtime, page, export ->
        assert runtime.opts.scheduler_mode == :interpret

        assert {:ok, info, receipt} =
                 Crawler.Export.Client.source_info(runtime.opts, export.epoch)

        assert info.response.source_handle === operation
        Store.release_resource(receipt)

        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        assert {:ok, 1} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   export.assignment,
                   %{}
                 )

        assert row(runtime).descriptor.source_operation === operation
        :ok
      end,
      %{javascript_goal: :module, store: Store, generation: generation}
    )
  end

  test "canonical backing follows the actual response when transport supplies a sub-binary", c do
    parent = :binary.copy(<<7>>, 20_000)
    body = binary_part(parent, 200, 100)
    assert :binary.referenced_byte_size(body) == byte_size(parent)

    with_page(
      c,
      "/subbinary",
      fn runtime, page, export ->
        assert page.body === body

        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        assert {:ok, 1} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   export.assignment,
                   %{}
                 )

        source = helper(runtime).staged[row(runtime).descriptor.source_operation]
        assert source.root_bytes == :binary.referenced_byte_size(page.body)
        assert read(runtime, source) === body
        :ok
      end,
      %{
        req_options: [
          adapter: fn request ->
            {request,
             Req.Response.new(status: 200, headers: [{"content-type", "image/png"}], body: body)}
          end
        ]
      }
    )
  end

  test "missing backing credit refuses source publication and releases producer workspaces", c do
    with_page(c, "/copy", fn runtime, page, export ->
      before = owned_receipts()

      assert {:error, {:limit, :backing_capacity}} =
               StageHelpers.source(
                 runtime,
                 page.interpretation,
                 %{page.credit | backing: []},
                 export.assignment
               )

      assert owned_receipts() == before
      assert {:ok, nil, receipt} = Crawler.Export.Client.source_info(runtime.opts, export.epoch)
      Store.release_resource(receipt)
      :ok
    end)
  end

  test "a stale assignment refuses a repeated stage without overwriting acknowledged metadata",
       c do
    with_page(c, "/html", fn runtime, page, export ->
      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      assert {:ok, 1} =
               StageHelpers.stage(
                 runtime,
                 page.interpretation,
                 page.credit,
                 export.assignment,
                 %{}
               )

      staged = helper(runtime).staged

      assert {:error, :stale_assignment} =
               StageHelpers.stage(
                 runtime,
                 page.interpretation,
                 page.credit,
                 export.assignment,
                 %{}
               )

      assert helper(runtime).staged === staged
      :ok
    end)
  end

  test "a fresh owner assignment reuses exact acknowledged lexical and bound operations", c do
    with_page(c, "/html", fn runtime, page, export ->
      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      assert {:ok, 1} =
               StageHelpers.stage(
                 runtime,
                 page.interpretation,
                 page.credit,
                 export.assignment,
                 %{}
               )

      staged = helper(runtime).staged
      acknowledged = row(runtime).bound
      assert {:ok, fresh} = Crawler.Export.Client.context(runtime.opts)

      try do
        assert fresh.assignment.candidate === row(runtime).descriptor
        assert fresh.assignment.bound === acknowledged

        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, fresh.assignment)

        assert {:ok, 1} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   fresh.assignment,
                   %{}
                 )

        assert row(runtime).bound === acknowledged
        assert helper(runtime).staged === staged
      after
        Store.release_resource(fresh.context_receipt)
      end

      :ok
    end)
  end

  test "four occupied retained roles refuse unfunded binding copies before metadata IO", c do
    with_page(c, "/html", fn runtime, page, export ->
      assert length(page.credit.retained) == 3

      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      assert {:ok, extra} = Store.reserve_resource(runtime.opts, :analysis, 1)

      try do
        credit = %{page.credit | retained: page.credit.retained ++ [extra]}
        before = owned_receipts()

        assert {:error, :unfunded} =
                 StageHelpers.stage(runtime, page.interpretation, credit, export.assignment, %{})

        assert owned_receipts() == before
        assert map_size(helper(runtime).staged) == 1
      after
        Store.release_resource(extra)
      end

      :ok
    end)
  end

  test "multiple genuine CSS group stamps stage under the existing analysis limits", c do
    body = css_frames(12)

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
    end)

    with_page(
      c,
      "/frames",
      fn runtime, page, export ->
        assert length(page.interpretation.css_collection.groups) == 12
        assert length(page.interpretation.css_revision) == 12
        stamp_bytes = :erlang.external_size(page.interpretation.css_revision)
        assert stamp_bytes > 256

        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        result =
          StageHelpers.stage(runtime, page.interpretation, page.credit, export.assignment, %{})

        assert result == {:ok, 1},
               "Stage.stage returned #{inspect(result)} for #{stamp_bytes}-byte exact CSS vector"

        assert row(runtime).bound.css_stamp === page.interpretation.css_revision
        :ok
      end,
      %{
        assets: ["css", "images"],
        max_css_work: 500,
        max_css_pictures: 100,
        max_manifest_bytes: 4_000_000
      }
    )
  end

  test "more than sixteen CSS memberships use bounded owner queries and one final map", c do
    body = css_frames(17)

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
    end)

    with_page(
      c,
      "/many-frames",
      fn runtime, page, export ->
        assert length(page.interpretation.css_collection.groups) == 17
        assert length(page.interpretation.css_revision) == 17

        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        before = owned_receipts()

        assert {:ok, 1} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   export.assignment,
                   %{}
                 )

        assert owned_receipts() == before
        assert map_size(row(runtime).memberships) == 17
        assert row(runtime).bound.css_stamp === page.interpretation.css_revision
        :ok
      end,
      %{
        assets: ["css", "images"],
        max_css_work: 500,
        max_css_pictures: 100,
        max_manifest_bytes: 4_000_000
      }
    )
  end

  test "an outdated resolved CSS vector retains its lexical candidate without a bound", c do
    body = ~s|<style>.x{--icon:url(icon.png);background:var(--icon)}</style>|

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
    end)

    with_page(
      c,
      "/css",
      fn runtime, page, export ->
        prepared = page.interpretation
        assert [group] = prepared.css_collection.groups
        assert :ok = StageHelpers.source(runtime, prepared, page.credit, export.assignment)

        css =
          Map.merge(runtime.opts, %{mode: :stylesheet, style_group: group.style_group})

        changed = ".x{--icon:url(changed.png);background:var(--icon)}"

        assert {:ok, _} =
                 resolve_stylesheet(css, changed)

        assert :superseded =
                 StageHelpers.stage(runtime, prepared, page.credit, export.assignment, %{})

        assert row(runtime).dirty? == true
        assert is_reference(row(runtime).descriptor.lexical_operation)
        assert row(runtime).bound == nil
        assert map_size(helper(runtime).staged) == 2
        :ok
      end,
      %{assets: ["css", "images"]}
    )
  end

  test "a no-member CSS fanout returns empty progress before waiting for source metadata", c do
    with_page(c, "/copy", fn runtime, page, export ->
      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      css = Map.merge(runtime.opts, %{mode: :stylesheet, style_group: make_ref()})
      body = "a{background:var(--fallback,url(image.png))}"

      assert {:ok, [_]} =
               resolve_stylesheet(css, body)

      assert {:ok, {:batch, [], 1} = batch, receipt} =
               Crawler.Export.Client.refresh_batch(runtime.opts, export.epoch, 1)

      try do
        assert {:ok, 1} =
                 Stage.refresh_with_epoch(runtime, runtime.epoch, batch, fn _, _, _, _ ->
                   flunk("empty fanout callback")
                 end)
      after
        Store.release_resource(receipt)
      end

      assert {:ok, {:batch, [], 1}, receipt} =
               Crawler.Export.Client.refresh_batch(runtime.opts, export.epoch, 1)

      Store.release_resource(receipt)
      assert :waiting = Crawler.Export.Client.refresh_batch(runtime.opts, export.epoch, 1)
      :ok
    end)
  end

  test "producer death retires filesystem staging and lease grants", c do
    previous = Process.flag(:trap_exit, true)
    caller = self()
    key = make_ref()

    task =
      Task.async(fn ->
        Execution.run_job(options(c, "/html"), fn owned ->
          assert %Crawler.Store.Page{} = page = Fetcher.fetch(Map.put(owned, :save_to, nil))
          assert {:ok, export} = Crawler.Export.Client.context(owned)
          assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)

          with_runtime(context(owned, export, filesystem), fn runtime ->
            assert :ok =
                     StageHelpers.source(
                       runtime,
                       page.interpretation,
                       page.credit,
                       export.assignment
                     )

            assert {:ok, 1} =
                     StageHelpers.stage(
                       runtime,
                       page.interpretation,
                       page.credit,
                       export.assignment,
                       %{}
                     )

            send(
              caller,
              {key, self(), filesystem.filesystem, filesystem.receipt.stage,
               owned.execution_lease}
            )

            receive do
              :finish -> :ok
            end
          end)
        end)
      end)

    assert_receive {^key, producer, filesystem, stage, lease}, 5000
    monitor = Process.monitor(producer)
    Process.exit(producer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^producer, :killed}
    assert catch_exit(Task.await(task)) == {:killed, {Task, :await, [task, 5000]}}
    assert_receive {:EXIT, task_pid, :killed} when task_pid == task.pid
    Process.flag(:trap_exit, previous)
    Store.dispose_scope(c.scope)
    wait(fn -> assert(not Process.alive?(filesystem) and not File.exists?(stage)) end)

    wait(fn ->
      assert(
        not Enum.any?(:sys.get_state(Store).resources.receipts, fn {_ref, record} ->
          Enum.any?(record.holders, fn {_holder, grant} -> grant.lease === lease end)
        end)
      )
    end)
  end

  test "real sealing resolves successful cycles locally and missing targets safely online", c do
    Req.Test.stub(__MODULE__, fn conn ->
      other = if conn.request_path == "/a", do: "/b", else: "/a"
      body = ~s|<a href="#{other}#loop">cycle</a><a href="/missing#safe">missing</a>|
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
    end)

    caller = self()
    key = make_ref()

    first =
      Task.async(fn -> cycle_target(c, "/a", %{max_manifest_bytes: 4_000_000}, caller, key) end)

    assert_receive {^key, first_producer, a, generation}, 5000

    second =
      Task.async(fn ->
        cycle_target(
          c,
          "/b",
          %{generation: generation, max_manifest_bytes: 4_000_000},
          caller,
          key
        )
      end)

    assert_receive {^key, second_producer, b, ^generation}, 5000
    send(first_producer, {key, b})
    send(second_producer, {key, a})
    assert :ok = Task.await(first)
    assert :ok = Task.await(second)

    opts =
      options(c, "/a")
      |> Map.merge(%{generation: generation, max_manifest_bytes: 4_000_000})
      |> Crawler.Options.assign_defaults()

    # The execution of the producer that returned last can still end.
    closed =
      wait(fn ->
        assert {:ok, closed} = ExportLifecycleHelpers.close_export(opts)
        closed
      end)

    assert :ok =
             Execution.run_finalizer(Map.merge(opts, closed), fn owned ->
               assert {:ok, export} = Crawler.Export.Client.context(owned)
               assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)

               try do
                 prepare_all(owned, export.epoch, closed.close_token, filesystem.receipt)

                 assert {:ok, %{snapshot: snapshot, staged: staged}, receipt} =
                          Crawler.Export.Client.seal(owned, export.epoch, closed.close_token)

                 try do
                   with_runtime(context(owned, export, filesystem), fn runtime ->
                     for {target, child} <- [{a, b}, {b, a}] do
                       plan = staged[snapshot.artifacts[target].analysis_handle]

                       with_funding(
                         owned,
                         plan.limit - plan.unavailable,
                         plan.unavailable,
                         fn funding ->
                           assert {:ok, output_plan, bytes, stats} =
                                    Runtime.render_output(
                                      runtime.recovery_receipt,
                                      snapshot,
                                      target,
                                      staged,
                                      funding
                                    )

                           size = :binary.referenced_byte_size(bytes)
                           assert :ok = Store.commit_resource(funding.overlap, size)

                           assert {:ok, operation} =
                                    Runtime.stage_output(
                                      runtime,
                                      output_plan,
                                      bytes,
                                      Map.take(funding, [
                                        :retained,
                                        :backing,
                                        :overlap,
                                        :unavailable
                                      ]),
                                      {snapshot.seal_token, target},
                                      :wait
                                    )

                           output =
                             read(runtime, %{
                               area: :archive,
                               path: snapshot.artifacts[target].path
                             })

                           assert output =~
                                    Path.basename(snapshot.artifacts[child].path) <> "#loop"

                           assert output =~ "https://stage.test/missing#safe"
                           assert stats.budget.limit === plan.limit
                           assert stats.budget.counts.occurrences === plan.occurrences

                           assert is_reference(operation)
                           :ok
                         end
                       )
                     end

                     :ok
                   end)
                 after
                   Store.release_resource(receipt)
                 end
               after
                 Store.release_resource(export.context_receipt)
               end
             end)
  end

  # A first staging writes one ETF that is both its lexical and its bound
  # version. The stylesheet changes before the group query, between it and
  # that write, or between the write or its candidate and discovery.
  for phase <- [:before_query, :query, :staged, :candidate] do
    test "a later claimed executor refreshes CSS metadata changed at #{phase} without replacing its lexical checkpoint",
         c do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.resp(200, ~s|<style>.x{--i:url(one.png);background:var(--i)}</style>|)
      end)

      key = make_ref()
      {generation, target, lexical} = outdated_staging(c, key, unquote(phase))
      # A candidate that was recorded with the old revision is recorded again.
      version = if unquote(phase) == :candidate, do: 2, else: 1
      assert_refreshed(c, key, {generation, target, lexical}, version)
    end
  end

  # Stages a target whose style group changes while it is staged, so the target
  # has a lexical candidate and no bound version.
  defp outdated_staging(c, key, phase) do
    caller = self()
    settings = %{assets: ["css", "images"], max_css_work: 500, max_css_pictures: 100}

    consume = fn runtime, page, export ->
      assert [group] = page.interpretation.css_collection.groups
      assignment = export.assignment
      prepared = page.interpretation
      assert :ok = StageHelpers.source(runtime, prepared, page.credit, assignment)
      send(caller, {key, :sourced, self(), runtime.opts.generation, group.style_group})

      receive do
        {^key, :stage} -> :ok
      end

      assert :superseded = StageHelpers.stage(runtime, prepared, page.credit, assignment, %{})
      assert row(runtime).bound == nil
      assert row(runtime).version == 1
      lexical = row(runtime).descriptor.lexical_operation
      plan = helper(runtime).staged[lexical]
      assert plan.path == assignment.lexical_path
      assert read(runtime, plan) != ""
      send(caller, {key, runtime.job.id, lexical})
      :ok
    end

    task = Task.async(fn -> with_page(c, "/css-refresh", consume, settings) end)
    assert_receive {^key, :sourced, executor, generation, group}, 5000
    change = fn -> change_css(c, generation, group, "two.png") end
    interleave(phase, executor, fn -> send(executor, {key, :stage}) end, change)
    assert :ok = Task.await(task, 10_000)
    assert_receive {^key, target, lexical}
    {generation, target, lexical}
  end

  defp interleave(:before_query, _executor, stage, change) do
    change.()
    stage.()
  end

  defp interleave(phase, executor, stage, change) do
    hook = hold_command(executor, held_command(phase))
    stage.()
    assert_receive {:command_held, ^hook, store}, 5000
    true = :erlang.suspend_process(executor)
    send(store, {hook, :continue})
    change.()
    true = :erlang.resume_process(executor)
  end

  # The command that ends each phase of the first staging.
  defp held_command(:query), do: :group_versions
  defp held_command(:staged), do: :written
  defp held_command(:candidate), do: :candidate

  # A Store debug hook that holds one export command of `executor`.
  defp hold_command(executor, name) do
    test = self()
    hook = make_ref()

    hold = fn
      :armed, {:in, {:"$gen_call", {^executor, _}, request}}, _name ->
        if command_name(request) == name do
          send(test, {:command_held, hook, self()})

          receive do
            {^hook, :continue} -> :held
          end
        else
          :armed
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(Store, {hook, hold, :armed})
    on_exit(fn -> :sys.remove(Store, hook) end)
    hook
  end

  defp command_name(request) do
    case request do
      {:execution, _, {:export, _, {:funded_command, _, _, command}}, _} -> elem(command, 0)
      {:execution, _, {:export, _, command}} -> elem(command, 0)
      _ -> nil
    end
  end

  # A later execution binds the target again from its lexical checkpoint.
  defp assert_refreshed(c, key, {generation, target, lexical}, version) do
    caller = self()

    with_refresh_batch(c, generation, fn runtime, {:batch, [refresh], visited} = batch ->
      owned = runtime.opts
      assert refresh.target === target
      assert refresh.descriptor.lexical_operation === lexical
      original = refresh.lexical
      before = owned_receipts()

      assert {:ok, ^visited} =
               Stage.refresh_with_epoch(runtime, runtime.epoch, batch, fn row,
                                                                          replay,
                                                                          credit,
                                                                          consume ->
                 refresh_row(owned, key, row, replay, credit, consume)
               end)

      assert_receive {^key, :css_receipts, css_receipts}
      assert length(css_receipts) == 2
      resources = :sys.get_state(Store).resources.receipts

      assert Enum.sort(Enum.map(css_receipts, &resources[&1].kind)) == [:css_facts, :scratch]

      refute Enum.any?(resources, fn {_ref, record} ->
               record.kind == :css_snapshot and Map.has_key?(record.holders, self())
             end)

      assert Map.drop(owned_receipts(), css_receipts) == before
      send(caller, {key, :producer, self(), owned.execution_lease})
      updated = export_record(runtime).helper.targets[target]
      assert updated.dirty? == false
      assert updated.version == version
      assert updated.descriptor.lexical_operation === lexical
      assert helper(runtime).staged[lexical] === original

      assert helper(runtime).staged[updated.bound.operation].path ==
               refresh.assignment.bound_prefix <> Integer.to_string(updated.version) <> ".etf"
    end)

    assert_receive {^key, :producer, producer, lease}

    wait(fn ->
      assert(
        not Enum.any?(:sys.get_state(Store).resources.receipts, fn {_ref, record} ->
          match?(%{lease: ^lease}, record.holders[producer])
        end)
      )
    end)
  end

  defp with_refresh_batch(c, generation, consume) do
    assert :ok =
             Execution.run_job(
               Map.merge(options(c, "/refresh"), %{generation: generation}),
               fn owned ->
                 assert {:ok, export} = Crawler.Export.Client.context(owned)
                 assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)

                 assert {:ok, batch, receipt} =
                          Crawler.Export.Client.refresh_batch(owned, export.epoch)

                 try do
                   consume.(context(owned, export, filesystem), batch)
                   :ok
                 after
                   Store.release_resource(receipt)
                   Store.release_resource(export.context_receipt)
                 end
               end
             )
  end

  defp refresh_row(owned, key, row, replay, credit, consume) do
    opts =
      row.assignment.dispatch_context
      |> Map.merge(replay.analysis.source_options)
      |> Map.merge(Map.take(owned, [:execution_lease, :scheduler_claim, :crawler_deadline]))
      |> Map.put(:source_revision, replay.source_revision)

    assert {:ok, addition} = Store.reserve_resource(owned, :analysis, row.lexical.read_capacity)

    try do
      analysis = %{replay.analysis | budget: replay.bound.budget}
      assert {:ok, groups} = Crawler.Analysis.css_groups_result(analysis, opts)
      before_css = owned_receipts()
      assert {:ok, css} = Crawler.Parser.CssSheets.resolve_groups(opts, groups.groups)
      css_receipts = Map.keys(owned_receipts()) -- Map.keys(before_css)
      send(self(), {key, :css_receipts, css_receipts})
      assert {:ok, prepared} = Parser.prepare_collection(analysis, opts, css, groups)
      assert prepared.analysis.revision === row.descriptor.analysis_revision
      assert prepared.analysis.allocation === replay.analysis.allocation
      consume.(prepared, %{credit | retained: credit.retained ++ [addition]}, %{})
    after
      Store.release_resource(addition)
    end
  end

  # The refresh loses at discovery, or because another refresh already settled
  # its target.
  for loss <- [:discovery, :target] do
    test "a refresh that is superseded after its metadata is staged releases it (#{loss})", c do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.resp(200, ~s|<style>.x{--i:url(one.png);background:var(--i)}</style>|)
      end)

      {generation, target, group} = outdated_css_target(c)
      hook = hold_staging(self())
      refresh = Task.async(fn -> refresh(c, "/refresh", generation, hook) end)
      assert_receive {:bound_staging, filesystem, hook, executor, superseded}
      true = :erlang.suspend_process(executor)
      send(filesystem, {hook, :continue})
      change_css(c, generation, group, "three.png")
      if unquote(loss) == :target, do: assert(refresh(c, "/other-refresh", generation) == :ok)
      true = :erlang.resume_process(executor)
      assert Task.await(refresh, 10_000) == :ok
      {record, row} = settled_target(c, generation, target)
      lexical = record.helper.staged[row.descriptor.lexical_operation]
      current = record.helper.staged[row.bound.operation]
      refute current.path == superseded

      # Only the lexical version and the current bound version stay staged.
      metadata = for {_, %Plan{kind: :metadata} = plan} <- record.helper.staged, do: plan
      paths = metadata |> Enum.map(& &1.path) |> Enum.sort()
      assert paths == Enum.sort([lexical.path, current.path])
      assert record.helper.manifest.staged_metadata_bytes == lexical.bytes + current.bytes

      # The discard cast precedes this call.
      :sys.get_state(filesystem)
      root = Path.join(record.receipt.stage, "metadata")
      refute File.exists?(Path.join(root, superseded))
      assert File.exists?(Path.join(root, current.path))
    end
  end

  test "a discovery that is not applied discards no file of the version it would replace", c do
    body = Enum.map_join(1..60, &~s|<a href="/child-with-a-long-name-#{&1}">x</a>|)

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.resp(200, body)
    end)

    with_page(
      c,
      "/html",
      fn runtime, page, export ->
        assert :ok =
                 StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

        assert {:ok, 1} =
                 StageHelpers.stage(
                   runtime,
                   page.interpretation,
                   page.credit,
                   export.assignment,
                   %{}
                 )

        key = {runtime.opts.scope, runtime.opts.generation}
        target = runtime.job.id
        %{bound: bound, descriptor: descriptor} = row(runtime)
        edges = row(runtime).edges
        plan = helper(runtime).staged[bound.operation]
        second = make_ref()
        third = make_ref()
        memberships = %{make_ref() => %{serial: 1, revision: make_ref()}}

        # A second bound version, dirtied by a new candidate, and a third one.
        {:ok, helper} = staged_copy(helper(runtime), export.epoch, second, plan, "second.etf")

        {:ok, helper, []} =
          Export.discovered(
            helper,
            target,
            1,
            %{},
            %{bound | operation: second},
            edges,
            Plan.edge_digest(edges)
          )

        {:ok, 2, helper} = Export.candidate(helper, target, 1, descriptor, memberships, nil)
        {:ok, helper} = staged_copy(helper, export.epoch, third, plan, "third.etf")
        next = %{bound | operation: third}

        # This process stands in for the filesystem, so it sees every discard.
        record = %{export_record(runtime) | helper: helper, filesystem: self()}
        state = ExportRun.put(:sys.get_state(Store), key, record)

        discover =
          &ExportRun.discovered(
            &1,
            runtime.opts,
            export.epoch,
            target,
            2,
            memberships,
            next,
            edges,
            Plan.edge_digest(edges)
          )

        ledger = Crawler.Store.ResourceManager.ledger(state)
        # Other work that could release credit leaves the refusal unapplied.
        spent = put_in(state.resources.limit, ledger.used + ledger.budget.global)
        spent = put_in(spent.resources.open_arenas, 2)
        assert {{:error, _reason}, _state} = discover.(spent)
        refute_received {:"$gen_cast", {:discard, _area, _path}}

        assert {:ok, applied} = discover.(state)
        assert_received {:"$gen_cast", {:discard, :metadata, "metadata/bound/copy/second.etf"}}
        refute Map.has_key?(applied.exports[key].helper.staged, second)
        :ok
      end,
      %{max_manifest_bytes: 1_048_576}
    )
  end

  defp edges([%{source_revision: revision} | _] = occurrences) do
    {:ok, edges} = Crawler.Export.Manifest.edges(occurrences, revision)
    edges
  end

  defp staged_copy(helper, epoch, operation, plan, name) do
    plan = %{plan | path: "metadata/bound/copy/" <> name}

    with {:ok, helper} <- Export.reserve(helper, epoch, operation, plan, nil),
         do: Export.written(helper, operation)
  end

  # Stages a target whose style group changed before its first staging, so the
  # target has a lexical candidate and no bound version.
  defp outdated_css_target(c) do
    test = self()
    key = make_ref()

    with_page(
      c,
      "/css-refresh",
      fn runtime, page, export ->
        assert [%{style_group: group}] = page.interpretation.css_collection.groups
        prepared = page.interpretation
        assert :ok = StageHelpers.source(runtime, prepared, page.credit, export.assignment)
        resolve_group(runtime.opts, group, "two.png")

        assert :superseded =
                 StageHelpers.stage(runtime, prepared, page.credit, export.assignment, %{})

        send(test, {key, {runtime.opts.generation, runtime.job.id, group}})
        :ok
      end,
      %{assets: ["css", "images"], max_css_work: 500, max_css_pictures: 100}
    )

    assert_receive {^key, staged}
    staged
  end

  # A filesystem debug hook that holds the first bound version it stages, after
  # the candidate and before discovery.
  defp hold_staging(test) do
    hook = make_ref()

    {hook,
     fn
       :armed,
       {:in,
        {:"$gen_call", {executor, _}, {:stage, _, :metadata, "metadata/bound/" <> _ = path, _}}},
       _ ->
         send(test, {:bound_staging, self(), hook, executor, path})

         receive do
           {^hook, :continue} -> :held
         end

       state, _event, _name ->
         state
     end}
  end

  # Refreshes the run in its own execution.
  defp refresh(c, path, generation, hook \\ nil) do
    Execution.run_job(Map.put(options(c, path), :generation, generation), fn owned ->
      assert {:ok, export} = Crawler.Export.Client.context(owned)
      assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)
      if hook, do: :ok = :sys.install(filesystem.filesystem, Tuple.append(hook, :armed))
      Store.release_resource(export.context_receipt)
      Crawler.Export.Producer.refresh(owned)
    end)
  end

  # A late notice of the same CSS change dirties the target again; refresh it
  # until it is clean.
  defp settled_target(c, generation, target) do
    wait(fn ->
      path = "/settle-refresh/#{System.unique_integer([:positive])}"
      assert refresh(c, path, generation) == :ok
      record = :sys.get_state(Store).exports[{c.scope, generation}]
      row = record.helper.targets[target]
      assert not row.dirty? and record.helper.pending_fanouts == 0
      {record, row}
    end)
  end

  defp change_css(c, generation, group, url) do
    epoch = fn -> :sys.get_state(Store).exports[{c.scope, generation}].css_epoch end
    before = epoch.()

    assert :ok =
             Execution.run_job(
               Map.put(options(c, "/change-css"), :generation, generation),
               fn owned ->
                 resolve_group(owned, group, url)
                 :ok
               end
             )

    wait(fn -> assert epoch.() > before end)
  end

  defp resolve_group(opts, group, url) do
    css = Map.merge(opts, %{mode: :stylesheet, style_group: group})
    assert {:ok, _} = resolve_stylesheet(css, ".x{--i:url(#{url});background:var(--i)}")
  end

  test "rewrite refresh replays the immutable capsule and releases grants after callback failure",
       c do
    caller = self()
    key = make_ref()

    with_page(c, "/html", fn runtime, page, export ->
      assert :ok =
               StageHelpers.source(runtime, page.interpretation, page.credit, export.assignment)

      assert {:ok, 1} =
               StageHelpers.stage(
                 runtime,
                 page.interpretation,
                 page.credit,
                 export.assignment,
                 %{}
               )

      assert :superseded =
               Crawler.Export.Client.discovered(
                 runtime.opts,
                 export.epoch,
                 0,
                 %{},
                 row(runtime).bound,
                 [],
                 Plan.empty_edge_digest()
               )

      send(caller, {key, runtime.opts.generation})
      :ok
    end)

    assert_receive {^key, generation}

    assert :ok =
             Execution.run_job(
               Map.put(options(c, "/refresh"), :generation, generation),
               fn owned ->
                 assert {:ok, export} = Crawler.Export.Client.context(owned)
                 assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)

                 try do
                   with_runtime(context(owned, export, filesystem), fn runtime ->
                     assert {:ok, {:batch, [_], 1} = batch, receipt} =
                              Crawler.Export.Client.refresh_batch(owned, export.epoch, 1)

                     try do
                       before = owned_receipts()

                       assert_raise RuntimeError, "refresh callback", fn ->
                         Stage.refresh_with_epoch(runtime, runtime.epoch, batch, fn row,
                                                                                    replay,
                                                                                    credit,
                                                                                    _consume ->
                           assert replay.source_revision === row.descriptor.source_revision
                           assert replay.analysis.revision === row.descriptor.analysis_revision
                           assert replay.original_budget.limit === row.lexical.limit

                           assert replay.bound.budget.counts.occurrences ===
                                    row.lexical.occurrences

                           assert replay.analysis.limits ===
                                    Map.new(
                                      Crawler.Limits.analysis(row.assignment.dispatch_context)
                                    )

                           assert {:ok, _} =
                                    Crawler.Analysis.continuation_budget(
                                      replay.analysis,
                                      replay.bound
                                    )

                           assert credit.unavailable === row.lexical.unavailable
                           assert length(credit.retained) == 1
                           assert length(credit.backing) == 1
                           raise "refresh callback"
                         end)
                       end

                       assert owned_receipts() == before
                       :ok
                     after
                       Store.release_resource(receipt)
                     end
                   end)
                 after
                   Store.release_resource(export.context_receipt)
                 end
               end
             )
  end

  defp css_frames(count) do
    Enum.map_join(1..count, fn n ->
      ~s|<iframe srcdoc="<style>.x{--i:url(i#{n}.png);background:var(--i)}</style>"></iframe>|
    end)
  end

  defp cycle_target(c, path, extra, caller, key) do
    with_page(
      c,
      path,
      fn runtime, page, export ->
        send(caller, {key, self(), runtime.job.id, runtime.opts.generation})

        receive do
          {^key, child} ->
            assert :ok =
                     StageHelpers.source(
                       runtime,
                       page.interpretation,
                       page.credit,
                       export.assignment
                     )

            assert {:ok, receipt} = Store.reserve_resource(runtime.opts, :scratch, 65_536)

            try do
              assert {:ok, 1} =
                       StageHelpers.stage(
                         runtime,
                         page.interpretation,
                         page.credit,
                         export.assignment,
                         cycle_bindings(page.interpretation, child)
                       )
            after
              Store.release_resource(receipt)
            end
        end

        :ok
      end,
      extra
    )
  end

  defp cycle_bindings(prepared, child) do
    owner = self()
    observed = make_ref()

    handler = fn request, _opts ->
      if elem(request, tuple_size(request) - 1) =~ "/missing",
        do: {:error, :rejected},
        else: {:ok, %{target_handle: child}}
    end

    results =
      Prepared.emit_bound(prepared, handler, fn occurrence, raw ->
        send(owner, {observed, occurrence.id, raw})
        :ok
      end)

    refute match?({:error, _}, results)
    collect_bindings(observed, %{})
  end

  defp prepare_all(opts, epoch, token, _recovery, cursor \\ nil) do
    case Crawler.Export.Client.prepare(opts, epoch, token, cursor) do
      {:ok, {:more, next}} -> prepare_all(opts, epoch, token, nil, next)
      {:ok, :done} -> :ok
    end
  end

  defp with_funding(opts, bytes, unavailable, consume) do
    assert {:ok, receipt} = Store.reserve_resource(opts, :snapshot, bytes)

    try do
      assert {:ok, funding} =
               Store.resource_funding(
                 opts,
                 %{retained: [], backing: [], overlap: receipt, unavailable: unavailable}
               )

      consume.(funding)
    after
      Store.release_resource(receipt)
    end
  end

  defp collect_bindings(key, bindings) do
    receive do
      {^key, id, {:ok, %{target_handle: target}}} ->
        collect_bindings(key, Map.put(bindings, id, target))

      {^key, id, _raw} ->
        collect_bindings(key, Map.put(bindings, id, nil))
    after
      0 -> bindings
    end
  end

  defp with_page(c, path, consume, extra \\ %{}) do
    assert :ok =
             Execution.run_job(Map.merge(options(c, path), extra), fn owned ->
               assert %Crawler.Store.Page{} = page = Fetcher.fetch(Map.put(owned, :save_to, nil))
               assert {:ok, export} = Crawler.Export.Client.context(owned)
               assert {:ok, filesystem} = Crawler.Export.Client.filesystem(owned, export.epoch)

               try do
                 with_runtime(context(owned, export, filesystem), fn runtime ->
                   consume.(runtime, page, export)
                 end)
               after
                 Store.release_resource(export.context_receipt)
               end
             end)
  end

  defp context(opts, export, filesystem),
    do: Runtime.new(opts, export.epoch, export.job, filesystem)

  defp with_runtime(runtime, consume), do: consume.(runtime)

  defp options(c, path),
    do: %{
      url: "https://stage.test" <> path,
      scope: c.scope,
      save_to: Path.join(c.root, "archive"),
      store: nil,
      respect_robots: false,
      max_body: 1_000_000,
      max_analysis_bytes: 16_000_000,
      max_manifest_bytes: 262_144,
      # No test here is about this deadline.
      attempt_timeout: 60_000,
      retries: 0,
      interval: 0,
      req_options: [plug: {Req.Test, __MODULE__}, retry: false]
    }

  defp helper(runtime), do: export_record(runtime).helper
  defp row(runtime), do: export_record(runtime).helper.targets[runtime.job.id]

  defp export_record(runtime),
    do:
      :sys.get_state(Store).exports[
        {runtime.opts.scope, runtime.opts.generation}
      ]

  defp read(runtime, plan),
    do:
      File.read!(
        Path.join([
          runtime.recovery_receipt.stage,
          Atom.to_string(plan.area),
          plan.path
        ])
      )

  defp owned_receipts() do
    :sys.get_state(Store).resources.receipts
    |> Enum.filter(fn {_ref, record} -> Map.has_key?(record.holders, self()) end)
    |> Map.new(fn {ref, record} ->
      {ref, record.actual || record.capacity}
    end)
  end
end

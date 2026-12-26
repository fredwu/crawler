defmodule Crawler.Export.StagedFinalizerTest do
  # Sync because its funding fixture holds about 29 MB, close to half of the
  # Store-wide retained budget, for the length of a test.
  use ExUnit.Case, async: false

  import Crawler.FilesystemHelpers
  import Crawler.ManifestHelpers
  import Crawler.TestHelpers, only: [empty_store: 0]

  alias Crawler.Analysis
  alias Crawler.Execution
  alias Crawler.Export.Filesystem, as: FS
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Manifest
  alias Crawler.Export.Plan
  alias Crawler.Export.StagedIO
  alias Crawler.Job
  alias Crawler.Job.Outcome
  alias Crawler.StageHelpers
  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.Store.Funding
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources

  # No test here is about a deadline.
  @long 60_000

  @analysis_limits %{
    max_bytes: 1_000_000,
    max_total_bytes: 16_000_000,
    max_regions: 20_000,
    max_depth: 16,
    max_facts: 40_000,
    max_occurrences: 4000,
    max_edits: 4000,
    max_output_bytes: 2_000_000
  }
  @limits %{
    max_targets: 20,
    max_representations: 20,
    max_artifacts: 20,
    max_edges: 4000,
    max_manifest_bytes: 4_000_000,
    max_staged_bytes: 40_000_000,
    max_staged_metadata_bytes: 24_000_000,
    max_file_bytes: 16_000_000,
    max_files: 100
  }

  setup do
    empty_store()
    :ok
  end

  test "role credits stay disjoint and every imported grant is fenced" do
    with_context(fn c ->
      assert StagedIO.credit_spec(c.funding) == c.credit

      for malformed <- [
            %{c.credit | retained: [c.resource]},
            %{c.credit | backing: c.credit.retained},
            %{c.credit | retained: List.duplicate(hd(c.credit.retained), 5)},
            %{c.credit | backing: [make_ref()]},
            %{c.credit | unavailable: -1}
          ] do
        assert {:error, :unfunded} = Funding.validate(c.ledger, malformed, c.lease, self())
      end

      {analysis, original, bound} = analyze("<p>credits</p>", "text/html", fn _ -> nil end)
      {:ok, plan} = plan_metadata(c, "credits.etf", analysis, original, bound, nil)

      assert {:ok, overlap_only} =
               Funding.validate(
                 c.ledger,
                 %{retained: [], backing: [], overlap: c.resource, unavailable: 0},
                 c.lease,
                 self()
               )

      assert {:error, {:limit, :retained_capacity}} =
               StagedIO.encode(plan, analysis, original, bound, overlap_only)

      assert {:ok, no_backing} =
               Funding.validate(c.ledger, %{c.credit | backing: []}, c.lease, self())

      assert {:error, {:limit, :backing_capacity}} =
               StagedIO.encode(plan, analysis, original, bound, no_backing)

      assert :ok = Store.release_resource(hd(c.credit.backing))
      assert {:error, :stale_resource} = StagedIO.authorized(c.funding, 0)
      assert {:error, :unfunded} = Funding.validate(c.ledger, c.credit, c.lease, self())
    end)
  end

  test "unavailable baseline and converted root keep the original seeded pipeline" do
    with_context(fn c ->
      unavailable = 6_000_000

      {analysis, original, bound} =
        analyze(~s|<a href="/seed">seed</a>|, "text/html", fn _ -> nil end, unavailable)

      assert {:ok, funding} =
               Funding.validate(c.ledger, %{c.credit | unavailable: unavailable}, c.lease, self())

      assert {:ok, plan} =
               plan_metadata(c, "seed.etf", analysis, original, bound, :css_final, %{
                 unavailable: unavailable,
                 root: :borrowed
               })

      assert {:error, :funding_lineage_mismatch} =
               StagedIO.encode(plan, analysis, original, bound, c.funding)

      {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, funding)
      {:ok, _} = write(plan, bytes, c.fs)
      {:ok, replay} = StagedIO.replay(plan, c.receipt, funding)
      assert replay.bound.budget.retained >= unavailable

      assert replay.bound.budget.retained ==
               unavailable + plan.read_capacity - plan.bytes -
                 elem(Plan.measure(Map.delete(original, :budget), plan.read_capacity), 1)

      assert replay.bound.budget.limit == 16_000_000
      assert replay.bound.budget.counts == bound.budget.counts

      opts =
        Map.merge(@analysis_limits, %{
          content_type: "text/javascript",
          headers: [{"content-type", "text/javascript; charset=windows-1252"}],
          url: "https://example.test/script.js",
          javascript_goal: :script
        })

      seed = Crawler.Analysis.Budget.new(@analysis_limits)

      {:ok, source, seed} =
        Crawler.Charset.decode_result(<<"const x = '", 0xE9, "';">>, opts, seed)

      assert seed.retained >= byte_size(source)
      {:ok, converted} = Analysis.analyze(source, opts, seed)
      {:ok, original} = Analysis.occurrences_result(converted, opts)
      {:ok, bound} = Analysis.bind(original, fn _ -> nil end)

      assert {:ok, funding} =
               Funding.validate(c.ledger, %{c.credit | backing: []}, c.lease, self())

      {:ok, plan} =
        plan_metadata(c, "converted.etf", converted, original, bound, nil, %{
          unavailable: 0,
          root: :retained
        })

      assert {:ok, _, _, _} = StagedIO.encode(plan, converted, original, bound, funding)
    end)
  end

  test "complete CSS revision vectors use the existing metadata budget" do
    with_context(fn c ->
      {analysis, original, bound} =
        analyze("<p>vector</p>", "text/html", fn _ -> nil end)

      revisions = for serial <- 1..12, do: {make_ref(), serial}
      assert :erlang.external_size(revisions) > 256

      assert {:ok, plan} =
               plan_metadata(c, "vector.etf", analysis, original, bound, revisions)

      assert plan.css_revision === revisions
      assert {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, c.funding)
      assert {:ok, _} = write(plan, bytes, c.fs)
      assert {:ok, replay} = StagedIO.replay(plan, c.receipt, c.funding)
      assert replay.css_revision === revisions
      assert replay.bound.budget.counts === bound.budget.counts
      assert replay.bound.budget.limit === bound.budget.limit
      assert replay.bound.budget.caps === bound.budget.caps

      too_large = List.duplicate(:binary.copy("x", 1_000_000), 20)

      assert {:error, {:limit, :analysis_bytes}} =
               plan_metadata(c, "large.etf", analysis, original, bound, too_large)

      for invalid <- [self(), fn -> :not_metadata end] do
        assert {:error, :unsupported_metadata} =
                 plan_metadata(c, "invalid.etf", analysis, original, bound, invalid)
      end
    end)
  end

  test "a later capacity exclusion preserves the earlier lexical capsule during replay" do
    with_context(fn c ->
      {analysis, original, _bound} =
        analyze(~s|<a href="/later">later</a>|, "text/html", fn _ -> nil end)

      unavailable = 6_000_000
      assert {:ok, advanced} = Crawler.Analysis.Budget.charge(original.budget, unavailable)
      original = %{original | budget: advanced}
      assert {:ok, bound} = Analysis.bind(original, fn _ -> nil end)
      assert analysis.budget.retained < unavailable

      assert {:ok, funding} =
               Funding.validate(c.ledger, %{c.credit | unavailable: unavailable}, c.lease, self())

      assert {:ok, plan} =
               plan_metadata(c, "later.etf", analysis, original, bound, nil, %{
                 unavailable: unavailable,
                 root: :borrowed
               })

      assert plan.limit === bound.budget.limit
      assert plan.occurrences === bound.budget.counts.occurrences

      assert {:ok, short} =
               Store.reserve_resource(c.opts, :analysis, bound.budget.retained - unavailable - 1)

      try do
        assert {:ok, short_funding} =
                 Store.resource_funding(c.opts, %{
                   c.credit
                   | retained: [short],
                     unavailable: unavailable
                 })

        assert {:error, {:limit, :retained_capacity}} =
                 StagedIO.encode(plan, analysis, original, bound, short_funding)
      after
        Store.release_resource(short)
      end

      assert {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, funding)
      assert {:ok, _} = write(plan, bytes, c.fs)
      assert {:ok, replay} = StagedIO.replay(plan, c.receipt, funding)
      assert replay.bound.budget.retained >= unavailable
      assert replay.bound.budget.counts === bound.budget.counts
      assert replay.bound.budget.peak >= bound.budget.peak
      assert replay.original_budget === original.budget

      assert {:error, :invalid_lineage} =
               plan_metadata(c, "unfunded.etf", analysis, original, bound, nil, %{
                 unavailable: bound.budget.retained + 1,
                 root: :borrowed
               })
    end)
  end

  test "a cached physical source uses the new holder grant, not its ended origin lease" do
    scope = make_ref()

    opts =
      %{
        scope: scope,
        url: "https://example.test/imported.js",
        respect_robots: false,
        javascript_goal: :script
      }
      |> Crawler.Options.assign_defaults()
      |> Store.bind_run()

    caller = self()
    first = make_ref()
    second = make_ref()
    deadline = Crawler.Deadline.after_ms(5000, :attempt)

    try do
      assert :ok =
               Execution.run(opts, fn bound ->
                 {:ok, prepared} = Crawler.Fetcher.Requester.prepare(bound)

                 {:ok, claim, :fetch, admitted} =
                   Store.admit_direct(bound, prepared, deadline, :fetch, nil)

                 try do
                   assert admitted.scheduler_mode == :fetch

                   assert {:ok, resource} =
                            Store.reserve_resource(bound, :response, 4096, Process.whereis(Store))

                   source_revision = make_ref()

                   source =
                     Req.Response.new(status: 200, body: "const x = 1;")
                     |> Req.Response.put_private(:crawler_source_revision, source_revision)
                     |> Req.Response.put_private(
                       :crawler_reuse,
                       %Crawler.HTTP.PreparedRequest.ReuseDisposition{
                         dependency: :initial,
                         disposition: :candidate
                       }
                     )

                   assert Crawler.HTTP.PreparedRequest.reuse_disposition(source).disposition ==
                            :candidate

                   {:ok, retained_bytes} = Crawler.Store.Retained.bytes(source, 4096)

                   {:ok, ancillary_bytes} =
                     Crawler.Store.Retained.bytes(%{source | body: nil}, 4096)

                   copy_bytes = ancillary_bytes + min(byte_size(source.body), 64)

                   assert :ok =
                            Store.publish_source(
                              admitted,
                              resource,
                              source,
                              {retained_bytes, copy_bytes}
                            )

                   assert :sys.get_state(Store).scheduler.representations[
                            admitted.representation_id
                          ].status == :ready

                   send(
                     caller,
                     {first, resource, bound.execution_lease, source_revision, prepared,
                      admitted.representation_id}
                   )

                   :ok
                 after
                   Store.complete_job(claim, Outcome.new(:succeeded), :completion)
                 end
               end)

      assert_receive {^first, source_receipt, old_lease, source_revision, prepared,
                      representation}

      opts = Map.put(opts, :javascript_goal, :module)

      assert :ok =
               Execution.run(opts, fn bound ->
                 assert :sys.get_state(Store).scheduler.representations[representation].status ==
                          :ready

                 assert :sys.get_state(Store).scheduler.initial_sources[
                          {{bound.scope, bound.generation}, prepared.equivalence}
                        ] == representation

                 {:ok, claim, :fetch, admitted} =
                   Store.admit_direct(bound, prepared, deadline, :fetch, nil)

                 try do
                   refute Authority.execution_current?(old_lease)
                   assert admitted.scheduler_mode == :interpret
                   assert {:ok, source} = Store.response_source(admitted)
                   assert source.private.crawler_source_revision == source_revision
                   assert {:ok, overlap} = Store.reserve_resource(bound, :snapshot, 100_000)

                   try do
                     ledger = :sys.get_state(Store).resources
                     record = Resources.receipt(ledger, source_receipt)
                     assert record.lease == old_lease
                     assert record.lease != bound.execution_lease
                     assert record.holders[self()].lease == bound.execution_lease
                     assert record.holders[self()].arena != record.arena

                     credit = %{
                       retained: [],
                       backing: [source_receipt],
                       overlap: overlap,
                       unavailable: 0
                     }

                     assert {:ok, funding} =
                              Funding.validate(ledger, credit, bound.execution_lease, self())

                     assert :ok = StagedIO.authorized(funding, 100_000)
                     send(caller, {second, :callback_ran})
                     :ok
                   after
                     Store.release_resource(overlap)
                     Store.release_resource(source_receipt)
                   end
                 after
                   Store.complete_job(claim, Outcome.new(:succeeded), :completion)
                 end
               end)

      assert_receive {^second, :callback_ran}
    after
      Store.dispose_scope(scope)
    end
  end

  test "fresh replay credit replaces an ended producer without historical grants" do
    with_context(fn c ->
      parent = self()
      marker = make_ref()
      opts = Map.drop(c.opts, [:execution_lease, :crawler_deadline])

      {producer, monitor} =
        spawn_monitor(fn ->
          result =
            Execution.run(opts, fn bound ->
              {:ok, retained} = Store.reserve_resource(bound, :analysis, 3_000_000)
              {:ok, backing} = Store.reserve_resource(bound, :response, 1_000_000)
              {:ok, overlap} = Store.reserve_resource(bound, :snapshot, 2_000_000)

              try do
                credit = %{
                  retained: [retained],
                  backing: [backing],
                  overlap: overlap,
                  unavailable: 0
                }

                {:ok, funding} =
                  Funding.validate(
                    :sys.get_state(Store).resources,
                    credit,
                    bound.execution_lease,
                    self()
                  )

                {analysis, original, collection} =
                  analyze(~s|<a href="/ended">end</a>|, "text/html", fn _ -> nil end)

                {:ok, plan} =
                  plan_metadata(c, "ended.etf", analysis, original, collection, nil)

                {:ok, plan, bytes, _} =
                  StagedIO.encode(plan, analysis, original, collection, funding)

                {:ok, _} = write(plan, bytes, c.fs)

                send(
                  parent,
                  {marker, plan, collection.budget.counts, collection.budget.peak,
                   [retained, backing, overlap]}
                )

                :ok
              after
                for ref <- [retained, backing, overlap], do: Store.release_resource(ref)
              end
            end)

          send(parent, {marker, :execution_result, result})
        end)

      assert_receive {:DOWN, ^monitor, :process, ^producer, reason}, @long
      assert reason == :normal
      assert_received {^marker, :execution_result, :ok}
      assert_received {^marker, plan, counts, peak, historical}
      ledger = :sys.get_state(Store).resources
      for ref <- historical, do: assert(Resources.receipt(ledger, ref) == nil)

      assert {:ok, funding} =
               Funding.validate(
                 ledger,
                 %{retained: [], backing: [], overlap: c.resource, unavailable: 0},
                 c.lease,
                 self()
               )

      assert {:ok, replay} = StagedIO.replay(plan, c.receipt, funding)
      assert replay.bound.budget.counts == counts
      assert replay.bound.budget.peak >= peak
      assert replay.bound.budget.limit == plan.limit
    end)
  end

  test "a replay hashes each file that it reads once" do
    with_context(fn c ->
      {analysis, original, bound} = analyze("<p>x</p>", "text/html", fn _ -> nil end)
      {:ok, plan} = plan_metadata(c, "hashed.etf", analysis, original, bound, nil)
      {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, c.funding)
      {:ok, _ticket} = write(plan, bytes, c.fs)

      for replay <- [&StagedIO.replay/3, &StagedIO.replay_for_render/3] do
        assert hashed(fn -> assert {:ok, _} = replay.(plan, c.receipt, c.funding) end) ==
                 [bytes, "<p>x</p>"]
      end
    end)
  end

  defp hashed(work) do
    observer = self()
    tracer = spawn_link(fn -> collect_hashed(observer, []) end)
    :erlang.trace_pattern({:crypto, :hash, 2}, true, [])
    :erlang.trace(observer, true, [:call, {:tracer, tracer}])
    work.()
    :erlang.trace(observer, false, [:call])
    :erlang.trace_pattern({:crypto, :hash, 2}, false, [])
    delivered = :erlang.trace_delivered(observer)
    assert_receive {:trace_delivered, ^observer, ^delivered}
    send(tracer, :report)
    assert_receive {:hashed, hashed}
    hashed
  end

  defp collect_hashed(observer, hashed) do
    receive do
      {:trace, ^observer, :call, {:crypto, :hash, [:sha256, bytes]}} ->
        collect_hashed(observer, [bytes | hashed])

      :report ->
        send(observer, {:hashed, Enum.reverse(hashed)})
    end
  end

  test "real disk replay preserves immutable capsules, counts and revisions" do
    with_context(fn c ->
      {analysis, original, bound} =
        analyze(~s|<a href="/missing#frag">x</a>|, "text/html", fn _ -> nil end)

      {:ok, plan} = plan_metadata(c, "analysis.etf", analysis, original, bound, :settled_css)

      {:ok, plan, bytes, encoded_budget} =
        StagedIO.encode(plan, analysis, original, bound, c.funding)

      assert encoded_budget.counts == bound.budget.counts
      assert {:ok, _ticket} = write(plan, bytes, c.fs)
      assert {:ok, replay} = StagedIO.replay(plan, c.receipt, c.funding)
      assert :erlang.binary_to_term(bytes).original.occurrences == original.occurrences
      assert replay.bound.occurrences == bound.occurrences
      assert replay.analysis.revision == analysis.revision
      assert replay.css_revision == :settled_css
      assert replay.original_budget == original.budget
      assert replay.bound.budget.counts == bound.budget.counts
      assert replay.bound.budget.limit == 16_000_000

      {:ok, original_bytes} = Plan.measure(Map.delete(original, :budget), plan.read_capacity)
      # What is decoded, without the collection that only discovery reads.
      assert replay.bound.budget.retained == plan.read_capacity - plan.bytes - original_bytes
      assert replay.bound.budget.retained < bound.budget.retained + plan.read_capacity

      assert {:ok, _} = Analysis.continuation_budget(replay.analysis, replay.bound)
      assert replay.bound.budget.peak >= bound.budget.peak
      assert c.funding.overlap_capacity == 18_000_000
      assert c.funding.retained_capacity == 10_000_000
      assert c.funding.backing_capacity == 1_000_000
      assert 29_000_000 <= c.envelope
    end)
  end

  test "1000 references survive same 16 MB pipeline without counter duplication" do
    with_context(fn c ->
      source = Enum.map_join(1..1000, fn n -> ~s|<a href="/page#{n}">link</a>| end)
      {analysis, original, bound} = analyze(source, "text/html", fn _ -> nil end)
      assert length(original.occurrences) == 1000
      {:ok, plan} = plan_metadata(c, "many.etf", analysis, original, bound, nil)
      {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, c.funding)
      {:ok, _} = write(plan, bytes, c.fs)
      assert {:ok, replay} = StagedIO.replay(plan, c.receipt, c.funding)
      assert replay.bound.budget.counts.occurrences == 1000
      assert replay.bound.budget.counts == bound.budget.counts

      assert {:ok, output, stats} =
               Analysis.render_with_stats(replay.analysis, replay.bound, fn ref ->
                 {:online, ref.url}
               end)

      refute output =~ "https://user:secret@example.test/page1000"
      assert output =~ "https://example.test/page1000"
      assert stats.budget.limit == 16_000_000
      assert stats.budget.counts.occurrences == 1000
      assert stats.budget.peak <= 16_000_000
    end)
  end

  test "sharing amplification and expanded metadata use explicit limits" do
    with_context(fn c ->
      {analysis, original, bound} = analyze("<p>x</p>", "text/html", fn _ -> nil end)
      shared = String.duplicate("x", 80_000)
      original = Map.put(original, :shared_fixture, List.duplicate(shared, 220))
      bound = Map.put(bound, :shared_fixture, original.shared_fixture)

      assert {:error, {:limit, :analysis_bytes}} =
               plan_metadata(c, "amplified.etf", analysis, original, bound, nil)

      refute File.exists?(Path.join(c.receipt.stage, "metadata/amplified.etf"))

      {analysis, original, bound} = analyze(~s|<a href="/x">x</a>|, "text/html", fn _ -> nil end)

      {:ok, plan} =
        plan_metadata(c, "small.etf", analysis, original, bound, nil)

      {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, c.funding)
      {:ok, _} = write(plan, bytes, c.fs)

      assert {:ok, narrow} = Store.reserve_resource(c.opts, :snapshot, plan.read_capacity)

      try do
        assert {:ok, funding} =
                 Funding.validate(
                   :sys.get_state(Store).resources,
                   %{c.credit | overlap: narrow},
                   c.lease,
                   self()
                 )

        assert {:error, {:limit, :receipt_capacity}} = StagedIO.replay(plan, c.receipt, funding)
      after
        Store.release_resource(narrow)
      end

      assert {:error, {:limit, :analysis_bytes}} =
               StagedIO.replay(
                 %{plan | limit: plan.read_capacity},
                 c.receipt,
                 c.funding
               )
    end)
  end

  test "a released receipt fences reads and later funding" do
    with_context(fn c ->
      {:ok, plan} = StagedIO.plan_source("one.bin", "one", make_ref(), :borrowed)
      assert {:ok, _ticket} = write(plan, "one", c.fs)
      assert {:ok, "one"} = StagedIO.read(plan, c.receipt, c.funding)
      assert :ok = Store.release_resource(c.resource)
      assert Authority.execution_current?(c.lease, self())
      assert {:error, :stale_resource} = StagedIO.read(plan, c.receipt, c.funding)

      assert {:error, :unfunded} =
               Funding.validate(c.ledger, %{c.credit | overlap: make_ref()}, c.lease, self())
    end)
  end

  test "empty staged sources retain digest, size and existence checks" do
    with_context(fn c ->
      {:ok, plan} = StagedIO.plan_source("empty.source", "", make_ref(), :borrowed)
      assert {:ok, _} = write(plan, "", c.fs)
      assert {:ok, ""} = StagedIO.read(plan, c.receipt, c.funding)

      assert {:error, :digest_mismatch} =
               StagedIO.read(%{plan | digest: :crypto.hash(:sha256, "x")}, c.receipt, c.funding)

      assert {:error, :size_mismatch} =
               StagedIO.read(%{plan | bytes: 1}, c.receipt, c.funding)

      File.rm!(Path.join(c.receipt.stage, "source/empty.source"))
      assert {:error, :enoent} = StagedIO.read(plan, c.receipt, c.funding)
    end)
  end

  test "disk metadata rejects corruption, compression, stale budget and symlink substitution" do
    with_context(fn c ->
      {analysis, original, bound} = analyze("<p>x</p>", "text/html", fn _ -> nil end)

      {:ok, plan} =
        plan_metadata(c, "integrity.etf", analysis, original, bound, nil)

      {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, c.funding)
      {:ok, _} = write(plan, bytes, c.fs)
      path = Path.join(c.receipt.stage, "metadata/integrity.etf")

      assert {:error, :metadata_capsule_mismatch} =
               StagedIO.replay(
                 %{plan | occurrences: plan.occurrences + 1},
                 c.receipt,
                 c.funding
               )

      assert {:error, :metadata_capsule_mismatch} =
               StagedIO.replay(
                 %{plan | css_revision: :superseded},
                 c.receipt,
                 c.funding
               )

      last = :binary.last(bytes)
      File.write!(path, binary_part(bytes, 0, byte_size(bytes) - 1) <> <<Bitwise.bxor(last, 1)>>)
      assert {:error, :digest_mismatch} = StagedIO.replay(plan, c.receipt, c.funding)

      compressed = :erlang.term_to_binary(:erlang.binary_to_term(bytes), [:compressed])
      File.write!(path, compressed)

      compressed_plan = %{
        plan
        | bytes: byte_size(compressed),
          digest: :crypto.hash(:sha256, compressed)
      }

      assert {:error, :compressed_metadata} =
               StagedIO.replay(compressed_plan, c.receipt, c.funding)

      File.rm!(path)
      outside = Path.join(c.root, "unrelated")
      File.write!(outside, bytes)
      File.ln_s!(outside, path)
      assert {:error, :unsafe_path} = StagedIO.replay(plan, c.receipt, c.funding)
      assert File.read!(outside) == bytes
    end)
  end

  test "real cyclic finalization fixes paths before rendering and promotes only complete coverage" do
    with_context(fn c ->
      first = job(c)
      second = job(c)
      pipeline = c.pipeline |> admit(first) |> admit(second)
      first_source = ~s|<a href="/second#section">next</a><a href="/absent">online</a>|
      second_source = ~s|<a href="/first">back</a>|

      pipeline =
        resource(c, pipeline, first, first_source, "text/html", "a", fn ref ->
          if String.starts_with?(ref.value, "/second"), do: second.id, else: nil
        end)

      pipeline =
        resource(c, pipeline, second, second_source, "text/html", "b", fn _ -> first.id end)

      seal = make_ref()
      {:ok, snapshot, manifest} = seal(pipeline.manifest, c.epoch, seal)
      pipeline = %{pipeline | manifest: manifest}
      assert length(StageHelpers.artifacts(snapshot)) == 2
      refute File.exists?(Path.join(c.root, "archive"))

      pipeline =
        Enum.reduce([second.id, first.id], pipeline, fn target, pipeline ->
          {:ok, bytes, _stats} =
            Finalizer.render(snapshot, target, pipeline.staged, c.receipt, c.funding)

          if target == first.id do
            assert bytes =~ "./#{String.duplicate("b", 24)}.html#section"
            assert bytes =~ "https://example.test/absent"
          else
            assert bytes =~ "./#{String.duplicate("a", 24)}.html"
          end

          refute bytes =~ "secret"
          assert String.starts_with?(bytes, <<0xEF, 0xBB, 0xBF>>)
          {:ok, plan} = Finalizer.plan_output(snapshot, target, bytes)
          {pipeline, operation} = stage(c, pipeline, plan, bytes)
          {:ok, manifest} = Manifest.rendered(pipeline.manifest, seal, target, operation)
          %{pipeline | manifest: manifest}
        end)

      limit = @limits.max_manifest_bytes
      assert {:ok, bound} = Finalizer.entry_bytes(Finalizer.entries(), snapshot, limit)
      entries = Finalizer.add_entries(Finalizer.entries(), snapshot)
      assert entries.bytes <= bound

      assert {:error, {:limit, :max_manifest_bytes}} =
               Finalizer.entry_bytes(entries, snapshot, entries.bytes + bound - 1)

      {:ok, plan, bytes} = Finalizer.public_manifest(snapshot.id, entries, c.funding)

      refute bytes =~ "secret"
      {pipeline, manifest_operation} = stage(c, pipeline, plan, bytes)
      assert :ok = Manifest.validate_commit(pipeline.manifest, seal, manifest_operation)
      {:ok, prepared} = FS.prepare(c.fs)
      assert :ok = FS.promote(prepared)
      assert {:ok, ready} = Manifest.ready(pipeline.manifest, seal, manifest_operation)
      assert Manifest.status(ready).state == :ready
      assert {:error, :closed} = FS.promote(prepared)
      assert {:ok, :promoted} = finish(c.fs)
      assert File.exists?(Path.join(c.root, "archive/manifest.json"))
      assert {:error, :destination_exists} = acquire(c.root, "archive")
    end)
  end

  test "a sized render workspace renders the same bytes, and a smaller one fails at its own limit" do
    with_context(fn c ->
      first = job(c)
      second = job(c)
      pipeline = c.pipeline |> admit(first) |> admit(second)
      source = ~s|<a href="/second#section">next</a><a href="/absent">online</a>|

      pipeline =
        resource(c, pipeline, first, source, "text/html", "a", fn ref ->
          if String.starts_with?(ref.value, "/second"), do: second.id, else: nil
        end)

      pipeline =
        resource(c, pipeline, second, ~s|<a href="/first">back</a>|, "text/html", "b", fn _ ->
          first.id
        end)

      {:ok, snapshot, _manifest} = seal(pipeline.manifest, c.epoch, make_ref())
      metadata = pipeline.staged[snapshot.artifacts[first.id].analysis_handle]

      assert {:ok, sized, full} = Finalizer.workspace(metadata, snapshot.edges[first.id])
      assert full == metadata.limit - metadata.unavailable
      assert sized < div(full, 10)

      assert {:ok, expected, full_stats} =
               Finalizer.render(snapshot, first.id, pipeline.staged, c.receipt, c.funding)

      with_overlap(c, sized, metadata.unavailable, fn funding ->
        assert {:ok, ^expected, stats} =
                 Finalizer.render(snapshot, first.id, pipeline.staged, c.receipt, funding)

        assert stats.budget.limit == full_stats.budget.limit
        assert stats.budget.retained == full_stats.budget.retained
      end)

      # Replay fits, but the render does not: it stops at the budget limit
      # that a full workspace would also report.
      with_overlap(c, metadata.read_capacity + 1, metadata.unavailable, fn funding ->
        assert {:error, {:limit, :analysis_bytes}} =
                 Finalizer.render(snapshot, first.id, pipeline.staged, c.receipt, funding)
      end)
    end)
  end

  test "response MIME controls copy paths, copies link to sources and cancelled finalization never promotes" do
    with_context(fn c ->
      target = job(c)
      pipeline = admit(c.pipeline, target)
      bytes = <<1, 2, 3>>
      {:ok, plan} = StagedIO.plan_source("binary.bin", bytes, make_ref(), :borrowed)
      {pipeline, source_operation} = stage(c, pipeline, plan, bytes)

      pipeline =
        response(
          pipeline,
          target,
          source_operation,
          "text/css",
          "https://user:secret@example.test/wrong.jpg"
        )

      pipeline = interpretation(pipeline, target, String.duplicate("c", 24), :copy)
      {:ok, manifest} = Manifest.settle(pipeline.manifest, target.id, Outcome.new(:succeeded))
      {:ok, snapshot, manifest} = seal(manifest, c.epoch, :seal)
      pipeline = %{pipeline | manifest: manifest}
      path = snapshot.artifacts[target.id].path
      assert path =~ ".css"

      assert {:error, :ineligible_target} =
               Finalizer.render(snapshot, target.id, pipeline.staged, c.receipt, c.funding)

      assert {:ok, _ticket} =
               FS.link(c.fs, make_ref(), {:source, "binary.bin"}, {:archive, path}, 3, 5_000)

      assert_receive {:crawler_filesystem_staged, _, _, {:ok, _}}
      linked = Path.join([c.receipt.stage, "archive", path])
      assert File.read!(linked) == bytes

      assert File.stat!(linked).inode ==
               File.stat!(Path.join(c.receipt.stage, "source/binary.bin")).inode

      assert {:error, :unrendered_artifact} =
               Manifest.validate_commit(pipeline.manifest, :seal, make_ref())

      {:ok, prepared} = FS.prepare(c.fs)
      assert :ok = FS.cancel(prepared)
      assert {:error, :closed} = FS.promote(prepared)
      assert {:ok, :aborted} = finish(c.fs)
      refute File.exists?(Path.join(c.root, "archive"))
    end)
  end

  test "one caller-owned physical source token supports separate classic/module analyses" do
    with_context(fn c ->
      first = job(c)
      second = %{job(c) | representation_id: first.representation_id}
      pipeline = c.pipeline |> admit(first) |> admit(second)
      source = ~s|import("./child");|
      source_revision = make_ref()

      {:ok, source_plan} =
        StagedIO.plan_source("shared.source", source, source_revision, :borrowed)

      {pipeline, source_operation} = stage(c, pipeline, source_plan, source)

      pipeline =
        response(
          pipeline,
          first,
          source_operation,
          "text/javascript",
          "https://user:secret@example.test/wrong.css"
        )

      pipeline =
        Enum.reduce([{first, :script, "s"}, {second, :module, "m"}], pipeline, fn {target, goal,
                                                                                   letter},
                                                                                  pipeline ->
          opts =
            Map.merge(@analysis_limits, %{
              url: "https://example.test/script",
              referrer_url: "https://example.test/script",
              content_type: "text/javascript",
              javascript_goal: goal,
              assets: ["js"]
            })

          {:ok, analysis} = Analysis.analyze(source, opts)
          {:ok, original} = Analysis.occurrences_result(analysis, opts)
          {:ok, bound} = Analysis.bind(original, fn _ -> nil end)

          {:ok, plan} =
            StageHelpers.plan_metadata(
              letter <> ".etf",
              source_plan,
              analysis,
              original,
              bound,
              nil,
              %{unavailable: 0, root: :borrowed}
            )

          {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, c.funding)
          {pipeline, metadata_operation} = stage(c, pipeline, plan, bytes)

          pipeline =
            interpretation(
              pipeline,
              target,
              String.duplicate(letter, 24),
              {:rewrite, metadata_operation, bound.occurrences}
            )

          {:ok, manifest} = Manifest.settle(pipeline.manifest, target.id, Outcome.new(:succeeded))
          %{pipeline | manifest: manifest}
        end)

      {:ok, snapshot, manifest} = seal(pipeline.manifest, c.epoch, :seal)
      pipeline = %{pipeline | manifest: manifest}
      assert snapshot.artifacts[first.id].source_revision == source_revision
      assert snapshot.artifacts[second.id].source_revision == source_revision

      refute snapshot.artifacts[first.id].analysis_revision ==
               snapshot.artifacts[second.id].analysis_revision

      assert snapshot.artifacts[first.id].source_handle ==
               snapshot.artifacts[second.id].source_handle

      for target <- [first.id, second.id] do
        assert snapshot.artifacts[target].path =~ ".js"

        assert {:ok, output, _} =
                 Finalizer.render(snapshot, target, pipeline.staged, c.receipt, c.funding)

        assert output =~ "https://example.test/child"
      end

      refute inspect(Finalizer.add_entries(Finalizer.entries(), snapshot)) =~ "secret"
    end)
  end

  test "standalone publication returns a per-file result and cannot intrude on a managed claim" do
    with_context(fn c ->
      assert {:error, :destination_owned} =
               publish_file(c.root, "archive/intrude.css", "x",
                 owner: self(),
                 max_bytes: 1024,
                 max_file_bytes: 512,
                 max_metadata_bytes: 512,
                 max_files: 10,
                 max_entries: 40,
                 max_journal_bytes: 16384
               )

      assert :ok =
               publish_file(c.root, "solo.css", "body {}",
                 owner: self(),
                 max_bytes: 1024,
                 max_file_bytes: 512,
                 max_metadata_bytes: 512,
                 max_files: 10,
                 max_entries: 40,
                 max_journal_bytes: 16384
               )

      assert File.read!(Path.join(c.root, "solo.css")) == "body {}"
      assert Manifest.status(c.pipeline.manifest).state == :admitting
      refute File.exists?(Path.join(c.root, "archive"))
    end)
  end

  defp analyze(source, type, resolver, unavailable \\ 0) do
    opts =
      Map.merge(@analysis_limits, %{
        url: "https://user:secret@example.test/first",
        referrer_url: "https://user:secret@example.test/first",
        content_type: type,
        assets: ["css", "js", "images"],
        css_tokens: %{},
        css_references: %{},
        css_revision: :settled
      })

    {:ok, seed} =
      Crawler.Analysis.Budget.charge(Crawler.Analysis.Budget.new(@analysis_limits), unavailable)

    {:ok, analysis} = Analysis.analyze(source, opts, seed)
    {:ok, original} = Analysis.occurrences_result(analysis, opts)
    {:ok, bound} = Analysis.bind(original, resolver)
    {analysis, original, bound}
  end

  defp resource(c, pipeline, target, source, type, letter, resolver) do
    {:ok, source_plan} = StagedIO.plan_source(letter <> ".source", source, make_ref(), :borrowed)
    {pipeline, source_operation} = stage(c, pipeline, source_plan, source)

    pipeline =
      response(
        pipeline,
        target,
        source_operation,
        type,
        "https://user:secret@example.test/" <> letter
      )

    {analysis, original, bound} = analyze(source, type, resolver)

    {:ok, plan} =
      StageHelpers.plan_metadata(
        letter <> ".etf",
        source_plan,
        analysis,
        original,
        bound,
        :settled,
        %{unavailable: 0, root: :borrowed}
      )

    {:ok, plan, bytes, _} = StagedIO.encode(plan, analysis, original, bound, c.funding)
    {pipeline, metadata_operation} = stage(c, pipeline, plan, bytes)

    pipeline =
      interpretation(
        pipeline,
        target,
        String.duplicate(letter, 24),
        {:rewrite, metadata_operation, bound.occurrences}
      )

    {:ok, manifest} = Manifest.settle(pipeline.manifest, target.id, Outcome.new(:succeeded))
    %{pipeline | manifest: manifest}
  end

  # Stages the analysis root source so replay can re-attach it from disk.
  defp plan_metadata(c, path, analysis, original, bound, css, lineage \\ nil) do
    source = analysis.regions[analysis.root].source
    name = "sources/" <> Base.encode16(:crypto.strong_rand_bytes(9), case: :lower)
    {:ok, source_plan} = StagedIO.plan_source(name, source, make_ref(), :borrowed)
    {:ok, _ticket} = write(source_plan, source, c.fs)
    lineage = lineage || %{unavailable: 0, root: :borrowed}
    StageHelpers.plan_metadata(path, source_plan, analysis, original, bound, css, lineage)
  end

  defp write(plan, bytes, fs) do
    with {:ok, ticket} <- FS.reserve(fs, plan.area, plan.path, plan.bytes),
         :ok <- FS.write(fs, ticket, bytes),
         do: {:ok, ticket}
  end

  defp admit(pipeline, job) do
    {:ok, manifest} =
      Manifest.admit(pipeline.manifest, job.id, job.representation_id, job.interpretation_id)

    %{pipeline | manifest: manifest}
  end

  defp stage(c, pipeline, plan, bytes) do
    operation = make_ref()

    {:ok, manifest} =
      Manifest.reserve(pipeline.manifest, operation, plan.area, plan.path, plan.bytes)

    {:ok, _ticket} = write(plan, bytes, c.fs)
    {:ok, manifest} = Manifest.written(manifest, operation)

    {%{pipeline | manifest: manifest, staged: Map.put(pipeline.staged, operation, plan)},
     operation}
  end

  defp response(pipeline, target, operation, type, url) do
    {:ok, manifest} =
      Manifest.put_response(pipeline.manifest, target.representation_id, %{
        source_handle: operation,
        source_ticket: operation,
        source_revision: pipeline.staged[operation].source_revision,
        content_type: type,
        final_url: url
      })

    %{pipeline | manifest: manifest}
  end

  defp interpretation(pipeline, target, public_id, :copy) do
    response = pipeline.manifest.responses[target.representation_id]

    {:ok, manifest} =
      Manifest.put_interpretation(pipeline.manifest, target.id, %{
        public_id: public_id,
        source_revision: response.source_revision,
        render_mode: :copy
      })

    {:ok, manifest} = put_edges(manifest, target.id, [])
    %{pipeline | manifest: manifest}
  end

  defp interpretation(pipeline, target, public_id, {:rewrite, operation, edges}) do
    metadata = pipeline.staged[operation]

    {:ok, manifest} =
      Manifest.put_interpretation(pipeline.manifest, target.id, %{
        public_id: public_id,
        source_revision: metadata.source_revision,
        render_mode: :rewrite,
        analysis_revision: metadata.analysis_revision,
        analysis_handle: operation
      })

    {:ok, manifest} = put_edges(manifest, target.id, edges)
    %{pipeline | manifest: manifest}
  end

  defp job(c),
    do:
      Job.new(:fetch, c.authority, %{representation_id: make_ref(), interpretation_id: make_ref()})

  defp with_overlap(c, bytes, unavailable, consume) do
    assert {:ok, overlap} = Store.reserve_resource(c.opts, :snapshot, bytes)

    try do
      credit = %{retained: [], backing: [], overlap: overlap, unavailable: unavailable}
      assert {:ok, funding} = Store.resource_funding(c.opts, credit)
      consume.(funding)
    after
      Store.release_resource(overlap)
    end
  end

  defp with_context(callback) do
    caller = self()
    completed = make_ref()
    scope = make_ref()
    opts = Store.bind_run(%{scope: scope, respect_robots: false, attempt_timeout: @long})

    try do
      assert :ok =
               Execution.run(opts, fn bound ->
                 assert Authority.execution_current?(bound.execution_lease, self())
                 assert @analysis_limits.max_total_bytes <= bound.max_analysis_bytes
                 assert {:ok, resource} = Store.reserve_resource(bound, :snapshot, 18_000_000)
                 assert {:ok, retained} = Store.reserve_resource(bound, :analysis, 10_000_000)
                 assert {:ok, backing} = Store.reserve_resource(bound, :response, 1_000_000)

                 credit = %{
                   retained: [retained],
                   backing: [backing],
                   overlap: resource,
                   unavailable: 0
                 }

                 try do
                   ledger = :sys.get_state(Store).resources

                   assert {:ok, funding} =
                            Funding.validate(ledger, credit, bound.execution_lease, self())

                   root =
                     Path.join(
                       Crawler.TestHelpers.physical_tmp(),
                       "crawler-export-test-" <>
                         Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
                     )

                   File.mkdir!(root)

                   try do
                     File.chmod!(root, 0o700)

                     assert {:ok, fs, receipt} =
                              acquire(root, "archive",
                                owner: self(),
                                max_bytes: @limits.max_staged_bytes,
                                max_file_bytes: @limits.max_file_bytes,
                                max_metadata_bytes: @limits.max_staged_metadata_bytes,
                                max_files: @limits.max_files,
                                max_entries: 1000,
                                max_journal_bytes: 1_000_000
                              )

                     try do
                       epoch = make_ref()

                       {:ok, manifest} =
                         Manifest.new(String.duplicate("e", 24), epoch, @limits)

                       callback.(%{
                         root: root,
                         fs: fs,
                         receipt: receipt,
                         funding: funding,
                         ledger: ledger,
                         resource: resource,
                         resources: [retained, backing, resource],
                         credit: credit,
                         opts: bound,
                         lease: bound.execution_lease,
                         envelope: ResourceManager.envelope(bound),
                         epoch: epoch,
                         pipeline: %{manifest: manifest, staged: %{}},
                         authority: {scope, bound.generation, bound[:queue]}
                       })

                       send(caller, {completed, :callback_ran})
                       :ok
                     after
                       abort(fs)
                     end
                   after
                     File.rm_rf!(root)
                   end
                 after
                   for ref <- [retained, backing, resource], do: Store.release_resource(ref)
                 end
               end)

      assert_receive {^completed, :callback_ran}
    after
      Store.dispose_scope(scope)
    end
  end

  defp abort(fs) do
    try do
      FS.abort(fs)
    catch
      :exit, {:normal, _} -> :ok
      :exit, {:noproc, _} -> :ok
    end
  end
end

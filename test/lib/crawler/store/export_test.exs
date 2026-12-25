defmodule Crawler.Store.ExportTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis
  alias Crawler.Export.Manifest
  alias Crawler.Export.Plan
  alias Crawler.Export.StagedIO
  alias Crawler.Job
  alias Crawler.Job.Outcome
  alias Crawler.StageHelpers
  alias Crawler.Store.Export
  alias Crawler.Store.Retained

  @limits %{
    max_targets: 40,
    max_representations: 40,
    max_artifacts: 40,
    max_edges: 200,
    max_manifest_bytes: 4_000_000,
    max_staged_bytes: 16_000_000,
    max_staged_metadata_bytes: 8_000_000,
    max_file_bytes: 4_000_000,
    max_files: 200
  }
  @analysis_limits %{
    max_bytes: 1_000_000,
    max_total_bytes: 8_000_000,
    max_regions: 1000,
    max_depth: 16,
    max_facts: 10_000,
    max_occurrences: 1000,
    max_edits: 1000,
    max_output_bytes: 1_000_000
  }

  setup do
    scope = make_ref()
    generation = {make_ref(), scope, make_ref()}
    authority = {scope, generation, self()}
    epoch = make_ref()
    {:ok, state} = Export.new(String.duplicate("e", 24), {scope, generation}, epoch, @limits)

    %{
      state: state,
      epoch: epoch,
      authority: authority,
      finalizer: Job.new(:finalize, authority, %{})
    }
  end

  test "canonical admission replays without copying Jobs or their private opts", c do
    job = job(c, opts: %{private_payload: String.duplicate("secret", 100)})
    assert {:ok, state} = Export.admit(c.state, c.epoch, job)
    assert {:existing, ^state} = Export.admit(state, c.epoch, job)
    assert Map.keys(state.targets) == [job.id]
    assert state.unsettled == 1
    refute inspect(state.targets) =~ "secret"

    assert {:error, :target_identity_changed} =
             Export.admit(state, c.epoch, %{job | interpretation_id: make_ref()})

    assert {:error, :stale_epoch} = Export.admit(state, make_ref(), job)
  end

  test "helper metadata is a reserved subset of the existing aggregate cap", c do
    assert c.state.charged_bytes > 0
    assert c.state.descriptor_bytes == c.state.charged_bytes
    job = job(c)
    {:ok, wide} = Export.admit(c.state, c.epoch, job)
    used = wide.descriptor_bytes + wide.manifest.metadata_bytes
    limits = %{@limits | max_manifest_bytes: used - 1}

    {:ok, small} = Export.new(c.state.manifest.id, c.state.run, c.epoch, limits)
    assert {:error, {:limit, :max_manifest_bytes}} = Export.admit(small, c.epoch, job)
    assert small.targets == %{}
    assert small.manifest.targets == %{}
    assert small.dirty_count == 0
  end

  test "IO descriptors consume the same remaining cap without losing helper debit", c do
    {:ok, plan} = StagedIO.plan_source("one.bin", "one", make_ref(), :borrowed)
    operation = make_ref()
    {:ok, state} = Export.reserve(c.state, c.epoch, operation, plan)
    assert state.charged_bytes == c.state.charged_bytes
    assert state.descriptor_bytes > state.charged_bytes
    assert {:error, :operation_exists} = Export.reserve(state, c.epoch, operation, plan)
    assert {:error, :stale_epoch} = Export.reserve(c.state, make_ref(), make_ref(), plan)
    assert {:ok, written} = Export.written(state, operation)
    assert {:existing, ^written} = Export.written(written, operation)
    assert {:error, :stale_write} = Export.written(written, make_ref())

    used = state.descriptor_bytes + state.manifest.metadata_bytes
    limits = %{@limits | max_manifest_bytes: used - 1}
    {:ok, tiny} = Export.new(state.manifest.id, state.run, c.epoch, limits)

    assert {:error, {:limit, :max_manifest_bytes}} =
             Export.reserve(tiny, c.epoch, operation, plan)
  end

  test "released staged writes refund their descriptor and Manifest charges", c do
    {:ok, plan} = StagedIO.plan_source("one.bin", "one", make_ref(), :borrowed)
    {state, operation, _ack} = stage(c.state, plan)
    assert state.manifest.files == 1
    assert {:ok, ^plan, released} = Export.release(state, operation)
    assert released.descriptor_bytes == c.state.descriptor_bytes
    assert released.manifest.metadata_bytes == c.state.manifest.metadata_bytes
    assert released.manifest.files == 0
    assert released.manifest.bytes == 0
    assert {:error, :unstaged_write} = Export.release(released, operation)
  end

  test "candidate replay is exact and physical or lexical revision cannot change", c do
    {state, target, descriptor, _bound, _ack} = copy_target(c, c.state, 1)
    assert {:existing, 1, ^state} = Export.candidate(state, target, 1, descriptor, %{})
    assert {:superseded, ^state} = Export.candidate(state, target, 0, descriptor, %{})

    assert {:error, :source_revision_mismatch} =
             Export.candidate(state, target, 1, %{descriptor | source_revision: make_ref()}, %{})

    assert {:error, :copy_has_analysis} =
             Export.candidate(
               state,
               target,
               1,
               %{descriptor | analysis_revision: <<0::256>>},
               %{}
             )

    assert {:error, :lexical_revision_changed} =
             Export.candidate(state, target, 1, %{descriptor | public_id: public_id(2)}, %{})

    assert {:error, :invalid_descriptor} =
             Export.candidate(state, target, 1, Map.put(descriptor, :payload, "body"), %{})

    assert state.targets[target].version == 1
  end

  test "oversize membership metadata rejects before indexed state growth", c do
    {state, target, descriptor, _bound, _ack} = copy_target(c, c.state, 1)
    memberships = Map.new(1..20_000, fn serial -> {make_ref(), group_version(serial)} end)

    assert {:error, {:limit, :max_manifest_bytes}} =
             Export.candidate(state, target, 1, descriptor, memberships)

    assert state.groups == %{}
    assert state.targets[target].memberships == %{}
    assert state.targets[target].version == 1
    assert state.descriptor_bytes >= state.charged_bytes
  end

  test "candidate source must match its canonical target response before helper growth", c do
    left = job(c)
    right = job(c)
    {:ok, state} = Export.admit(c.state, c.epoch, left)
    {:ok, state} = Export.admit(state, c.epoch, right)
    left_revision = make_ref()
    right_revision = make_ref()

    {:ok, left_plan} =
      StagedIO.plan_source("source/left.bin", "left physical source", left_revision, :borrowed)

    {:ok, right_plan} =
      StagedIO.plan_source("source/right.bin", "right physical source", right_revision, :borrowed)

    {state, left_operation, _ack} = stage(state, left_plan)
    {state, right_operation, _ack} = stage(state, right_plan)

    descriptor = %{
      source_operation: right_operation,
      lexical_operation: nil,
      source_revision: right_revision,
      analysis_revision: nil,
      public_id: public_id(1),
      render_mode: :copy
    }

    own_descriptor = %{
      descriptor
      | source_operation: left_operation,
        source_revision: left_revision
    }

    without_responses = state

    assert {:error, :missing_target_response} =
             Export.candidate(state, left.id, 0, own_descriptor, %{})

    assert state === without_responses
    assert state.targets[left.id].version == 0
    assert state.targets[left.id].descriptor == nil
    state = response(state, left.id, left_operation, "application/octet-stream")
    state = response(state, right.id, right_operation, "application/octet-stream")

    group = make_ref()
    memberships = %{group => group_version(1)}
    original = state

    assert {:error, :target_source_mismatch} =
             Export.candidate(state, left.id, 0, descriptor, memberships)

    assert state === original
    assert state.targets[left.id].version == 0
    assert state.targets[left.id].descriptor == nil
    assert state.targets[right.id].version == 0
    assert state.dirty === original.dirty
    assert state.dirty_count == 2
    assert state.groups == %{}
    assert state.charged_bytes == original.charged_bytes
    assert state.descriptor_bytes == original.descriptor_bytes

    assert {:ok, 1, accepted} = Export.candidate(state, left.id, 0, own_descriptor, memberships)
    assert accepted.targets[left.id].descriptor === own_descriptor
    assert Map.keys(accepted.groups) == [group]
    assert accepted.dirty_count == 2

    assert {:ok, 1, accepted} =
             Export.candidate(accepted, right.id, 0, %{descriptor | public_id: public_id(2)}, %{})

    assert accepted.targets[right.id].descriptor.source_operation == right_operation
  end

  test "discovery rejects payload-shaped operation handles before staged lookup", c do
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1)
    original = state

    for operation <- [nil, {:payload, %{body: "unowned bytes"}}] do
      assert {:error, :invalid_bound} =
               discovered(state, target, 1, %{}, %{bound | operation: operation}, %{})

      assert state === original
      assert state.targets[target].bound == nil
      assert state.dirty_count == 1
    end

    assert {:ok, discovered, _released} = discovered(state, target, 1, %{}, bound, %{})
    assert discovered.targets[target].bound === bound
    assert discovered.dirty_count == 0
  end

  test "wide nested tuple handles reject aggregate growth under the same tight cap", c do
    group = {:owner_group, List.to_tuple(Enum.map(1..128, &{make_ref(), &1}))}
    {:ok, handle_cost} = Plan.measure(group, @limits.max_manifest_bytes)
    cap = max(c.state.charged_bytes + 1024, handle_cost + 1024)
    limits = %{@limits | max_manifest_bytes: cap}

    {:ok, state} = Export.new(c.state.manifest.id, c.state.run, c.epoch, limits)
    assert cap - state.descriptor_bytes < 8 * handle_cost
    original = state

    assert {:error, {:limit, :max_manifest_bytes}} =
             Export.invalidate(state, group, group_version(1))

    assert state === original
    assert state.groups == %{}
    assert state.pending_fanouts == 0
    assert state.fanouts.members == %{}
    assert state.charged_bytes == original.charged_bytes
    assert state.descriptor_bytes == original.descriptor_bytes
  end

  test "exact group versions reject lower serial and equal-serial token conflicts", c do
    group = make_ref()
    version = group_version(3)
    {state, target, descriptor, bound, _ack} = copy_target(c, c.state, 1, %{group => version})
    {:ok, state, _released} = discovered(state, target, 1, %{group => version}, bound, %{})
    assert {:existing, ^state} = Export.invalidate(state, group, version)
    assert {:stale, ^state} = Export.invalidate(state, group, group_version(2))

    assert {:error, :group_version_conflict} =
             Export.invalidate(state, group, group_version(3))

    assert {:error, :stale_group_version} =
             Export.candidate(state, target, 1, descriptor, %{group => group_version(2)})

    assert {:error, :invalid_group_version} =
             Export.invalidate(state, group, %{serial: -1, revision: make_ref()})
  end

  test "fanout visits and dispatches share the batch bound and cannot close mid-cursor", c do
    group = make_ref()
    version = group_version(1)
    {state, targets} = clean_copies(c, 5, %{group => version})
    {:ok, state} = Export.invalidate(state, group, group_version(2))
    assert state.pending_fanouts == 1
    assert state.dirty_count == 0
    assert {:busy, ^state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    {:ok, [], 1, next} = Export.refresh_batch(state, 1)
    assert next.pending_fanouts == 1
    assert next.dirty_count == 1
    {next, dispatched, visits} = drain_refresh(next, 1)
    assert MapSet.new(dispatched) == MapSet.new(targets)
    assert Enum.all?(visits, &(&1 <= 1))
    assert next.pending_fanouts == 0
    assert next.dirty_count == 5
    assert {:waiting, ^next} = Export.refresh_batch(next, 1)
  end

  test "coalesced fanout retains one obligation and includes new members after its high water",
       c do
    group = make_ref()
    version = group_version(1)
    {state, [old_target]} = clean_copies(c, 1, %{group => version})
    newest = group_version(4)
    {:ok, state} = Export.invalidate(state, group, group_version(2))
    {:ok, state} = Export.invalidate(state, group, group_version(3))
    {:ok, state} = Export.invalidate(state, group, newest)
    assert state.pending_fanouts == 1

    {state, new_target, _descriptor, _bound, _ack} =
      copy_target(c, state, 2, %{group => newest})

    {state, dispatched, visits} = drain_refresh(state, 2)
    assert old_target in dispatched
    assert new_target in dispatched
    assert Enum.all?(visits, &(&1 <= 2))
    assert state.pending_fanouts == 0
    assert state.groups[group].version == newest
    assert state.groups[group].cursor == nil
    refute Map.has_key?(state.groups[group], :iterator)
  end

  test "each thing that a refresh can do leaves fewer steps, and none at the end", c do
    group = make_ref()
    {state, targets} = clean_copies(c, 5, %{group => group_version(1)})
    assert %{left: 0, rows: 0, arrivals: arrivals} = Export.unfinished(state)
    {:ok, state} = Export.invalidate(state, group, group_version(2))
    {:ok, [], 2, state} = Export.refresh_batch(state, 2)

    # The visit of all members starts again when it has ended.
    newest = group_version(3)
    {:ok, state} = Export.invalidate(state, group, newest)
    state = visit_all(state, Export.unfinished(state).left)
    assert %{left: 10, rows: 5} = Export.unfinished(state)

    state =
      for target <- targets, reduce: state do
        state ->
          %{left: left} = Export.unfinished(state)
          %{descriptor: descriptor, bound: bound, version: version} = state.targets[target]
          memberships = %{group => newest}
          owner = {make_ref(), make_ref()}

          {:ok, next, state} =
            Export.candidate(state, target, version, descriptor, memberships, owner)

          assert Export.unfinished(state).left == left - 1

          {:ok, state, _released} =
            discovered(state, target, next, memberships, bound, %{})

          assert Export.unfinished(state).left == left - 2
          state
      end

    assert %{left: 0, rows: 0, groups: [], arrivals: ^arrivals} = Export.unfinished(state)
  end

  test "what a job brings counts as an arrival, and what a refresh does does not", c do
    {state, target, descriptor, _bound, _ack} = copy_target(c, c.state, 1)
    assert %{arrivals: 2} = Export.unfinished(state)
    owner = {make_ref(), make_ref()}
    memberships = %{make_ref() => group_version(1)}
    {:ok, 2, refreshed} = Export.candidate(state, target, 1, descriptor, memberships, owner)
    assert %{arrivals: 2} = Export.unfinished(refreshed)
    {:ok, 2, staged} = Export.candidate(state, target, 1, descriptor, memberships)
    assert %{arrivals: 3} = Export.unfinished(staged)
  end

  test "a refresh advances by fewer steps, by rows of jobs, or by a bounded count of versions" do
    work = %{arrivals: 3, left: 10, rows: 4}
    versions = %{epoch: 7, commits: 5}
    first = Export.advanced(nil, work, versions)
    assert first
    refute Export.advanced(first, work, versions)
    refute Export.advanced(first, %{work | left: 11, rows: 5}, versions)
    assert %{left: 9} = Export.advanced(first, %{work | left: 9}, versions)
    assert %{left: 20} = Export.advanced(first, %{work | left: 20, arrivals: 4}, versions)

    for {commits, allowed} <- [{0, 2}, {1, 4}] do
      rounds =
        Stream.unfold({first, versions}, fn {last, versions} ->
          versions = %{epoch: versions.epoch + 1, commits: versions.commits + commits}
          next = Export.advanced(last, %{work | left: 30}, versions)
          next && {next, {next, versions}}
        end)

      rounds = Enum.take(rounds, 10)
      assert length(rounds) == allowed
      assert Enum.all?(rounds, &(&1.least == 10))

      # To do the steps that a version added is an advance, but starts no count again.
      assert last = Export.advanced(List.last(rounds), %{work | left: 20}, versions)
      refute Export.advanced(last, %{work | left: 20}, versions)
      newer = %{epoch: 100, commits: last.commits + commits}
      refute Export.advanced(last, %{work | left: 30}, newer)
    end
  end

  # Takes one step of the fanout at a time, until only rows are left.
  defp visit_all(state, left) do
    {:ok, ids, 1, next} = Export.refresh_batch(state, 1)
    assert ids == []
    %{left: after_visit} = Export.unfinished(next)
    assert after_visit < left
    if next.pending_fanouts == 0, do: next, else: visit_all(next, after_visit)
  end

  test "membership removal does not leave stale indexed targets", c do
    group = make_ref()
    version = group_version(1)
    {state, target, descriptor, bound, _ack} = copy_target(c, c.state, 1, %{group => version})
    {:ok, state, _released} = discovered(state, target, 1, %{group => version}, bound, %{})
    {:ok, 2, state} = Export.candidate(state, target, 1, descriptor, %{})
    {:ok, state, _released} = discovered(state, target, 2, %{}, bound, %{})
    assert :gb_trees.is_empty(state.groups[group].members)
    {:ok, state} = Export.invalidate(state, group, group_version(2))
    {state, dispatched, _visits} = drain_refresh(state, 1)
    assert dispatched == []
    assert state.dirty_count == 0
    assert {:done, ^state} = Export.refresh_batch(state, 1)
  end

  test "a current discovery is not dirtied again by a late fanout cursor visit", c do
    group = make_ref()
    first = group_version(1)
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1, %{group => first})
    {:ok, state, _released} = discovered(state, target, 1, %{group => first}, bound, %{})
    newest = group_version(2)
    {:ok, state} = Export.invalidate(state, group, newest)
    {:ok, state, _released} = discovered(state, target, 1, %{group => newest}, bound, %{})
    {state, dispatched, _visits} = drain_refresh(state, 1)
    assert dispatched == []
    assert state.dirty_count == 0
    assert {:done, ^state} = Export.refresh_batch(state, 1)
  end

  test "a missing provisional candidate cannot starve a ready target", c do
    pending = job(c)
    {:ok, state} = Export.admit(c.state, c.epoch, pending)
    {state, ready, _descriptor, _bound, _ack} = copy_target(c, state, 1)
    {state, dispatched, visits} = drain_refresh(state, 1)
    assert dispatched == [ready]
    assert Enum.all?(visits, &(&1 <= 1))
    assert state.targets[pending.id].descriptor == nil
    assert state.dirty_count == 2
    assert {:waiting, ^state} = Export.refresh_batch(state, 1)
    assert {:busy, ^state} = Export.close(state, c.epoch, proof(state), c.finalizer)
  end

  test "CSS group and owner epoch accept bounded opaque owner tokens", c do
    group = "https://example.test/styles/main.css"
    version = %{serial: 7, revision: {make_ref(), 42}}
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1, %{group => version})
    {:ok, state, _released} = discovered(state, target, 1, %{group => version}, bound, %{})
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    owner_epoch = {make_ref(), :css_commit_epoch, 150}
    proof = %{proof(state) | owner_css_epoch: owner_epoch}
    {:ok, _token, state} = Export.close(state, c.epoch, proof, c.finalizer)
    assert state.close_proof.owner_css_epoch === owner_epoch
    assert state.groups[group].version === version
  end

  test "stale discovery requeues in-flight work and exact group keys are required", c do
    group = make_ref()
    version = group_version(1)
    {state, target, descriptor, bound, _ack} = copy_target(c, c.state, 1, %{group => version})
    {:ok, [^target], 1, state} = Export.refresh_batch(state, 1)
    assert {:waiting, ^state} = Export.refresh_batch(state, 1)
    assert {:superseded, state} = discovered(state, target, 1, %{}, bound, %{})
    {:ok, [^target], 1, state} = Export.refresh_batch(state, 1)

    assert {:superseded, state} =
             discovered(
               state,
               target,
               1,
               %{group => version, make_ref() => version},
               bound,
               []
             )

    {:ok, 2, state} = Export.candidate(state, target, 1, descriptor, %{})
    assert {:superseded, state} = discovered(state, target, 1, %{}, bound, %{})
    assert state.dirty_count == 1
    {:ok, [^target], 1, state} = Export.refresh_batch(state, 1)
    assert {:ok, clean, _released} = discovered(state, target, 2, %{}, bound, %{})
    assert {:existing, ^clean} = discovered(clean, target, 2, %{}, bound, %{})
    assert {:done, ^clean} = Export.refresh_batch(clean, 1)
  end

  test "initial discovery is skipped and successful settlement re-enrolls its dirty row", c do
    {state, target, _descriptor, _bound, _ack} = copy_target(c, c.state, 1, %{})
    assert {:ok, [], 1, state} = Export.refresh_batch(state, 1, fn _ -> false end)
    assert state.targets[target].dirty?
    refute state.targets[target].refreshing?
    assert {:waiting, ^state} = Export.refresh_batch(state, 1)
    assert {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    assert {:ok, [^target], 1, _state} = Export.refresh_batch(state, 1)
  end

  test "an abandoned refresh requeues only its exact owner and version", c do
    {state, target, _descriptor, _bound, _ack} = copy_target(c, c.state, 1, %{})
    owner = {make_ref(), make_ref()}
    other = {make_ref(), make_ref()}
    assert {:ok, [^target], 1, state} = Export.refresh_batch(state, 1, fn _ -> true end, owner)
    assert {:ok, ^state} = Export.release_refresh(state, other, [{target, 1}])
    assert {:ok, ^state} = Export.release_refresh(state, owner, [{target, 0}])
    assert {:ok, state} = Export.release_refresh(state, owner, [{target, 1}])
    assert {:ok, [^target], 1, next} = Export.refresh_batch(state, 1, fn _ -> true end, other)
    assert {:ok, ^next} = Export.release_refresh(next, owner, [{target, 1}])
    assert next.targets[target].refresh_owner === other
  end

  test "clean refresh release is inert and new group invalidation revokes an old selection", c do
    group = make_ref()
    first = group_version(1)
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1, %{group => first})
    owner = {make_ref(), make_ref()}
    assert {:ok, [^target], 1, state} = Export.refresh_batch(state, 1, fn _ -> true end, owner)

    assert {:ok, state, _released} =
             discovered(state, target, 1, %{group => first}, bound, %{})

    assert {:ok, ^state} = Export.release_refresh(state, owner, [{target, 1}])
    assert {:ok, state} = Export.invalidate(state, group, group_version(2))
    assert {:ok, [^target], _visits, state} = drain_owned(state, owner)
    other = {make_ref(), make_ref()}
    assert {:ok, state} = Export.release_refresh(state, owner, [{target, 1}])
    assert {:ok, [^target], 1, state} = Export.refresh_batch(state, 1, fn _ -> true end, other)
    assert {:ok, ^state} = Export.release_refresh(state, owner, [{target, 1}])
  end

  # A job has its outcome before the export settles it, so a refresh can have its row.
  test "a settlement does not hand out a row that a refresh has", c do
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1, %{})
    owner = {make_ref(), make_ref()}
    assert {:ok, [^target], 1, state} = Export.refresh_batch(state, 1, fn _ -> true end, owner)
    assert {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    assert {:waiting, ^state} = Export.refresh_batch(state, 1, fn _ -> true end, {1, 2})
    assert %{refreshing?: true, refresh_owner: ^owner, dirty?: true} = state.targets[target]

    # The refresh that has it gives it back, or finds it.
    assert {:ok, back} = Export.release_refresh(state, owner, [{target, 1}])
    assert {:ok, [^target], 1, _state} = Export.refresh_batch(back, 1)
    assert {:ok, clean, _released} = discovered(state, target, 1, %{}, bound, %{})
    assert {:done, ^clean} = Export.refresh_batch(clean, 1)
  end

  # A bound version is staged under its number, which the first refresh can be writing.
  test "a refresh that a new group version takes over has a version of its own", c do
    group = make_ref()
    first = group_version(1)
    {state, target, descriptor, _bound, _ack} = copy_target(c, c.state, 1, %{group => first})
    [one, two] = for _ <- 1..2, do: {make_ref(), make_ref()}
    assert {:ok, [^target], 1, state} = Export.refresh_batch(state, 1, fn _ -> true end, one)

    assert {:existing, 1, state} =
             Export.candidate(state, target, 1, descriptor, %{group => first}, one)

    newest = group_version(2)
    assert {:ok, state} = Export.invalidate(state, group, newest)
    assert {:ok, [^target], _visits, state} = drain_owned(state, two)
    assert %{version: 2, refresh_owner: ^two, refreshing?: true} = state.targets[target]

    assert {:ok, version, _state} =
             Export.candidate(state, target, 2, descriptor, %{group => newest}, two)
             |> then(fn {_status, version, state} -> {:ok, version, state} end)

    assert version >= 2

    assert {:superseded, ^state} =
             Export.candidate(state, target, 1, descriptor, %{group => newest}, one)

    assert {:ok, ^state} = Export.release_refresh(state, one, [{target, 1}])
    assert state.dirty_count == 1
  end

  defp drain_owned(state, owner), do: Export.refresh_batch(state, 16, fn _ -> true end, owner)

  test "failed targets stop refresh and are omitted from bounded preparation", c do
    {state, target, _descriptor, _bound, _ack} = copy_target(c, c.state, 1)
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:failed, :network))
    assert state.dirty_count == 0
    assert state.unsettled == 0
    assert state.unprepared == 0
    assert {:error, :inactive_target} = discovered(state, target, 1, %{}, %{}, %{})
    {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    assert {:done, state} = Export.prepare(state, token, nil, 1)
    assert {:ok, snapshot, _state} = seal(state, token)
    assert snapshot.artifacts == %{}
  end

  test "duplicate canonical terminal settlement preserves counts and metadata debit", c do
    {state, target, _descriptor, _bound, _ack} = copy_target(c, c.state, 1)
    outcome = Outcome.new(:failed, :network)
    {:ok, state} = Export.settle(state, c.epoch, target, outcome)
    assert {:existing, ^state} = Export.settle(state, c.epoch, target, outcome)

    assert {:error, :outcome_exists} =
             Export.settle(state, c.epoch, target, Outcome.new(:succeeded))

    assert state.unsettled == 0
    assert state.unprepared == 0
    assert state.dirty_count == 0
  end

  test "owner terminal projection is monotonic and keeps helper debit", c do
    {:ok, token, state} = Export.close(c.state, c.epoch, proof(c.state), c.finalizer)
    {:ok, _snapshot, state} = seal(state, token)
    debit = state.charged_bytes
    {:ok, ended} = Export.terminate(state, Outcome.new(:cancelled, :owner_revoked))
    assert ended.manifest.state == :cancelled
    assert ended.charged_bytes >= debit
    assert ended.descriptor_bytes >= ended.charged_bytes
    assert {:error, :closed_export} = Export.admit(ended, c.epoch, job(c))
    assert {:error, :closed_export} = Export.terminate(ended, Outcome.new(:failed, :later))
  end

  test "owner rendering and readiness projections preserve sealed target bindings", c do
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1)
    {:ok, state, []} = discovered(state, target, 1, %{}, bound, %{})
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    {:done, state} = Export.prepare(state, token, nil, 16)
    {:ok, snapshot, state} = seal(state, token)
    edges = state.manifest.edges
    interpretations = state.manifest.interpretations

    {:ok, output_plan} =
      StagedIO.plan_bytes(:archive, snapshot.artifacts[target].path, <<0, 255, 1>>)

    {state, output_operation, _ack} = stage(state, output_plan, target)

    assert {:ok, state} =
             Export.rendered(state, c.epoch, snapshot.seal_token, target, output_operation)

    assert state.manifest.rendered[target] == output_operation
    {:ok, public_plan} = StagedIO.plan_bytes(:archive, "manifest.json", "{}")
    {state, manifest_operation, _ack} = stage(state, public_plan)

    assert :ok =
             Export.validate_commit(
               state,
               c.epoch,
               snapshot.seal_token,
               c.finalizer.id,
               manifest_operation
             )

    assert {:ok, state} = Export.promoted(state, manifest_operation, Outcome.new(:succeeded))
    assert state.manifest.state == :ready
    assert state.manifest.edges === edges
    assert state.manifest.interpretations === interpretations
    assert state.finalizer.id == c.finalizer.id

    assert {:error, :closed_finalizer} =
             Export.promoted(state, manifest_operation, Outcome.new(:succeeded))
  end

  test "close needs settled clean targets, explicit owner proof and the same epoch", c do
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1)
    assert {:busy, ^state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    {:ok, state, _released} = discovered(state, target, 1, %{}, bound, %{})
    assert {:busy, ^state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))

    assert {:error, :invalid_close_proof} =
             Export.close(state, c.epoch, %{proof(state) | quiescent?: false}, c.finalizer)

    assert {:error, :stale_mutation_version} =
             Export.close(
               state,
               c.epoch,
               %{proof(state) | expected_mutation_version: -1},
               c.finalizer
             )

    assert {:error, :stale_epoch} = Export.close(state, make_ref(), proof(state), c.finalizer)
    assert {:error, :invalid_finalizer} = Export.close(state, c.epoch, proof(state), job(c))
  end

  test "close pins owner CSS epoch independently and projects one canonical finalizer", c do
    css_epoch = make_ref()
    finalizer = %{c.finalizer | opts: %{payload: "private"}, prepared_request: %{body: "secret"}}
    proof = %{proof(c.state) | owner_css_epoch: css_epoch}
    {:ok, token, state} = Export.close(c.state, c.epoch, proof, finalizer)
    assert state.phase == :preparing
    assert state.manifest.state == :admitting
    assert state.close_proof.owner_css_epoch === css_epoch
    assert state.close_proof.mutation_version == c.state.mutation_version
    refute state.close_proof.owner_css_epoch === state.close_proof.mutation_version
    assert state.finalizer.id == finalizer.id
    assert state.finalizer.opts == %{}
    assert state.finalizer.prepared_request == nil
    assert {:error, :closed_export} = Export.close(state, c.epoch, proof, c.finalizer)
    assert {:error, :closed_export} = Export.admit(state, c.epoch, job(c))
    assert {:error, :closed_export} = Export.invalidate(state, make_ref(), group_version(1))
    assert {:ok, _snapshot, sealed} = seal(state, token)
    assert sealed.finalizer.id == finalizer.id
    assert sealed.manifest.seal_token == proof.seal_token
    assert {:error, :stale_close} = seal(sealed, token)
  end

  test "preparing registers recorded discoveries and closes admission and discovery", c do
    {state, target, descriptor, bound, _ack} = copy_target(c, c.state, 1)
    {:ok, state, []} = discovered(state, target, 1, %{}, bound, %{})
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    assert {:error, :pending_preparation} = seal(state, token)
    assert {:error, :closed_export} = Export.candidate(state, target, 1, descriptor, %{})
    assert {:error, :closed_export} = discovered(state, target, 1, %{}, bound, %{})

    assert {:error, :closed_export} =
             Export.settle(state, c.epoch, target, Outcome.new(:succeeded))

    assert {:error, :stale_close} = Export.prepare(state, make_ref(), nil, 16)
    assert {:done, state} = Export.prepare(state, token, nil, 16)
    assert state.unprepared == 0
    refute Map.has_key?(state.targets, target)
    assert {:done, ^state} = Export.prepare(state, token, nil, 16)
    assert {:ok, snapshot, _sealed} = seal(state, token)
    assert snapshot.artifacts[target].render_mode == :copy
    assert snapshot.edges[target] == %{}
  end

  test "a rewrite discovery records only edges that match its revision-bound digest", c do
    {state, target, descriptor, bound, edges, _plan} = rewrite_target(c, c.state, 1, nil)

    assert {:error, :changed_occurrence_collection} =
             discovered(state, target, 1, %{}, bound, %{})

    assert {:error, :changed_occurrence_collection} =
             discovered(state, target, 1, %{}, bound, Map.put(edges, {nil, "x"}, 1))

    {:ok, state, []} = discovered(state, target, 1, %{}, bound, edges)
    assert state.targets[target].edges == %{{nil, "https://example.test/child"} => 0}
    assert state.targets[target].edges === edges
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    assert state.manifest.interpretations == %{}
    assert {:done, state} = Export.prepare(state, token, nil, 16)

    assert state.manifest.interpretations[target].analysis_revision ==
             descriptor.analysis_revision

    assert state.manifest.interpretations[target].analysis_handle == bound.operation
    assert {:ok, _snapshot, _sealed} = seal(state, token)
  end

  test "a replaced bound version releases its staged metadata but keeps the lexical one", c do
    {state, target, descriptor, bound, edges, plan} = rewrite_target(c, c.state, 1, nil)
    {:ok, state, []} = discovered(state, target, 1, %{}, bound, edges)

    replace = fn state, path ->
      {state, operation, _ack} = stage(state, %{plan | path: path})

      {:ok, state, released} =
        discovered(state, target, 1, %{}, %{bound | operation: operation}, edges)

      {state, operation, released}
    end

    {state, second, released} = replace.(state, "metadata/second.bin")
    assert released == []
    assert descriptor.lexical_operation == bound.operation
    assert Map.has_key?(state.staged, bound.operation)
    before = state.descriptor_bytes

    {state, third, released} = replace.(state, "metadata/third.bin")
    assert [%{path: "metadata/second.bin"}] = released
    refute Map.has_key?(state.staged, second)
    assert Map.has_key?(state.staged, third)
    assert Map.has_key?(state.staged, bound.operation)
    assert state.descriptor_bytes < before + 4096
  end

  test "cycle bindings use exact canonical targets and fixed eligible paths at seal", c do
    left = job(c)
    right = job(c)
    {:ok, state} = Export.admit(c.state, c.epoch, left)
    {:ok, state} = Export.admit(state, c.epoch, right)

    {state, left_id, _, left_bound, left_edges, _left_plan} =
      rewrite_target(c, state, 1, right.id, left)

    {state, right_id, _, right_bound, right_edges, _right_plan} =
      rewrite_target(c, state, 2, left.id, right)

    {:ok, state, _released} = discovered(state, left_id, 1, %{}, left_bound, left_edges)
    {:ok, state, _released} = discovered(state, right_id, 1, %{}, right_bound, right_edges)
    {:ok, state} = Export.settle(state, c.epoch, left_id, Outcome.new(:succeeded))
    {:ok, state} = Export.settle(state, c.epoch, right_id, Outcome.new(:succeeded))
    {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    {:more, cursor, state} = Export.prepare(state, token, nil, 1)
    assert Map.has_key?(state.manifest.interpretations, left_id)
    refute Map.has_key?(state.manifest.interpretations, right_id)
    {:done, state} = Export.prepare(state, token, cursor, 1)
    assert Map.has_key?(state.manifest.interpretations, right_id)
    assert {:done, ^state} = Export.prepare(state, token, nil, 2)
    {:ok, snapshot, sealed} = seal(state, token)
    assert {:local, "./" <> _} = resolve(snapshot, left_id, left_edges)
    assert {:local, "./" <> _} = resolve(snapshot, right_id, right_edges)
    assert snapshot.artifacts[left_id].path != snapshot.artifacts[right_id].path
    assert sealed.finalizer.id == c.finalizer.id
  end

  defp resolve(snapshot, source, edges) do
    [{target, url}] = Map.keys(edges)
    revision = snapshot.artifacts[source].analysis_revision
    Manifest.resolve(snapshot, source, %{source_revision: revision, target: target, url: url})
  end

  test "every visited row counts against a preparation batch, whatever its outcome", c do
    memberships = %{make_ref() => group_version(1)}

    # A stylesheet names the failed target, so it keeps its row.
    failed = fn number, state ->
      {state, target, _descriptor, _bound, _ack} = copy_target(c, state, number, memberships)
      {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:failed, :network))
      state
    end

    state = Enum.reduce(2..21, c.state, failed)
    {state, target, _descriptor, bound, _ack} = copy_target(c, state, 1)
    {:ok, state, []} = discovered(state, target, 1, %{}, bound, %{})
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    state = Enum.reduce(22..32, state, failed)
    {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)

    # A batch that prepares nothing still ends, and moves the cursor.
    assert {:more, 7, ^state} = Export.prepare(state, token, nil, 8)
    assert {:more, 15, ^state} = Export.prepare(state, token, 7, 8)
    assert state.unprepared == 1
    assert {:more, 23, state} = Export.prepare(state, token, 15, 8)
    assert state.unprepared == 0
    assert {:done, ^state} = Export.prepare(state, token, 23, 8)
    assert {:ok, snapshot, _state} = seal(state, token)
    assert Map.keys(snapshot.artifacts) == [target]
  end

  test "the seal's credit is measured before the snapshot is built", c do
    failed = job(c)
    {:ok, state} = Export.admit(c.state, c.epoch, failed)
    {:ok, state} = Export.settle(state, c.epoch, failed.id, Outcome.new(:failed, :network))

    copies =
      Enum.reduce(1..3, state, fn number, state ->
        {state, target, descriptor, bound, _ack} = copy_target(c, state, number)
        {:ok, state, []} = discovered(state, target, 1, %{}, bound, %{})
        {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
        if number == 1, do: share_source(c, state, target, descriptor, bound), else: state
      end)

    child = make_ref()
    {state, target, _descriptor, bound, edges, _plan} = rewrite_target(c, copies, 4, child)
    {:ok, state, []} = discovered(state, target, 1, %{}, bound, edges)
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))

    for state <- [c.state, copies, state] do
      {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
      {:done, state} = Export.prepare(state, token, nil, 16)
      assert {:ok, targets, nil, bytes} = Export.batch(state, nil, 4_000_000)
      assert Enum.sort(targets) == succeeded(state)

      {:ok, sealed} = Export.seal(state, token)
      payload = Export.payload(sealed, targets)
      assert Map.keys(payload.snapshot.artifacts) |> Enum.sort() == Enum.sort(targets)
      assert {:ok, copy} = Retained.copy_bytes(payload, 4_000_000)
      # A batch counts each plan and each linked target for every artifact that has it.
      assert copy <= bytes
      assert {:ok, ^targets, nil, ^bytes} = Export.batch(state, nil, bytes)
      assert {:ok, ^targets, nil, ^bytes} = Export.batch(sealed, nil, bytes)

      assert {:error, {:limit, :max_retained_bytes}} = Export.batch(state, nil, 0)

      # What does not fit beside the rest has a batch of its own.
      if targets != [] do
        assert {:ok, first, cursor, less} = Export.batch(state, nil, bytes - 1)
        assert less < bytes
        assert {:ok, last, nil, _bytes} = Export.batch(state, cursor, bytes)
        assert first ++ last == targets
      end

      assert {:error, :stale_close} = Export.seal(state, make_ref())
      assert {:error, :stale_close} = Export.seal(sealed, token)
    end
  end

  defp succeeded(state) do
    targets = for {target, %{outcome: :succeeded}} <- state.manifest.targets, do: target
    Enum.sort(targets)
  end

  test "a target that rests keeps its analysis when an old discovery of it ends late", c do
    {state, target, _descriptor, bound, edges, plan} = rewrite_target(c, c.state, 1, nil)
    {:ok, state, []} = discovered(state, target, 1, %{}, bound, edges)
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    assert {:ok, ^state, []} = Export.discard_bound(state, target, bound, "metadata/")
    assert {:error, :inactive_target} = discovered(state, target, 1, %{}, bound, edges)

    late = %{plan | path: "metadata/late.bin"}
    {state, operation, _ack} = stage(state, late)
    late_bound = %{bound | operation: operation}

    assert {:ok, next, [^late]} = Export.discard_bound(state, target, late_bound, "metadata/")
    assert Map.keys(next.staged) == Map.keys(state.staged) -- [operation]
  end

  describe "an archive of five thousand small pages" do
    @pages 5_000
    @index 400

    # Each index page links to 400 pages, as a crawl finds them: an index page is
    # discovered before its pages are known, and everything settles before the seal.
    test "fits the default limits, and is charged for at least what it takes", c do
      limits = Crawler.Limits.defaults() |> Map.new() |> Crawler.Limits.export()
      {:ok, state} = Export.new(c.state.manifest.id, c.state.run, c.epoch, limits)
      pages = Enum.map(1..@pages, fn _ -> job(c) end)
      template = page_template(c)

      state =
        pages
        |> Enum.chunk_every(@index)
        |> Enum.with_index(@pages + 1)
        |> Enum.reduce(state, fn {children, number}, state ->
          state = archive_page(c, state, template, job(c), number, links(children, number))
          first = number - @pages - 1

          children
          |> Enum.with_index(first * @index + 1)
          |> Enum.reduce(state, fn {job, n}, state ->
            archive_page(c, state, template, job, n, %{})
          end)
        end)

      assert_charged(state)
      assert map_size(state.staged) == 2 * (@pages + 13)

      {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
      state = prepare_all(state, token, nil)
      assert state.targets == %{}
      assert_charged(state)

      {:ok, sealed} = Export.seal(state, token)
      assert charge(sealed) < charge(state)
      {batches, rendered} = render_all(c, sealed, nil, [])
      assert Enum.sum(Enum.map(batches, &length/1)) == @pages + 13
      assert length(batches) < 120
      assert_charged(rendered)
    end
  end

  # What the archive takes in the Store, and for each file in the filesystem owner.
  defp assert_charged(state) do
    taken = 8 * :erts_debug.size_shared(state)
    assert taken <= charge(state)
    assert charge(state) <= state.manifest.limits.max_manifest_bytes
  end

  defp charge(state), do: state.descriptor_bytes + state.manifest.metadata_bytes

  defp page_template(c) do
    {_state, _target, _descriptor, bound, _edges, plan} = rewrite_target(c, c.state, 1, nil)
    %{plan: plan, bound: bound}
  end

  defp links(children, number) do
    for {child, index} <- Enum.with_index(children), into: %{} do
      {{child.id, "https://example.test/section/#{number}/page-#{index}"}, index}
    end
  end

  defp revision(number), do: :crypto.hash(:sha256, "revision #{number}")

  defp archive_page(c, state, template, job, number, edges) do
    {:ok, state} = Export.admit(state, c.epoch, job)
    id = public_id(number)
    source_revision = make_ref()
    path = "sources/" <> id
    {:ok, source} = StagedIO.plan_source(path, "page #{number}", source_revision, :borrowed)
    {state, source_operation, _ack} = stage(state, source)
    url = "https://example.test/section/#{number}/page"

    {:ok, state} =
      Export.response(state, c.epoch, job.id, source_operation, "text/html", url)

    analysis = %{
      template.plan
      | path: "metadata/lexical/" <> id,
        digest: revision(:erlang.phash2({:file, number})),
        source_revision: source_revision,
        source_digest: source.digest,
        source_path: path,
        analysis_revision: revision(number),
        css_revision: nil,
        edges_digest: Plan.edge_digest(edges)
    }

    {state, operation, _ack} = stage(state, analysis)

    descriptor = %{
      source_operation: source_operation,
      lexical_operation: operation,
      source_revision: source_revision,
      analysis_revision: analysis.analysis_revision,
      public_id: id,
      render_mode: :rewrite
    }

    bound = %{
      operation: operation,
      source_revision: source_revision,
      analysis_revision: analysis.analysis_revision,
      css_stamp: nil,
      edges_digest: analysis.edges_digest
    }

    {:ok, 1, state} = Export.candidate(state, job.id, 0, descriptor, %{})
    {:ok, state, []} = discovered(state, job.id, 1, %{}, bound, edges)
    {:ok, state} = Export.settle(state, c.epoch, job.id, Outcome.new(:succeeded))
    state
  end

  defp prepare_all(state, token, cursor) do
    case Export.prepare(state, token, cursor, 16) do
      {:more, next, state} -> prepare_all(state, token, next)
      {:done, state} -> state
    end
  end

  # A batch takes no more than its reply pays for, whatever the number of pages.
  defp render_all(c, state, cursor, batches) do
    {:ok, targets, next, bytes} = Export.batch(state, cursor, 4_194_304)
    payload = Export.payload(state, targets)
    assert 8 * :erts_debug.flat_size(payload) <= bytes
    assert bytes <= 524_288

    state =
      Enum.reduce(targets, state, fn target, state ->
        {:ok, plan} =
          StagedIO.plan_bytes(:archive, payload.snapshot.artifacts[target].path, "output")

        {state, operation, _ack} = stage(state, plan, target)
        seal = payload.snapshot.seal_token
        {:ok, state} = Export.rendered(state, c.epoch, seal, target, operation)
        {:ok, state} = Export.drop_output(state, operation)
        state
      end)

    batches = [targets | batches]
    if next, do: render_all(c, state, next, batches), else: {batches, state}
  end

  # Another target whose artifact copies the same response.
  defp share_source(c, state, target, descriptor, bound) do
    representation = state.manifest.targets[target].representation_id
    job = job(c, representation_id: representation)
    {:ok, state} = Export.admit(state, c.epoch, job)
    descriptor = %{descriptor | public_id: public_id(99)}
    {:ok, 1, state} = Export.candidate(state, job.id, 0, descriptor, %{})
    {:ok, state, []} = discovered(state, job.id, 1, %{}, bound, %{})
    {:ok, state} = Export.settle(state, c.epoch, job.id, Outcome.new(:succeeded))
    state
  end

  test "a rendered output prepays its record, and no other write can confirm it", c do
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1)
    {:ok, state, []} = discovered(state, target, 1, %{}, bound, %{})
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    {:ok, token, state} = Export.close(state, c.epoch, proof(state), c.finalizer)
    {:done, state} = Export.prepare(state, token, nil, 16)
    {:ok, snapshot, state} = seal(state, token)
    {:ok, plan} = StagedIO.plan_bytes(:archive, snapshot.artifacts[target].path, "output")
    charge = &(&1.descriptor_bytes + &1.manifest.metadata_bytes)
    render = &Export.rendered(&1, c.epoch, snapshot.seal_token, &2, &3)

    {unpaid, operation, _ack} = stage(state, plan)
    assert {:error, :unrendered_artifact} = render.(unpaid, target, operation)

    {paid, operation, _ack} = stage(state, plan, target)
    assert charge.(paid) > charge.(unpaid)
    assert {:error, :unrendered_artifact} = render.(paid, make_ref(), operation)
    assert {:error, :unrendered_artifact} = render.(paid, target, make_ref())
    assert {:ok, done} = render.(paid, target, operation)
    # The confirmed output needs neither its write nor its path any more.
    assert charge.(done) < charge.(paid)
    assert done.manifest.rendered == %{target => operation}
    assert done.prepaid == %{}
    assert {:error, :unrendered_artifact} = render.(done, target, operation)

    # The write is refused whole when its record does not fit.
    limit = charge.(paid) - 1
    tight = put_in(state.manifest.limits.max_manifest_bytes, limit)

    assert {:error, {:limit, :max_manifest_bytes}} =
             Export.reserve(tight, c.epoch, make_ref(), plan, target)

    assert {:ok, _} = Export.reserve(tight, c.epoch, make_ref(), plan)
  end

  test "admission refuses a foreign run and a write plan without its digest", c do
    {_scope, generation, queue} = c.authority
    foreign = %{job(c) | authority: {make_ref(), generation, queue}}
    assert {:error, :stale_run} = Export.admit(c.state, c.epoch, foreign)

    {:ok, plan} = StagedIO.plan_source("one.bin", "one", make_ref(), :borrowed)
    unencoded = %{plan | digest: nil}
    assert {:error, :unencoded_plan} = Export.reserve(c.state, c.epoch, make_ref(), unencoded)
    assert {:error, :invalid_operation} = Export.reserve(c.state, c.epoch, :operation, plan)
  end

  test "a pending write blocks close, and a staged one keeps its bytes charged", c do
    limits = %{@limits | max_staged_bytes: 8}
    {:ok, state} = Export.new(c.state.manifest.id, c.state.run, c.epoch, limits)
    {:ok, plan} = StagedIO.plan_source("one.bin", "123456", make_ref(), :borrowed)
    {:ok, state} = Export.reserve(state, c.epoch, make_ref(), plan)
    assert {:busy, ^state} = Export.close(state, c.epoch, proof(state), c.finalizer)

    [operation] = Map.keys(state.pending)
    {:ok, state} = Export.written(state, operation)
    assert state.staged[operation] == plan
    assert state.manifest.bytes == 6
    {:ok, next} = StagedIO.plan_source("two.bin", "123", make_ref(), :borrowed)

    assert {:error, {:limit, :max_staged_bytes}} =
             Export.reserve(state, c.epoch, make_ref(), next)

    assert {:ok, _token, _state} = Export.close(state, c.epoch, proof(state), c.finalizer)
  end

  test "a finalizer cannot become ready without output coverage or after termination", c do
    {:ok, token, state} = Export.close(c.state, c.epoch, proof(c.state), c.finalizer)
    {:ok, snapshot, state} = seal(state, token)
    seal = snapshot.seal_token
    validate = &Export.validate_commit(&1, c.epoch, seal, &2, &3)

    assert {:error, :missing_public_manifest} = validate.(state, c.finalizer.id, make_ref())
    assert {:error, :stale_finalizer} = validate.(state, make_ref(), make_ref())

    assert {:error, :stale_epoch} =
             Export.validate_commit(state, make_ref(), seal, c.finalizer.id, make_ref())

    assert {:error, :missing_finalizer} = validate.(c.state, c.finalizer.id, make_ref())
    succeeded = Outcome.new(:succeeded)
    assert {:error, :closed_finalizer} = Export.promoted(state, make_ref(), succeeded)

    # A manifest write that is still pending cannot be committed.
    {:ok, plan} = StagedIO.plan_bytes(:archive, "manifest.json", "{}")
    {:ok, pending} = Export.reserve(state, c.epoch, make_ref(), plan)
    [operation] = Map.keys(pending.pending)
    assert {:error, :pending_io} = validate.(pending, c.finalizer.id, operation)
    {:ok, written} = Export.written(pending, operation)
    assert :ok = validate.(written, c.finalizer.id, operation)

    assert {:ok, cancelled} = Export.terminate(written, Outcome.new(:cancelled, :run_retired))
    assert cancelled.finalizer_outcome.status == :cancelled
    assert Export.status(cancelled).state == :cancelled
    assert {:error, _} = Export.terminate(cancelled, Outcome.new(:failed))
    assert {:error, :closed_finalizer} = Export.promoted(cancelled, operation, succeeded)
    assert {:error, _} = validate.(cancelled, c.finalizer.id, operation)
  end

  test "public status derives from the manifest and exposes no private authority", c do
    {:ok, token, state} = Export.close(c.state, c.epoch, proof(c.state), c.finalizer)
    {:ok, _snapshot, state} = seal(state, token)
    public = Export.status(state)
    assert public.state == :finalizing

    for key <- [:epoch, :run, :finalizer, :close_proof, :seal_token],
        do: refute(Map.has_key?(public, key))

    assert {:ok, limited} = Export.terminate(state, Outcome.limited(:max_control_documents))
    assert limited.finalizer_outcome.status == :limited
    assert Export.status(limited).state == :failed
    assert Export.status(limited).reason == :limited
  end

  test "counting, requeueing, and settling never grow the charge, however often they run", c do
    {state, target, _descriptor, bound, _ack} = copy_target(c, c.state, 1)
    owner = {make_ref(), make_ref()}
    charge = fn state -> state.descriptor_bytes + state.manifest.metadata_bytes end
    before = charge.(state)

    # Enough rounds for every counter to need more digits.
    state =
      Enum.reduce(1..300, state, fn _, state ->
        {:ok, [^target], 1, state} = Export.refresh_batch(state, 1, fn _ -> true end, owner)
        {:ok, state} = Export.release_refresh(state, owner, [{target, 1}])
        assert charge.(state) <= before
        state
      end)

    {:ok, state, []} = discovered(state, target, 1, %{}, bound, %{})
    discovered = charge.(state)
    {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
    assert charge.(state) <= discovered
  end

  test "the bytes reserved for an admission and an invalidation cover them", c do
    charge = fn state -> state.descriptor_bytes + state.manifest.metadata_bytes end
    job = job(c)
    {:ok, reserved} = Export.admission_bytes(c.state, job)

    for status <- [:succeeded, :failed, :rejected, :limited, :cancelled] do
      {:ok, state} = Export.admit(c.state, c.epoch, job)
      {:ok, state} = Export.settle(state, c.epoch, job.id, Outcome.new(status))
      assert charge.(state) - charge.(c.state) <= reserved
    end

    for group <- [make_ref(), "style", {make_ref(), String.duplicate("g", 2_000)}] do
      {:ok, reserved} = Export.invalidation_bytes(group, 1_000_000)
      revision = &{make_ref(), &1}

      state =
        Enum.reduce([1, 2, 300, 1_000_000_000_000], c.state, fn serial, state ->
          version = %{serial: serial, revision: revision.(serial)}
          {:ok, next} = Export.invalidate(state, group, version)
          assert charge.(next) - charge.(state) <= reserved
          next
        end)

      assert state.pending_fanouts == 1
    end
  end

  test "invalid batch limits and cursors cannot persist an iterator or reopen state", c do
    assert {:error, :invalid_batch_limit} = Export.refresh_batch(c.state, 0)
    {:ok, token, state} = Export.close(c.state, c.epoch, proof(c.state), c.finalizer)
    assert {:error, :invalid_batch_limit} = Export.prepare(state, token, nil, 0)
    assert {:error, :invalid_cursor} = Export.prepare(state, token, :iterator, 1)
    assert {:error, :invalid_cursor} = Export.prepare(state, token, 0, 1)
    assert {:error, :stale_close} = Export.prepare(state, make_ref(), nil, 1)
    refute Map.has_key?(Map.from_struct(state), :iterator)
    assert state.manifest.state == :admitting
  end

  # The first batch's snapshot, with the sealed state.
  defp seal(state, token) do
    with {:ok, sealed} <- Export.seal(state, token),
         {:ok, targets, _next, _bytes} <- Export.batch(sealed, nil, 4_000_000),
         do: {:ok, Export.payload(sealed, targets).snapshot, sealed}
  end

  defp job(c, attrs \\ []) do
    Job.new(
      :fetch,
      c.authority,
      Map.merge(%{representation_id: make_ref(), interpretation_id: make_ref()}, Map.new(attrs))
    )
  end

  defp public_id(n), do: n |> Integer.to_string() |> String.pad_leading(24, "0")
  defp group_version(serial), do: %{serial: serial, revision: make_ref()}

  defp proof(state) do
    %{
      close_token: make_ref(),
      seal_token: make_ref(),
      owner_css_epoch: make_ref(),
      quiescent?: true,
      expected_mutation_version: state.mutation_version
    }
  end

  defp copy_target(c, state, number, memberships \\ %{}) do
    job = job(c)
    {:ok, state} = Export.admit(state, c.epoch, job)
    revision = make_ref()

    {:ok, plan} =
      StagedIO.plan_source(
        "source/#{public_id(number)}.bin",
        <<0, 255, number>>,
        revision,
        :borrowed
      )

    {state, operation, ack} = stage(state, plan)
    state = response(state, job.id, operation, "application/octet-stream")

    descriptor = %{
      source_operation: operation,
      lexical_operation: nil,
      source_revision: revision,
      analysis_revision: nil,
      public_id: public_id(number),
      render_mode: :copy
    }

    {:ok, 1, state} = Export.candidate(state, job.id, 0, descriptor, memberships)

    bound = %{
      operation: operation,
      source_revision: revision,
      analysis_revision: nil,
      css_stamp: nil,
      edges_digest: Plan.edge_digest(%{})
    }

    {state, job.id, descriptor, bound, ack}
  end

  defp rewrite_target(c, state, number, child, admitted_job \\ nil) do
    job = admitted_job || job(c)

    state =
      case Export.admit(state, c.epoch, job) do
        {:ok, state} -> state
        {:existing, state} -> state
      end

    source = ~s|<a href="https://user:password@example.test/child#part">child</a>|

    opts =
      Map.merge(@analysis_limits, %{
        url: "https://example.test/page",
        content_type: "text/html",
        assets: []
      })

    {:ok, analysis} = Analysis.analyze(source, opts)
    {:ok, original} = Analysis.occurrences_result(analysis, opts)
    {:ok, collection} = Analysis.bind(original, fn _occurrence -> child end)
    revision = make_ref()

    {:ok, source_plan} =
      StagedIO.plan_source("source/#{public_id(number)}.html", source, revision, :borrowed)

    {state, source_operation, _ack} = stage(state, source_plan)
    state = response(state, job.id, source_operation, "text/html")
    css_stamp = make_ref()

    {:ok, metadata_plan} =
      StageHelpers.plan_metadata(
        "metadata/#{public_id(number)}.bin",
        source_plan,
        analysis,
        original,
        collection,
        css_stamp,
        %{unavailable: 0, root: :borrowed}
      )

    # An owner-supplied encoded-plan digest is sufficient for these pure transitions.
    # Encoding, physical writes and credit authority are tested by their real owners.
    metadata_plan = %{
      metadata_plan
      | digest:
          :crypto.hash(
            :sha256,
            :erlang.term_to_binary({number, analysis.revision, collection.occurrences})
          )
    }

    {state, metadata_operation, _ack} = stage(state, metadata_plan)

    descriptor = %{
      source_operation: source_operation,
      lexical_operation: metadata_operation,
      source_revision: revision,
      analysis_revision: analysis.revision,
      public_id: public_id(number),
      render_mode: :rewrite
    }

    {:ok, 1, state} = Export.candidate(state, job.id, 0, descriptor, %{})

    bound = %{
      operation: metadata_operation,
      source_revision: revision,
      analysis_revision: analysis.revision,
      css_stamp: css_stamp,
      edges_digest: metadata_plan.edges_digest
    }

    {:ok, edges} = Manifest.edges(collection.occurrences, analysis.revision)
    {state, job.id, descriptor, bound, edges, metadata_plan}
  end

  defp stage(state, plan, target \\ nil) do
    operation = make_ref()
    {:ok, state} = Export.reserve(state, state.epoch, operation, plan, target)
    {:ok, state} = Export.written(state, operation)
    {state, operation, operation}
  end

  defp response(state, target, operation, type) do
    {:ok, state} =
      Export.response(
        state,
        state.epoch,
        target,
        operation,
        type,
        "https://example.test/resource"
      )

    state
  end

  defp clean_copies(c, count, memberships) do
    Enum.reduce(1..count, {c.state, []}, fn number, {state, targets} ->
      {state, target, _descriptor, bound, _ack} = copy_target(c, state, number, memberships)
      {:ok, state, _released} = discovered(state, target, 1, memberships, bound, %{})
      {:ok, state} = Export.settle(state, c.epoch, target, Outcome.new(:succeeded))
      {state, targets ++ [target]}
    end)
  end

  defp drain_refresh(state, limit, remaining \\ 100, ids \\ [], visits \\ [])

  defp drain_refresh(_state, _limit, 0, _ids, _visits),
    do: flunk("bounded fixture refresh did not terminate")

  defp drain_refresh(state, limit, remaining, ids, visits) do
    case Export.refresh_batch(state, limit) do
      {:ok, batch, visited, next} ->
        assert visited <= limit
        drain_refresh(next, limit, remaining - 1, ids ++ batch, [visited | visits])

      {:waiting, state} ->
        {state, ids, visits}

      {:done, state} ->
        {state, ids, visits}
    end
  end

  defp discovered(state, target, version, groups, bound, edges) when is_map(edges) do
    Export.discovered(state, target, version, groups, bound, edges, Plan.edge_digest(edges))
  end

  defp discovered(state, target, version, groups, bound, edges) do
    Export.discovered(state, target, version, groups, bound, edges, Plan.edge_digest(%{}))
  end
end

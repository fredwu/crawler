defmodule Crawler.Store.Export do
  @moduledoc false
  # Pure export state embedded in the Store owner's export record. It owns the
  # Manifest, the pending and staged write descriptors, and per-target discovery.
  #
  # The owner supplies canonical Jobs, outcomes, ordered CSS versions and close
  # proofs. This module validates local consistency. It creates no authority and
  # does not establish scheduler quiescence or authorize filesystem promotion.
  # `seal/2` is called only after the owner proves quiescence and excludes
  # admission; `promoted/2` records an already successful promotion.
  #
  # Source and metadata payloads stay on disk. Descriptors, helper records and
  # the Manifest share the caller's manifest metadata cap. Pending writes share
  # the existing file and staged-byte caps. A superseded bound version is
  # released when a newer one replaces it. A target that has settled and that no
  # stylesheet can change keeps only what its preparation needs, and one that did
  # not succeed keeps its Manifest record alone. Record tariffs are the
  # structural walk of the export plan measure (Crawler.Export.Plan) without the
  # terms that a record shares with another one of this state, which overcharges
  # the measured heap of these records; they include prepaid ordered-index and
  # optional ring slots. Counters are charged at a fixed width, so a transition
  # that only counts, settles, requeues, or refunds never grows the charge.

  alias Crawler.Export.Manifest
  alias Crawler.Export.Plan
  alias Crawler.Frontier.Ring
  alias Crawler.Job
  alias Crawler.Job.Outcome
  alias Crawler.Store.Retained

  @descriptor_keys [
    :source_operation,
    :lexical_operation,
    :source_revision,
    :analysis_revision,
    :public_id,
    :render_mode
  ]
  @bound_keys [:operation, :source_revision, :analysis_revision, :css_stamp, :edges_digest]
  # A row's entries in the ordered index and the ring, beside its own.
  @row_overhead 128
  @order_bytes 48
  @group_overhead 256
  # What a descriptor and a bound version have from their staged plans.
  @descriptor_shared [:source_revision, :analysis_revision]
  @bound_shared [:source_revision, :analysis_revision, :edges_digest]
  # What the analysis of a resting target has from its source's plan.
  @rest_shared [:source_path, :source_digest, :source_revision]
  # What a row charges by rules of its own.
  @row_parts [:memberships, :descriptor, :bound, :edges]
  # Counters are measured as this value, the widest that they can reach.
  @counter 1_152_921_504_606_846_975
  # A group's record, beside its id, with a cursor and the two versions it names.
  @group_bytes 1_536
  @derive {Inspect,
           only: [:phase, :mutation_version, :dirty_count, :pending_fanouts, :unprepared]}
  @enforce_keys [:manifest, :run, :epoch, :dirty, :fanouts, :order]
  defstruct [
    :manifest,
    :run,
    :epoch,
    :dirty,
    :fanouts,
    :order,
    :close_proof,
    :finalizer,
    :finalizer_outcome,
    pending: %{},
    prepaid: %{},
    staged: %{},
    descriptor_bytes: 0,
    phase: :admitting,
    targets: %{},
    groups: %{},
    sequence: 0,
    dirty_count: 0,
    pending_fanouts: 0,
    unsettled: 0,
    unprepared: 0,
    arrivals: 0,
    mutation_version: 0,
    charged_bytes: 0,
    base_charge: 0
  ]

  def new(id, run, epoch, limits) do
    with {:ok, manifest} <- Manifest.new(id, epoch, limits) do
      state = %__MODULE__{
        manifest: manifest,
        run: run,
        epoch: epoch,
        dirty: Ring.new(),
        fanouts: Ring.new(),
        order: :gb_trees.empty()
      }

      budget(state, %{}, 0, false)
    end
  end

  def status(state), do: Manifest.status(state.manifest)

  def admit(state, epoch, %Job{} = job) do
    with :ok <- admitting(state),
         :ok <- open(state, epoch),
         :ok <- same_run(state, job),
         result <- admit_manifest(state, job) do
      case result do
        :existing ->
          {:existing, state}

        {:ok, manifest} ->
          row = new_row(state.sequence)

          with {:ok, cost} <- row_cost(row, state),
               {:ok, next} <-
                 budget(
                   %{state | manifest: manifest},
                   %{
                     sequence: state.sequence + 1,
                     unsettled: state.unsettled + 1,
                     dirty_count: state.dirty_count + 1
                   },
                   cost,
                   true,
                   {1, 0}
                 ) do
            {:ok,
             %{
               next
               | targets: Map.put(next.targets, job.id, row),
                 arrivals: next.arrivals + 1,
                 order: :gb_trees.insert(row.sequence, job.id, next.order),
                 dirty: Ring.put(next.dirty, job.id)
             }}
          end

        error ->
          error
      end
    end
  end

  defp new_row(sequence) do
    %{
      version: 0,
      descriptor: nil,
      bound: nil,
      memberships: %{},
      dirty?: true,
      refreshing?: false,
      refresh_owner: nil,
      edges: nil,
      resting: nil,
      stale_bound: nil,
      sequence: sequence,
      membership_charge: 0
    }
  end

  @doc """
  The most that `admit/3` and a later `settle/4` of `job` can add to the charge.
  The owner reserves it while it can still refuse the job, because the job's
  settlement cannot be refused.
  """
  def admission_bytes(state, %Job{} = job) do
    with {:ok, row} <- row_cost(new_row(@counter), state),
         do:
           {:ok,
            row + Manifest.admission_bytes(job.id, job.representation_id, job.interpretation_id)}
  end

  @doc """
  The most that one `invalidate/3` of `group` can add to the charge. The CSS
  revision that invalidates it carries this credit, because the owner cannot
  refuse a revision that the stylesheet cache has committed.
  """
  def invalidation_bytes(group, limit) do
    with {:ok, bytes} <- Plan.measure(group, limit),
         do: {:ok, @group_overhead + bytes + @group_bytes}
  end

  defp admit_manifest(state, job) do
    case state.manifest.targets[job.id] do
      nil ->
        Manifest.admit(state.manifest, job.id, job.representation_id, job.interpretation_id)

      %{representation_id: representation, interpretation_id: interpretation}
      when representation === job.representation_id and interpretation === job.interpretation_id ->
        :existing

      _ ->
        {:error, :target_identity_changed}
    end
  end

  @doc """
  Reserve one write's Manifest slot and descriptor before its bytes reach the
  filesystem. A write of `target`'s rendered output also reserves the record that
  `rendered/5` stores once the write is done. `prepaid` names it until then.
  """
  def reserve(state, epoch, operation, %Plan{} = plan, target \\ nil) do
    with :ok <- matching_epoch(state, epoch),
         true <- is_reference(operation) or {:error, :invalid_operation},
         true <-
           (is_binary(plan.digest) and byte_size(plan.digest) == 32) or {:error, :unencoded_plan},
         true <- not Map.has_key?(state.staged, operation) or {:error, :operation_exists},
         true <- not Map.has_key?(state.pending, operation) or {:error, :operation_exists},
         {:ok, manifest} <-
           Manifest.reserve(state.manifest, operation, plan.area, plan.path, plan.bytes),
         {:ok, cost} <- plan_cost(state, plan),
         prepaid = if(target, do: Manifest.rendered_bytes(target, operation), else: 0),
         {:ok, next} <- charge(%{state | manifest: manifest}, cost + prepaid) do
      prepaid = if target, do: Map.put(next.prepaid, operation, target), else: next.prepaid

      {:ok,
       %{next | pending: Map.put(next.pending, operation, {operation, plan}), prepaid: prepaid}}
    end
  end

  # The staged plan has the operation and the path from its write.
  def written(state, operation) do
    with {operation, %Plan{} = plan} <- state.pending[operation],
         {:ok, manifest} <- Manifest.written(state.manifest, operation) do
      {:ok,
       %{
         state
         | manifest: manifest,
           pending: Map.delete(state.pending, operation),
           staged: Map.put(state.staged, operation, plan)
       }}
    else
      nil ->
        if Map.has_key?(state.staged, operation),
          do: {:existing, state},
          else: {:error, :stale_write}

      error ->
        error
    end
  end

  @doc "Release a staged write that no record references any more."
  def release(state, operation) do
    with %Plan{} = plan <- state.staged[operation],
         {:ok, cost} <- plan_cost(state, plan),
         {:ok, manifest} <- Manifest.release(state.manifest, operation),
         {:ok, next} <- charge(%{state | manifest: manifest}, -cost) do
      {:ok, plan, %{next | staged: Map.delete(next.staged, operation)}}
    else
      nil -> {:error, :unstaged_write}
      error -> error
    end
  end

  @doc "Charge owner-retained descriptor bytes (negative refunds) under the aggregate cap."
  def charge(state, bytes) when is_integer(bytes) do
    next = %{state | descriptor_bytes: state.descriptor_bytes + bytes}
    with :ok <- aggregate_bound(next), do: {:ok, next}
  end

  def response(state, epoch, target, source_operation, content_type, final_url) do
    with :ok <- open(state, epoch),
         %{representation_id: representation} <- state.manifest.targets[target],
         %Plan{kind: :source} = source <- state.staged[source_operation] do
      change(
        state,
        Manifest.put_response(state.manifest, representation, %{
          source_handle: source_operation,
          source_ticket: source_operation,
          source_revision: source.source_revision,
          content_type: content_type,
          final_url: final_url
        })
      )
    else
      nil -> {:error, :unstaged_source}
      error -> error
    end
  end

  def rendered(state, epoch, seal_token, target, operation) do
    with :ok <- matching_epoch(state, epoch),
         %{^operation => ^target} <- state.prepaid,
         {:ok, next} <- charge(state, -Manifest.rendered_bytes(target, operation)) do
      next = %{next | prepaid: Map.delete(next.prepaid, operation)}

      with {:ok, next} <-
             change(next, Manifest.rendered(next.manifest, seal_token, target, operation)),
           do: drop_analysis(next, target)
    else
      %{} -> {:error, :unrendered_artifact}
      error -> error
    end
  end

  # Only the target's own render reads its analysis.
  defp drop_analysis(state, target) do
    handle = state.manifest.interpretations[target].analysis_handle

    case state.staged do
      %{^handle => plan} ->
        with {:ok, cost} <- plan_cost(state, plan),
             {:ok, next} <- charge(state, -cost),
             do: {:ok, %{next | staged: Map.delete(next.staged, handle)}}

      _ ->
        {:ok, state}
    end
  end

  @doc "Forget the plan of a rendered output. The Manifest keeps its write."
  def drop_output(state, operation) do
    case state.staged do
      %{^operation => %Plan{kind: :archive} = plan} ->
        with {:ok, cost} <- plan_cost(state, plan),
             {:ok, next} <- charge(state, -cost),
             do: {:ok, %{next | staged: Map.delete(next.staged, operation)}}

      _ ->
        {:ok, state}
    end
  end

  def validate_commit(state, epoch, seal_token, finalizer_id, manifest_operation) do
    with :ok <- matching_epoch(state, epoch),
         %Job{id: ^finalizer_id} <- state.finalizer,
         true <- is_nil(state.finalizer_outcome) or {:error, :stale_finalizer},
         true <- map_size(state.pending) == 0 or {:error, :pending_io} do
      Manifest.validate_commit(state.manifest, seal_token, manifest_operation)
    else
      nil -> {:error, :missing_finalizer}
      %Job{} -> {:error, :stale_finalizer}
      error -> error
    end
  end

  @doc "Record after owner-local promotion; the owner supplies the canonical Outcome."
  def promoted(state, manifest_operation, %Outcome{status: :succeeded} = outcome) do
    with %Job{} <- state.finalizer,
         nil <- state.finalizer_outcome,
         {:ok, manifest} <-
           Manifest.ready(state.manifest, state.manifest.seal_token, manifest_operation) do
      {:ok, %{state | manifest: manifest, finalizer_outcome: outcome, phase: :terminal}}
    else
      _ -> {:error, :closed_finalizer}
    end
  end

  def settle(state, epoch, target, %Outcome{} = outcome) do
    with :ok <- admitting(state),
         true <- epoch === state.epoch or {:error, :stale_epoch},
         %{} = record <- state.manifest.targets[target] || {:error, :unknown_target} do
      if record.outcome === outcome.status do
        if (is_nil(outcome.representation_id) or
              outcome.representation_id === record.representation_id) and
             (is_nil(outcome.interpretation_id) or
                outcome.interpretation_id === record.interpretation_id),
           do: {:existing, state},
           else: {:error, :outcome_identity_mismatch}
      else
        settle_new(state, epoch, target, outcome)
      end
    end
  end

  defp settle_new(state, epoch, target, outcome) do
    with :ok <- open(state, epoch),
         {:ok, manifest} <- Manifest.settle(state.manifest, target, outcome) do
      row = state.targets[target]

      if outcome.status == :succeeded,
        do: settle_succeeded(%{state | manifest: manifest}, target, row),
        else: settle_ended(%{state | manifest: manifest}, target, row)
    end
  end

  defp settle_succeeded(state, target, row) do
    counts = %{unsettled: state.unsettled - 1, unprepared: state.unprepared + 1}
    # A refresh can already have the row. It gives it back when it ends without it.
    queue? = row.dirty? and not row.refreshing?
    growth = if queue?, do: ring_growth(state.dirty, target), else: 0

    with {:ok, next} <- budget(state, counts, 0, true, {growth, 0}) do
      dirty = if queue?, do: Ring.put(next.dirty, target), else: next.dirty
      rest(%{next | dirty: dirty}, target, row)
    end
  end

  # A target that did not succeed needs no row, unless a stylesheet names it.
  defp settle_ended(state, target, row) do
    counts = %{
      unsettled: state.unsettled - 1,
      dirty_count: state.dirty_count - if(row.dirty?, do: 1, else: 0)
    }

    next_row = %{row | dirty?: false, refreshing?: false, refresh_owner: nil}
    kept? = row.memberships != %{}

    with {:ok, delta} <- row_delta(state, row, if(kept?, do: next_row)),
         {:ok, next} <- budget(state, counts, delta) do
      next = %{next | dirty: Ring.delete(next.dirty, target)}

      if kept?,
        do: {:ok, %{next | targets: Map.put(next.targets, target, next_row)}},
        else: {:ok, drop_row(next, target, row)}
    end
  end

  defp drop_row(state, target, row) do
    %{
      state
      | targets: Map.delete(state.targets, target),
        order: :gb_trees.delete(row.sequence, state.order)
    }
  end

  # A clean target that has succeeded and is in no CSS group changes no more. Its
  # row and its metadata plan drop what only a refresh reads.
  defp rest(state, target, %{dirty?: false, memberships: none, bound: %{}} = row)
       when map_size(none) == 0 do
    if outcome(state, target) == :succeeded,
      do: rest_row(state, target, row),
      else: {:ok, state}
  end

  defp rest(state, _target, _row), do: {:ok, state}

  defp rest_row(state, target, row) do
    %{render_mode: mode, public_id: id} = row.descriptor
    resting = {mode, id, row.bound.operation}
    next_row = %{row | descriptor: nil, bound: nil, resting: resting}

    with {:ok, delta} <- row_delta(state, row, next_row),
         {:ok, staged, refund} <- rest_plan(state, row),
         {:ok, next} <- charge(%{state | staged: staged}, -refund),
         {:ok, next} <- budget(next, %{}, delta, false) do
      {:ok, %{next | targets: Map.put(next.targets, target, next_row)}}
    end
  end

  defp rest_plan(state, %{descriptor: %{render_mode: :rewrite} = descriptor, bound: bound}) do
    source = state.staged[descriptor.source_operation]
    plan = state.staged[bound.operation]

    rested = %{
      plan
      | source_path: source.path,
        source_digest: source.digest,
        source_revision: source.source_revision,
        edges_digest: nil
    }

    with {:ok, before} <- plan_cost(state, plan),
         {:ok, kept} <- plan_cost(state, rested),
         do: {:ok, Map.replace!(state.staged, bound.operation, rested), before - kept}
  end

  defp rest_plan(state, _row), do: {:ok, state.staged, 0}

  def candidate(state, target, expected_version, descriptor, memberships, owner \\ nil) do
    with :ok <- admitting(state),
         {:ok, row} <- active_target(state, target),
         true <- expected_version === row.version or {:superseded, state},
         :ok <- descriptor(state, target, descriptor),
         :ok <- same_lexical(row.descriptor, descriptor),
         :ok <- membership_versions(state, memberships),
         descriptor = staged_descriptor(state, descriptor),
         :ok <- candidate_preflight(state, target, row, descriptor, memberships) do
      if row.descriptor === descriptor and versions(row.memberships) === memberships do
        {:existing, row.version, state}
      else
        {new_memberships, additions} = membership_rows(state, row, memberships)

        with {:ok, membership_charge} <- measured(new_memberships, state, 0),
             next_row = %{
               row
               | descriptor: descriptor,
                 memberships: new_memberships,
                 membership_charge: membership_charge,
                 version: row.version + 1,
                 bound: nil,
                 edges: nil,
                 stale_bound: stale_bound(row),
                 dirty?: true,
                 refreshing?: not is_nil(owner),
                 refresh_owner: owner
             },
             {:ok, delta} <- row_delta(state, row, next_row),
             {:ok, group_delta} <- membership_group_delta(state, memberships, additions),
             {:ok, next} <-
               budget(
                 state,
                 %{dirty_count: state.dirty_count + if(row.dirty?, do: 0, else: 1)},
                 delta + group_delta,
                 true,
                 {if(is_nil(owner), do: ring_growth(state.dirty, target), else: 0), 0}
               ) do
          groups = remove_memberships(next.groups, row.memberships, new_memberships)
          groups = add_memberships(groups, target, new_memberships, memberships, additions)

          {:ok, next_row.version,
           %{
             next
             | groups: groups,
               targets: Map.put(next.targets, target, next_row),
               arrivals: next.arrivals + if(is_nil(owner), do: 1, else: 0),
               dirty:
                 if(is_nil(owner),
                   do: Ring.put(next.dirty, target),
                   else: Ring.delete(next.dirty, target)
                 )
           }}
        end
      end
    end
  end

  @doc """
  Record a discovered bound version with its compact edges, revision-bound by
  the bound's edge digest. Returns staged plans that this version superseded;
  they are already released here and the owner discards their files.
  """
  def discovered(
        state,
        target,
        version,
        expected_group_versions,
        bound,
        edges,
        edges_digest \\ nil
      ) do
    with :ok <- admitting(state),
         {:ok, row} <- active_target(state, target) do
      if row.version !== version or not current_versions?(state, row, expected_group_versions) do
        requeue(state, target, row)
      else
        with :ok <- bound(state, row, bound),
             :ok <- edges(bound, edges, edges_digest) do
          bound = staged_bound(state, bound)

          if not row.dirty? and row.bound === bound and
               stored_versions?(row.memberships, expected_group_versions) do
            {:existing, state}
          else
            store_discovered(state, target, row, expected_group_versions, bound, edges)
          end
        end
      end
    end
  end

  defp edges(bound, edges, digest) when is_map(edges) and is_binary(digest) do
    if digest === bound.edges_digest,
      do: :ok,
      else: {:error, :changed_occurrence_collection}
  end

  defp edges(bound, edges, nil) when is_map(edges) do
    if Plan.edge_digest(edges) === bound.edges_digest,
      do: :ok,
      else: {:error, :changed_occurrence_collection}
  end

  defp edges(_bound, _edges, _digest), do: {:error, :changed_occurrence_collection}

  defp store_discovered(state, target, row, expected_group_versions, bound, edges) do
    with {:ok, membership_charge} <-
           updated_membership_charge(state, row.memberships, expected_group_versions),
         next_row = %{
           row
           | bound: bound,
             edges: edges,
             stale_bound: nil,
             membership_charge: membership_charge,
             dirty?: false,
             refreshing?: false,
             refresh_owner: nil
         },
         {:ok, delta} <- row_delta(state, row, next_row),
         {:ok, next} <-
           budget(
             state,
             %{dirty_count: state.dirty_count - if(row.dirty?, do: 1, else: 0)},
             delta
           ) do
      next_row = %{
        next_row
        | memberships: update_versions(row.memberships, expected_group_versions)
      }

      next = %{
        next
        | targets: Map.put(next.targets, target, next_row),
          dirty: Ring.delete(next.dirty, target)
      }

      with {:ok, next, released} <- release_superseded(next, superseded(row, bound), []),
           {:ok, next} <- rest(next, target, next_row),
           do: {:ok, next, released}
    end
  end

  defp staged_descriptor(state, descriptor) do
    plan = state.staged[descriptor.lexical_operation] || %{analysis_revision: nil}
    source = state.staged[descriptor.source_operation]

    %{
      descriptor
      | source_revision: source.source_revision,
        analysis_revision: plan.analysis_revision
    }
  end

  defp staged_bound(state, bound) do
    case state.staged[bound.operation] do
      %Plan{kind: :metadata} = plan ->
        %{
          bound
          | source_revision: plan.source_revision,
            analysis_revision: plan.analysis_revision,
            edges_digest: plan.edges_digest
        }

      %Plan{kind: :source} = plan ->
        %{bound | source_revision: plan.source_revision}
    end
  end

  @doc """
  Release the bound version that a superseded discovery of `target` staged
  under `prefix`, unless the target's record still references it. Returns the
  released plans; the owner discards their files.
  """
  def discard_bound(state, target, %{operation: operation}, prefix)
      when is_reference(operation) and is_binary(prefix) do
    with %{} = row <- state.targets[target],
         %Plan{kind: :metadata, path: path} <- state.staged[operation],
         true <- String.starts_with?(path, prefix),
         false <- operation in recorded(row) do
      release_superseded(state, [operation], [])
    else
      _ -> {:ok, state, []}
    end
  end

  def discard_bound(state, _target, _bound, _prefix), do: {:ok, state, []}

  defp recorded(%{resting: {_mode, _id, operation}}), do: [operation]
  defp recorded(row), do: [row.stale_bound, row.bound && row.bound.operation]

  defp stale_bound(%{bound: %{operation: operation}}), do: operation
  defp stale_bound(%{stale_bound: operation}), do: operation

  defp superseded(row, bound) do
    keep = [bound.operation, row.descriptor.source_operation, row.descriptor.lexical_operation]

    [row.stale_bound, row.bound && row.bound.operation]
    |> Enum.reject(&(is_nil(&1) or &1 in keep))
    |> Enum.uniq()
  end

  defp release_superseded(state, [], released), do: {:ok, state, released}

  defp release_superseded(state, [operation | rest], released) do
    case release(state, operation) do
      {:ok, plan, state} -> release_superseded(state, rest, [plan | released])
      {:error, :unstaged_write} -> release_superseded(state, rest, released)
      error -> error
    end
  end

  def invalidate(state, group_id, version) do
    with :ok <- admitting(state),
         :ok <- handle(group_id, state),
         :ok <- group_version(version, state) do
      group = Map.get(state.groups, group_id)

      case compare_version(group && group.version, version) do
        :same ->
          {:existing, state}

        :stale ->
          {:stale, state}

        :conflict ->
          {:error, :group_version_conflict}

        :new ->
          group = group || empty_group(version)
          cursor = group.cursor || %{after: -1, high_water: group.sequence - 1, version: version}
          next_group = %{group | version: version, cursor: cursor}
          pending = state.pending_fanouts + if(group.cursor, do: 0, else: 1)

          with {:ok, delta} <- group_delta(state, group_id, state.groups[group_id], next_group),
               {:ok, next} <-
                 budget(
                   state,
                   %{pending_fanouts: pending},
                   delta,
                   true,
                   {0, ring_growth(state.fanouts, group_id)}
                 ) do
            {:ok,
             %{
               next
               | groups: Map.put(next.groups, group_id, next_group),
                 fanouts: Ring.put(next.fanouts, group_id)
             }}
          end
      end
    end
  end

  @doc "Bound all fan-out member visits and target dispatches by limit; waiting is not done."
  def refresh_batch(state, limit, eligible \\ fn _target -> true end, owner \\ nil)

  def refresh_batch(state, limit, eligible, owner)
      when is_integer(limit) and limit > 0 and is_function(eligible, 1) do
    with :ok <- admitting(state), do: refresh(state, limit, [], 0, eligible, owner)
  end

  def refresh_batch(_state, _limit, _eligible, _owner), do: {:error, :invalid_batch_limit}

  @doc """
  What keeps an export that has no write pending from closing: how many steps a refresh
  has left, the groups that they are of, and the targets that succeeded unstaged. Each
  thing that a refresh can do leaves fewer steps, unless a group gets another version.
  `arrivals` counts what jobs brought of their own.
  """
  def unfinished(%{phase: :admitting, pending: pending} = state) when map_size(pending) == 0 do
    dirty = for {id, %{dirty?: true} = row} <- state.targets, do: {id, row}
    {unstaged, staged} = Enum.split_with(dirty, fn {_id, row} -> is_nil(row.descriptor) end)
    groups = for {_id, row} <- staged, {group, _membership} <- row.memberships, do: group

    %{
      left: steps(staged, state),
      rows: length(staged),
      arrivals: state.arrivals,
      groups: Enum.uniq(groups ++ Map.keys(state.fanouts.members)),
      unstaged: for({id, _row} <- unstaged, outcome(state, id) == :succeeded, do: id)
    }
  end

  def unfinished(_state), do: %{left: 0, groups: [], unstaged: []}

  # How often a refresh can leave no fewer steps because its group got another version.
  @version_rounds 2

  @doc """
  What `work` and the CSS `versions` of the run have over the `last` ones, or `nil` if no
  refresh advanced since. It advances when it leaves fewer steps. Another version starts
  the steps again, so it counts as an advance only a bounded number of times: once for
  each row if a result was committed. Only what jobs bring, or fewer steps than ever
  before, starts the count again, so the advances have an end.
  """
  def advanced(last, work, versions) do
    now = work |> Map.take([:arrivals, :left]) |> Map.merge(versions)

    cond do
      is_nil(last) or now.arrivals > last.arrivals or now.left < last.least ->
        Map.merge(now, %{least: now.left, rounds: 0})

      now.left < last.left ->
        Map.merge(now, %{least: last.least, rounds: last.rounds})

      now.epoch > last.epoch and last.rounds < rounds(now, last, work) ->
        Map.merge(now, %{least: last.least, rounds: last.rounds + 1})

      true ->
        nil
    end
  end

  defp rounds(%{commits: same}, %{commits: same}, _work), do: @version_rounds
  defp rounds(_now, _last, work), do: max(work.rows, @version_rounds)

  # A visit can make a clean row dirty, which adds two steps.
  @visit_steps 3

  defp steps(rows, state) do
    groups =
      for {_id, %{cursor: cursor} = group} when not is_nil(cursor) <- state.groups, do: group

    Enum.sum(Enum.map(rows, fn {_id, row} -> row_steps(row, state.groups) end)) +
      Enum.sum(Enum.map(groups, &fanout_steps/1))
  end

  # A refresh first records the versions that it has, and then what it found with them.
  defp row_steps(%{bound: nil} = row, groups) do
    current? =
      Enum.all?(row.memberships, fn {id, %{version: version}} ->
        groups[id].version === version
      end)

    if current?, do: 1, else: 2
  end

  defp row_steps(_row, _groups), do: 2

  # A version that came during a visit of all members starts another one.
  defp fanout_steps(%{cursor: cursor} = group) do
    left = members_left(:gb_trees.iterator_from(cursor.after + 1, group.members), cursor)
    again = if cursor.version === group.version, do: 0, else: 1 + visits(group.members)
    1 + @visit_steps * left + again
  end

  defp visits(members), do: @visit_steps * :gb_trees.size(members)

  defp members_left(iterator, cursor) do
    case :gb_trees.next(iterator) do
      {sequence, _id, iterator} when sequence <= cursor.high_water ->
        1 + members_left(iterator, cursor)

      _ ->
        0
    end
  end

  @doc """
  Ends the work of an export that failed, down to the `held` bytes that are still to be
  refunded. Its Manifest has what its status says.
  """
  def abandon(state, held) do
    %{
      state
      | targets: %{},
        groups: %{},
        staged: %{},
        pending: %{},
        prepaid: %{},
        dirty: Ring.new(),
        fanouts: Ring.new(),
        order: :gb_trees.empty(),
        dirty_count: 0,
        pending_fanouts: 0,
        unsettled: 0,
        unprepared: 0,
        descriptor_bytes: held,
        charged_bytes: 0,
        base_charge: 0
    }
  end

  def release_refresh(state, owner, selected) do
    with :ok <- admitting(state), do: release_selected(state, owner, selected, 16)
  end

  defp release_selected(state, _owner, [], _remaining), do: {:ok, state}

  defp release_selected(state, owner, [{id, version} | rest], remaining) when remaining > 0 do
    case state.targets[id] do
      %{dirty?: true, refreshing?: true, refresh_owner: ^owner, version: ^version} = row ->
        case requeue(state, id, row) do
          {:superseded, state} -> release_selected(state, owner, rest, remaining - 1)
          error -> error
        end

      _ ->
        release_selected(state, owner, rest, remaining - 1)
    end
  end

  defp release_selected(_state, _owner, _selected, _remaining),
    do: {:error, :invalid_batch_limit}

  def close(state, epoch, proof, %Job{kind: :finalize} = finalizer) do
    with :ok <- admitting(state),
         true <- epoch === state.epoch or {:error, :stale_epoch},
         :ok <- proof(state, proof),
         :ok <- same_run(state, finalizer) do
      if state.unsettled != 0 or state.dirty_count != 0 or state.pending_fanouts != 0 or
           map_size(state.pending) != 0 do
        {:busy, state}
      else
        job = %Job{id: finalizer.id, kind: :finalize, authority: finalizer.authority}
        pinned = Map.put(proof, :mutation_version, state.mutation_version)

        with {:ok, next} <-
               budget(state, %{phase: :preparing, close_proof: pinned, finalizer: job}, 0) do
          {:ok, proof.close_token, next}
        end
      end
    end
  end

  def close(_state, _epoch, _proof, _finalizer), do: {:error, :invalid_finalizer}

  @doc """
  Visit up to `limit` targets after `cursor` and register the Manifest
  interpretation and edges of each succeeded one, from its recorded bound version
  and edges. A target that needs no registration also counts as one visit.
  """
  def prepare(state, token, cursor, limit) when is_integer(limit) and limit > 0 do
    with :ok <- preparing(state, token),
         true <-
           is_nil(cursor) or (is_integer(cursor) and cursor >= -1 and cursor < state.sequence) or
             {:error, :invalid_cursor} do
      iterator = :gb_trees.iterator_from((cursor || -1) + 1, state.order)
      prepare_rows(state, iterator, limit, cursor)
    end
  end

  def prepare(_state, _token, _cursor, _limit), do: {:error, :invalid_batch_limit}

  defp prepare_rows(state, iterator, remaining, cursor) do
    case :gb_trees.next(iterator) do
      :none ->
        {:done, state}

      _next when remaining == 0 ->
        {:more, cursor, state}

      {sequence, id, next} ->
        row = state.targets[id]

        if row && outcome(state, id) == :succeeded do
          with {:ok, state} <- prepare_row(state, id, row),
               do: prepare_rows(state, next, remaining - 1, sequence)
        else
          prepare_rows(state, next, remaining - 1, sequence)
        end
    end
  end

  defp prepare_row(state, target, %{resting: {mode, id, operation}} = row),
    do: prepare_row(state, target, row, {mode, id, operation})

  defp prepare_row(state, target, %{bound: %{operation: operation}, descriptor: %{}} = row) do
    %{render_mode: mode, public_id: id} = row.descriptor
    prepare_row(state, target, row, {mode, id, operation})
  end

  defp prepare_row(_state, _target, _row), do: {:error, :unstaged_metadata}

  # The Manifest has all that a prepared target needs, so its row ends. Its place in
  # the order remains.
  defp prepare_row(state, target, %{edges: %{} = edges} = row, {mode, id, operation}) do
    with %Plan{} <- state.staged[operation] || {:error, :unstaged_metadata},
         {:ok, manifest} <- register(state, target, mode, id, operation, edges),
         {:ok, cost} <- row_cost(row, state),
         {:ok, next} <-
           budget(
             %{state | manifest: manifest},
             %{unprepared: state.unprepared - 1},
             @order_bytes - cost
           ),
         do: {:ok, %{next | targets: Map.delete(next.targets, target)}}
  end

  defp prepare_row(_state, _target, _row, _recorded), do: {:error, :unstaged_metadata}

  @doc "The targets that a `prepare/4` of `limit` after `cursor` visits."
  def sequenced(state, cursor, limit) do
    iterator = :gb_trees.iterator_from((cursor || -1) + 1, state.order)
    sequenced_targets(iterator, limit)
  end

  defp sequenced_targets(_iterator, 0), do: []

  defp sequenced_targets(iterator, remaining) do
    case :gb_trees.next(iterator) do
      :none -> []
      {_sequence, id, next} -> [id | sequenced_targets(next, remaining - 1)]
    end
  end

  @batch 64
  @batch_bytes 262_144
  @batch_visits 1_024

  @doc """
  The next sealed targets after `cursor`, in admission order, whose artifacts the
  finalizer takes together, as `{:ok, targets, next, bytes}`. `next` is the cursor
  of the rest, if there is one. `bytes` copy the batch's `payload/2`, and are
  measured from the retained records before anything is built. The state of a
  batch is one that `seal/2` would accept, or has sealed.
  """
  def batch(state, cursor, limit) do
    with :ok <- sealed_or_sealable(state),
         {:ok, bytes} <-
           Manifest.snapshot_bytes(state.manifest, state.close_proof.seal_token, limit),
         {:ok, payload} <- Retained.copy_bytes(%{snapshot: nil, staged: %{}}, limit) do
      iterator = :gb_trees.iterator_from((cursor || -1) + 1, state.order)
      take_batch(state, iterator, {[], cursor, bytes + payload, @batch_visits}, limit)
    end
  end

  defp sealed_or_sealable(%{phase: :sealed}), do: :ok
  defp sealed_or_sealable(state), do: sealable(state, state.close_proof.close_token)

  defp take_batch(state, iterator, {targets, cursor, bytes, visits}, limit) do
    case :gb_trees.next(iterator) do
      :none ->
        {:ok, Enum.reverse(targets), nil, bytes}

      _next when visits == 0 or length(targets) == @batch or bytes > @batch_bytes ->
        {:ok, Enum.reverse(targets), cursor, bytes}

      {sequence, target, next} ->
        case target_bytes(state, target, limit - bytes) do
          {:ok, nil} ->
            take_batch(state, next, {targets, sequence, bytes, visits - 1}, limit)

          {:ok, more} ->
            batch = {[target | targets], sequence, bytes + more, visits - 1}
            take_batch(state, next, batch, limit)

          # A target that does not fit beside others has a batch of its own.
          _error when targets != [] ->
            {:ok, Enum.reverse(targets), cursor, bytes}

          error ->
            error
        end
    end
  end

  # A target that did not succeed has no artifact.
  defp target_bytes(state, target, limit) do
    with :succeeded <- outcome(state, target),
         {:ok, bytes} <- Manifest.artifact_bytes(state.manifest, target, limit) do
      plan_bytes(state, handles(state, target), bytes, limit)
    else
      {:error, _reason} = error -> error
      _outcome -> {:ok, nil}
    end
  end

  defp handles(state, target) do
    representation = state.manifest.targets[target].representation_id
    source = state.manifest.responses[representation].source_handle
    [source, state.manifest.interpretations[target].analysis_handle]
  end

  defp plan_bytes(_state, _handles, bytes, limit) when bytes > limit,
    do: {:error, {:limit, :max_retained_bytes}}

  defp plan_bytes(_state, [], bytes, _limit), do: {:ok, bytes}

  defp plan_bytes(state, [handle | handles], bytes, limit) do
    case state.staged do
      %{^handle => plan} ->
        with {:ok, key} <- Retained.copy_bytes(handle, limit),
             {:ok, plan} <- Retained.copy_bytes(plan, limit) do
          entry = Retained.entry_bytes(2 * @batch)
          plan_bytes(state, handles, bytes + key + plan + entry, limit)
        end

      _ ->
        plan_bytes(state, handles, bytes, limit)
    end
  end

  @doc "The finalizer's copy of a batch: its snapshot, and the plans of its files."
  def payload(%{phase: :sealed} = state, targets) do
    handles = Enum.flat_map(targets, &handles(state, &1))
    snapshot = Manifest.snapshot(state.manifest, targets)
    %{snapshot: snapshot, staged: Map.take(state.staged, handles)}
  end

  defp sealable(state, token) do
    with :ok <- preparing(state, token),
         true <- state.unprepared == 0 or {:error, :pending_preparation},
         true <- map_size(state.pending) == 0 or {:error, :pending_io},
         do: Manifest.sealable(state.manifest, state.epoch, state.close_proof.seal_token)
  end

  @doc "Call only inside the owner's atomic admission/quiescence transition."
  def seal(state, token) do
    with :ok <- sealable(state, token),
         {:ok, manifest} <-
           Manifest.seal(state.manifest, state.epoch, state.close_proof.seal_token),
         do: budget(%{state | manifest: manifest}, %{phase: :sealed}, 0)
  end

  @doc "Revoke only after the owner closes every prepared filesystem gate."
  def terminate(state, %Outcome{status: status} = outcome)
      when status in [:cancelled, :failed, :limited] do
    result =
      if status == :cancelled,
        do: Manifest.cancel(state.manifest),
        else: Manifest.fail(state.manifest, status)

    with {:ok, manifest} <- result,
         do: {:ok, %{state | manifest: manifest, finalizer_outcome: outcome, phase: :terminal}}
  end

  defp refresh(state, 0, ids, visited, _eligible, _owner), do: refresh_result(state, ids, visited)

  defp refresh(state, remaining, ids, visited, eligible, owner) do
    case Ring.take(state.fanouts) do
      {:ok, group_id, ring} ->
        case advance_group(%{state | fanouts: ring}, group_id) do
          {:ok, next} -> refresh(next, remaining - 1, ids, visited + 1, eligible, owner)
          error -> error
        end

      :empty ->
        case Ring.take(state.dirty) do
          :empty ->
            refresh_result(state, ids, visited)

          {:ok, id, ring} ->
            row = state.targets[id]

            if is_nil(row.descriptor) or not active?(state, id) or not eligible.(id) do
              with {:ok, next} <- budget(state, %{}, 0) do
                refresh(%{next | dirty: ring}, remaining - 1, ids, visited + 1, eligible, owner)
              end
            else
              next_row = %{row | refreshing?: true, refresh_owner: owner}

              with {:ok, delta} <- row_delta(state, row, next_row),
                   {:ok, next} <- budget(state, %{}, delta) do
                refresh(
                  %{next | dirty: ring, targets: Map.put(next.targets, id, next_row)},
                  remaining - 1,
                  [id | ids],
                  visited + 1,
                  eligible,
                  owner
                )
              end
            end
        end
    end
  end

  defp refresh_result(state, ids, visited) do
    cond do
      ids != [] or visited != 0 -> {:ok, Enum.reverse(ids), visited, state}
      state.dirty_count != 0 or state.pending_fanouts != 0 -> {:waiting, state}
      true -> {:done, state}
    end
  end

  defp advance_group(state, id) do
    group = state.groups[id]
    cursor = group.cursor
    member = :gb_trees.next(:gb_trees.iterator_from(cursor.after + 1, group.members))

    case member do
      {sequence, target_id, _iterator} when sequence <= cursor.high_water ->
        row = state.targets[target_id]

        needs_refresh? =
          active?(state, target_id) and
            (is_nil(row.bound) or row.memberships[id].version !== group.version)

        next_row =
          if needs_refresh?,
            do: taken_over(row),
            else: row

        next_group = %{group | cursor: %{cursor | after: sequence}}
        dirty_count = state.dirty_count + if(next_row.dirty? and not row.dirty?, do: 1, else: 0)

        with {:ok, row_delta} <- row_delta(state, row, next_row),
             {:ok, group_delta} <- group_delta(state, id, group, next_group),
             {:ok, next} <-
               budget(
                 state,
                 %{dirty_count: dirty_count},
                 row_delta + group_delta,
                 true,
                 {if(needs_refresh?, do: ring_growth(state.dirty, target_id), else: 0), 1}
               ) do
          {:ok,
           %{
             next
             | groups: Map.put(next.groups, id, next_group),
               targets: Map.put(next.targets, target_id, next_row),
               dirty: if(needs_refresh?, do: Ring.put(next.dirty, target_id), else: next.dirty),
               fanouts: Ring.put(next.fanouts, id)
           }}
        end

      _ ->
        restart? = cursor.version !== group.version

        next_cursor =
          if restart?,
            do: %{after: -1, high_water: group.sequence - 1, version: group.version},
            else: nil

        next_group = %{group | cursor: next_cursor}

        with {:ok, delta} <- group_delta(state, id, group, next_group),
             {:ok, next} <-
               budget(
                 state,
                 %{pending_fanouts: state.pending_fanouts - if(restart?, do: 0, else: 1)},
                 delta,
                 true,
                 {0, if(restart?, do: 1, else: 0)}
               ) do
          {:ok,
           %{
             next
             | groups: Map.put(next.groups, id, next_group),
               fanouts: if(restart?, do: Ring.put(next.fanouts, id), else: next.fanouts)
           }}
        end
    end
  end

  # The refresh that loses the row can be writing its version, under the version's name.
  defp taken_over(%{refreshing?: true} = row),
    do: %{row | refreshing?: false, refresh_owner: nil, version: row.version + 1}

  defp taken_over(row), do: %{row | dirty?: true}

  defp requeue(state, id, row) do
    if row.dirty? and Map.has_key?(state.dirty.members, id) and not row.refreshing? do
      {:superseded, state}
    else
      next_row = %{row | dirty?: true, refreshing?: false, refresh_owner: nil}

      with {:ok, delta} <- row_delta(state, row, next_row),
           {:ok, next} <-
             budget(
               state,
               %{dirty_count: state.dirty_count + if(row.dirty?, do: 0, else: 1)},
               delta,
               true,
               {ring_growth(state.dirty, id), 0}
             ) do
        {:superseded,
         %{next | targets: Map.put(next.targets, id, next_row), dirty: Ring.put(next.dirty, id)}}
      end
    end
  end

  defp descriptor(state, target, descriptor)
       when is_map(descriptor) and map_size(descriptor) == 6 do
    with true <-
           Enum.sort(Map.keys(descriptor)) == Enum.sort(@descriptor_keys) or
             {:error, :invalid_descriptor},
         true <- descriptor.render_mode in [:copy, :rewrite] or {:error, :invalid_descriptor},
         true <-
           (is_reference(descriptor.source_operation) and is_reference(descriptor.source_revision)) or
             {:error, :invalid_descriptor},
         %Plan{kind: :source, source_revision: revision} <-
           state.staged[descriptor.source_operation],
         true <- revision === descriptor.source_revision or {:error, :source_revision_mismatch},
         :ok <- canonical_response(state, target, descriptor),
         true <-
           Crawler.Export.Paths.public_id?(descriptor.public_id) or {:error, :invalid_public_id} do
      case descriptor.render_mode do
        :copy ->
          if is_nil(descriptor.lexical_operation) and is_nil(descriptor.analysis_revision),
            do: :ok,
            else: {:error, :copy_has_analysis}

        :rewrite ->
          case state.staged[descriptor.lexical_operation] do
            %Plan{
              kind: :metadata,
              source_revision: ^revision,
              analysis_revision: analysis,
              source_digest: digest
            }
            when analysis === descriptor.analysis_revision ->
              if digest === state.staged[descriptor.source_operation].digest,
                do: :ok,
                else: {:error, :source_digest_mismatch}

            _ ->
              {:error, :unstaged_lexical_metadata}
          end
      end
    else
      nil -> {:error, :unstaged_source}
      %Plan{} -> {:error, :unstaged_source}
      error -> error
    end
  end

  defp descriptor(_state, _target, _descriptor), do: {:error, :invalid_descriptor}

  defp canonical_response(state, target, descriptor) do
    representation = state.manifest.targets[target].representation_id

    case state.manifest.responses[representation] do
      %{source_handle: operation, source_revision: revision}
      when operation === descriptor.source_operation and revision === descriptor.source_revision ->
        :ok

      nil ->
        {:error, :missing_target_response}

      _response ->
        {:error, :target_source_mismatch}
    end
  end

  defp bound(state, row, bound) when is_map(bound) and map_size(bound) == 5 do
    with true <- Enum.sort(Map.keys(bound)) == Enum.sort(@bound_keys) or {:error, :invalid_bound},
         true <- is_reference(bound.operation) or {:error, :invalid_bound},
         true <- not is_nil(row.descriptor) or {:error, :missing_candidate},
         true <-
           (bound.source_revision === row.descriptor.source_revision and
              bound.analysis_revision === row.descriptor.analysis_revision) or
             {:error, :lexical_revision_changed},
         true <-
           (is_binary(bound.edges_digest) and byte_size(bound.edges_digest) == 32) or
             {:error, :invalid_bound},
         %Plan{} = plan <- state.staged[bound.operation] do
      case row.descriptor.render_mode do
        :copy ->
          if bound.operation === row.descriptor.source_operation and is_nil(bound.css_stamp) and
               bound.edges_digest == Plan.empty_edge_digest(),
             do: :ok,
             else: {:error, :invalid_copy_bound}

        :rewrite ->
          if plan.kind == :metadata and plan.source_revision === bound.source_revision and
               plan.analysis_revision === bound.analysis_revision and
               plan.css_revision === bound.css_stamp and
               plan.edges_digest === bound.edges_digest and
               plan.source_digest === state.staged[row.descriptor.source_operation].digest,
             do: :ok,
             else: {:error, :changed_occurrence_collection}
      end
    else
      nil -> {:error, :unstaged_bound_metadata}
      error -> error
    end
  end

  defp bound(_state, _row, _bound), do: {:error, :invalid_bound}

  defp register(state, target, :copy, id, _operation, edges) when map_size(edges) == 0 do
    representation = state.manifest.targets[target].representation_id

    with %{source_revision: revision} <- state.manifest.responses[representation],
         {:ok, manifest} <-
           Manifest.put_interpretation(state.manifest, target, %{
             public_id: id,
             source_revision: revision,
             render_mode: :copy
           }),
         do: Manifest.put_edges(manifest, target, edges)
  end

  defp register(state, target, :rewrite, id, operation, edges) do
    metadata = state.staged[operation]

    with {:ok, manifest} <-
           Manifest.put_interpretation(state.manifest, target, %{
             public_id: id,
             source_revision: metadata.source_revision,
             render_mode: :rewrite,
             analysis_revision: metadata.analysis_revision,
             analysis_handle: operation
           }),
         do: Manifest.put_edges(manifest, target, edges)
  end

  defp register(_state, _target, _mode, _id, _operation, _edges),
    do: {:error, :invalid_preparation}

  defp membership_versions(state, memberships) when is_map(memberships) do
    Enum.reduce_while(memberships, :ok, fn {id, version}, :ok ->
      with :ok <- handle(id, state),
           :ok <- group_version(version, state),
           true <-
             is_nil(state.groups[id]) or state.groups[id].version === version or
               {:error, :stale_group_version} do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp membership_versions(_state, _memberships), do: {:error, :invalid_memberships}

  defp candidate_preflight(state, id, row, descriptor, memberships) do
    if row.descriptor === descriptor and versions(row.memberships) === memberships do
      :ok
    else
      result =
        Enum.reduce_while(memberships, {:ok, 0, 0}, fn {group_id, version},
                                                       {:ok, association_cost, group_cost} ->
          membership_preflight(state, row, group_id, version, association_cost, group_cost)
        end)

      with {:ok, association_cost, group_cost} <- result,
           header = %{
             row
             | descriptor: descriptor,
               bound: nil,
               dirty?: true,
               refreshing?: false,
               version: row.version + 1,
               membership_charge: association_cost
           },
           {:ok, delta} <- row_delta(state, row, header),
           {:ok, _prepaid} <-
             budget(
               state,
               %{dirty_count: state.dirty_count + if(row.dirty?, do: 0, else: 1)},
               delta + group_cost,
               true,
               {ring_growth(state.dirty, id), 0}
             ) do
        :ok
      end
    end
  end

  defp membership_preflight(state, row, group_id, version, association_cost, group_cost) do
    old = row.memberships[group_id]
    group = state.groups[group_id]
    sequence = if old, do: old.sequence, else: if(group, do: group.sequence, else: 0)

    proposed_group =
      if group,
        do: %{group | sequence: group.sequence + if(old, do: 0, else: 1)},
        else: %{empty_group(version) | sequence: 1}

    with {:ok, association} <-
           measured(%{group_id => %{sequence: sequence, version: version}}, state, 0),
         {:ok, delta} <- group_delta(state, group_id, group, proposed_group) do
      {:cont, {:ok, association_cost + association, group_cost + delta}}
    else
      error -> {:halt, error}
    end
  end

  defp membership_rows(state, row, versions) do
    Enum.reduce(versions, {%{}, %{}}, fn {id, version}, {memberships, additions} ->
      old = row.memberships[id]

      sequence = membership_sequence(state, id, old)

      {Map.put(memberships, id, %{sequence: sequence, version: version}),
       if(old, do: additions, else: Map.put(additions, id, sequence))}
    end)
  end

  defp membership_sequence(state, id, old) do
    if old,
      do: old.sequence,
      else: if(state.groups[id], do: state.groups[id].sequence, else: 0)
  end

  defp remove_memberships(groups, old, current) do
    Enum.reduce(old, groups, fn {id, membership}, acc ->
      if Map.has_key?(current, id),
        do: acc,
        else:
          Map.update!(
            acc,
            id,
            &%{&1 | members: :gb_trees.delete(membership.sequence, &1.members)}
          )
    end)
  end

  defp add_memberships(groups, target, memberships, versions, additions) do
    Enum.reduce(memberships, groups, fn {id, _membership}, acc ->
      group = Map.get(acc, id) || empty_group(versions[id])

      case Map.fetch(additions, id) do
        {:ok, sequence} ->
          Map.put(acc, id, %{
            group
            | sequence: sequence + 1,
              members: :gb_trees.insert(sequence, target, group.members)
          })

        :error ->
          acc
      end
    end)
  end

  defp membership_group_delta(state, memberships, additions) do
    Enum.reduce_while(memberships, {:ok, 0}, fn {id, version}, {:ok, cost} ->
      membership_group_cost(state, id, version, additions, cost)
    end)
  end

  defp membership_group_cost(state, id, version, additions, cost) do
    if Map.has_key?(state.groups, id) do
      group = state.groups[id]

      next_group =
        if Map.has_key?(additions, id), do: %{group | sequence: group.sequence + 1}, else: group

      case group_delta(state, id, group, next_group) do
        {:ok, next} -> {:cont, {:ok, cost + next}}
        error -> {:halt, error}
      end
    else
      case group_cost(state, id, empty_group(version)) do
        {:ok, next} -> {:cont, {:ok, cost + next}}
        error -> {:halt, error}
      end
    end
  end

  defp empty_group(version),
    do: %{version: version, members: :gb_trees.empty(), sequence: 0, cursor: nil}

  defp versions(memberships), do: Map.new(memberships, fn {id, row} -> {id, row.version} end)

  defp stored_versions?(memberships, versions) do
    map_size(memberships) == map_size(versions) and
      Enum.all?(memberships, fn {id, row} -> Map.get(versions, id) === row.version end)
  end

  defp updated_membership_charge(state, memberships, versions) do
    with {:ok, empty} <- measured(%{}, state, 0) do
      Enum.reduce_while(memberships, {:ok, empty}, fn {id, row}, {:ok, cost} ->
        # A pair's tuple header has the same tariff as one map entry.
        entry = {id, %{sequence: row.sequence, version: Map.fetch!(versions, id)}}

        with {:ok, entry_cost} <- measured(entry, state, 0),
             true <- cost + entry_cost <= state.manifest.limits.max_manifest_bytes do
          {:cont, {:ok, cost + entry_cost}}
        else
          _ -> {:halt, {:error, {:limit, :max_manifest_bytes}}}
        end
      end)
    end
  end

  defp update_versions(memberships, versions),
    do: Map.new(memberships, fn {id, row} -> {id, %{row | version: versions[id]}} end)

  defp current_versions?(state, row, versions) when is_map(versions) do
    map_size(versions) == map_size(row.memberships) and
      Enum.all?(row.memberships, fn {id, _} ->
        Map.has_key?(versions, id) and state.groups[id].version === versions[id]
      end)
  end

  defp current_versions?(_state, _row, _versions), do: false

  defp group_version(%{serial: serial, revision: revision} = version, state)
       when map_size(version) == 2 and is_integer(serial) and serial >= 0,
       do: handle(revision, state)

  defp group_version(_version, _state), do: {:error, :invalid_group_version}
  defp compare_version(nil, _version), do: :new

  defp compare_version(old, new) do
    cond do
      new.serial < old.serial -> :stale
      new.serial > old.serial -> :new
      new.revision === old.revision -> :same
      true -> :conflict
    end
  end

  defp same_lexical(nil, _descriptor), do: :ok

  defp same_lexical(old, new) do
    if old.source_revision === new.source_revision and
         old.analysis_revision === new.analysis_revision and
         old.render_mode === new.render_mode and old.public_id === new.public_id,
       do: :ok,
       else: {:error, :lexical_revision_changed}
  end

  defp proof(state, proof) when is_map(proof) and map_size(proof) in [4, 5] do
    required = [:close_token, :seal_token, :owner_css_epoch, :quiescent?]

    with true <-
           (Enum.all?(required, &Map.has_key?(proof, &1)) and
              Enum.all?(Map.keys(proof), &(&1 in (required ++ [:expected_mutation_version])))) or
             {:error, :invalid_close_proof},
         true <-
           (is_reference(proof.close_token) and is_reference(proof.seal_token) and
              proof.quiescent? === true) or {:error, :invalid_close_proof},
         :ok <- handle(proof.owner_css_epoch, state),
         true <-
           not Map.has_key?(proof, :expected_mutation_version) or
             proof.expected_mutation_version === state.mutation_version or
             {:error, :stale_mutation_version},
         do: :ok
  end

  defp proof(_state, _proof), do: {:error, :invalid_close_proof}

  defp same_run(state, %Job{id: id, authority: {scope, generation, _queue}})
       when is_reference(id),
       do: if(state.run === {scope, generation}, do: :ok, else: {:error, :stale_run})

  defp same_run(_state, _job), do: {:error, :invalid_finalizer}
  defp admitting(%{phase: :admitting}), do: :ok
  defp admitting(_state), do: {:error, :closed_export}

  defp preparing(
         %{
           phase: :preparing,
           mutation_version: version,
           close_proof: %{close_token: token, mutation_version: version}
         },
         token
       ),
       do: :ok

  defp preparing(_state, _token), do: {:error, :stale_close}

  defp active_target(state, id) do
    with true <- is_map_key(state.manifest.targets, id) or {:error, :unknown_target},
         true <- active?(state, id) or {:error, :inactive_target},
         %{resting: nil} = row <- state.targets[id] || {:error, :unknown_target} do
      {:ok, row}
    else
      %{} -> {:error, :inactive_target}
      error -> error
    end
  end

  defp active?(state, id), do: outcome(state, id) in [nil, :succeeded]
  defp outcome(state, id), do: state.manifest.targets[id].outcome

  defp handle(value, state) do
    if not is_nil(value) do
      measured_handle(value, state)
    else
      {:error, :invalid_handle}
    end
  end

  defp measured_handle(value, state) do
    case Plan.measure(value, state.manifest.limits.max_manifest_bytes) do
      {:ok, _cost} -> if opaque?(value), do: :ok, else: {:error, :invalid_handle}
      _ -> {:error, :invalid_handle}
    end
  end

  defp opaque?(value)
       when is_reference(value) or is_binary(value) or is_atom(value) or is_integer(value),
       do: true

  defp opaque?(value) when is_tuple(value), do: opaque_tuple?(value, 0)
  defp opaque?(_value), do: false

  defp opaque_tuple?(value, index) when index == tuple_size(value), do: true

  defp opaque_tuple?(value, index),
    do: opaque?(elem(value, index)) and opaque_tuple?(value, index + 1)

  defp row_cost(nil, _state), do: {:ok, 0}

  # The Manifest's record of the target pays for its ID.
  defp row_cost(row, state) do
    limit = state.manifest.limits.max_manifest_bytes

    with {:ok, header} <- Plan.entry(nil, row, limit, @row_parts),
         {:ok, descriptor} <- fields(row.descriptor, limit, @descriptor_shared),
         {:ok, bound} <- fields(row.bound, limit, @bound_shared),
         {:ok, edges} <- Plan.measure(row.edges, limit) do
      {:ok, @row_overhead + header + descriptor + bound + edges + row.membership_charge}
    else
      _ -> {:error, {:limit, :max_manifest_bytes}}
    end
  end

  defp fields(nil, _limit, _shared), do: {:ok, 0}
  defp fields(record, limit, shared), do: Plan.entry(nil, record, limit, shared)

  defp row_delta(state, old, new) do
    with {:ok, before} <- row_cost(old, state),
         {:ok, after_cost} <- row_cost(new, state),
         do: {:ok, after_cost - before}
  end

  defp group_cost(state, id, group),
    do: measured({id, Map.drop(group, [:members])}, state, @group_overhead)

  defp group_delta(state, id, old, new) do
    with {:ok, before} <- if(is_nil(old), do: {:ok, 0}, else: group_cost(state, id, old)),
         {:ok, after_cost} <- group_cost(state, id, new),
         do: {:ok, after_cost - before}
  end

  defp measured(term, state, overhead) do
    case Plan.measure(term, state.manifest.limits.max_manifest_bytes) do
      {:ok, cost} -> {:ok, overhead + cost}
      {:error, _reason} -> {:error, {:limit, :max_manifest_bytes}}
    end
  end

  defp budget(state, fields, record_delta, mutate? \\ true, ring_growth \\ {0, 0}) do
    increment? =
      mutate? and state.phase == :admitting and Map.get(fields, :phase, :admitting) == :admitting

    fields =
      if increment?,
        do: Map.put(fields, :mutation_version, state.mutation_version + 1),
        else: fields

    scalars =
      Map.merge(
        Map.take(state, [
          :phase,
          :sequence,
          :dirty_count,
          :pending_fanouts,
          :unsettled,
          :unprepared,
          :mutation_version,
          :close_proof
        ]),
        Map.drop(fields, [:finalizer])
      )

    {dirty_growth, fanout_growth} = ring_growth

    scalars =
      Map.merge(scalars, %{
        dirty_sequence: state.dirty.sequence + dirty_growth,
        fanout_sequence: state.fanouts.sequence + fanout_growth
      })

    # Finalizer authority includes the owner's queue PID; only its fixed projection is retained.
    finalizer = Map.get(fields, :finalizer, state.finalizer)
    job_cost = if finalizer, do: 8 * :erlang.external_size(finalizer), else: 0

    with {:ok, base} <- scalar_base(scalars, state),
         base = base + job_cost,
         charge = state.charged_bytes + record_delta + base - state.base_charge,
         next = %{
           state
           | descriptor_bytes: state.descriptor_bytes + charge - state.charged_bytes,
             charged_bytes: charge,
             base_charge: base
         },
         :ok <- aggregate_bound(next) do
      {:ok, struct!(next, fields)}
    end
  end

  defp scalar_base(scalars, state) do
    if fast_scalars?(scalars) do
      extra = if is_reference(scalars.close_proof), do: 40, else: 0
      cost = Plan.scalar_counters_bytes(10, 8, @counter) + extra

      if cost <= state.manifest.limits.max_manifest_bytes,
        do: {:ok, 4096 + cost},
        else: {:error, {:limit, :max_manifest_bytes}}
    else
      measured(counters(scalars), state, 4096)
    end
  end

  defp fast_scalars?(
         %{
           phase: phase,
           sequence: seq,
           dirty_count: dc,
           pending_fanouts: pf,
           unsettled: un,
           unprepared: up,
           mutation_version: mv,
           close_proof: cp,
           dirty_sequence: ds,
           fanout_sequence: fs
         } = scalars
       )
       when map_size(scalars) == 10 and is_atom(phase) and is_integer(seq) and is_integer(dc) and
              is_integer(pf) and is_integer(un) and is_integer(up) and is_integer(mv) and
              is_integer(ds) and is_integer(fs) and (is_nil(cp) or is_reference(cp)),
       do: true

  defp fast_scalars?(_scalars), do: false

  defp counters(scalars) do
    Map.new(scalars, fn
      {key, value} when is_integer(value) -> {key, @counter}
      pair -> pair
    end)
  end

  defp ring_growth(ring, id), do: if(Map.has_key?(ring.members, id), do: 0, else: 1)

  # The Manifest's record of the write pays for its operation and its path, and a
  # resting target's source for what its analysis has from it.
  defp plan_cost(state, plan) do
    limit = state.manifest.limits.max_manifest_bytes
    rests? = plan.kind == :metadata and is_nil(plan.edges_digest)
    shared = if rests?, do: [:path | @rest_shared], else: [:path]

    case Plan.entry(nil, plan, limit, shared) do
      {:ok, cost} -> {:ok, cost}
      {:error, _reason} -> {:error, {:limit, :max_manifest_bytes}}
    end
  end

  defp change(state, {:ok, manifest}) do
    next = %{state | manifest: manifest}
    with :ok <- aggregate_bound(next), do: {:ok, next}
  end

  defp change(_state, error), do: error

  defp open(state, epoch) do
    with :ok <- matching_epoch(state, epoch),
         true <- state.manifest.state == :admitting or {:error, :closed_export},
         do: :ok
  end

  defp matching_epoch(state, epoch),
    do: if(state.epoch === epoch, do: :ok, else: {:error, :stale_epoch})

  defp aggregate_bound(state) do
    if state.manifest.metadata_bytes + state.descriptor_bytes <=
         state.manifest.limits.max_manifest_bytes,
       do: :ok,
       else: {:error, {:limit, :max_manifest_bytes}}
  end
end

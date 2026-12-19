defmodule Crawler.Export.StagedIO do
  @moduledoc false
  # Bounded private staging plans, encodings and verified reads. Call from a
  # funded producer or finalizer.
  #
  # Plans contain descriptors and the digest of their file, never payloads. A
  # metadata file has its trusted budget capsules, which the digest pins. The
  # owner must reserve Resources credit before sending any backing to a worker.
  # `Funding.validate/4` validates that reservation against the real ledger. At
  # use time, the worker checks the existing protected Authority grant and
  # execution lease. Plans and funding tokens are trusted internal capabilities,
  # not public input. The owner freezes receipt capacities while a Funding token
  # is live. A receipt commit or role change requires a new token; Authority
  # fences grants and leases, not capacity changes. Funding never claims a fresh
  # ledger read at use time.
  #
  # Metadata is one uncompressed ETF per staging. It omits the root source binary,
  # which replay re-attaches from the staged source file after verifying its size
  # and digest. The plan is computed once; `encode/5` checks the encoded size
  # against it. The expanded structural tariff of the complete bundle (including
  # the re-attached source) is calculated before encoding, without assuming term
  # sharing. Replay replaces the ended producer's retained allocation charge; it
  # preserves counts, caps, and peak history. Encoded backing and the expanded
  # replacement overlap in one prepaid reservation. These are conservative
  # accounting tariffs, not VM heap measures. The owner must end the producer
  # lifetime before using `replay/3`. A replay capsule needs fresh overlap credit,
  # not the historical producer receipts. Retained credit pays existing
  # structures, backing credit proves borrowed root bytes, and overlap credit pays
  # incremental allocations; the roles never pool. Replay validates both
  # collections, then drops the decoded original collection before render. Its
  # immutable disk copy remains.

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Export.Filesystem
  alias Crawler.Export.Manifest
  alias Crawler.Export.Paths
  alias Crawler.Export.Plan
  alias Crawler.Store.Funding

  def credit_spec(%Funding{} = funding),
    do: Map.take(funding, [:retained, :backing, :overlap, :unavailable])

  @doc "Check incremental workspace only; borrowed backing never funds copies."
  def authorized(%Funding{holder: holder} = funding, bytes)
      when is_integer(bytes) and bytes >= 0 do
    with true <- holder == self() or {:error, :wrong_holder},
         :ok <- Funding.current(funding),
         true <- bytes <= funding.overlap_capacity or {:error, {:limit, :receipt_capacity}} do
      :ok
    end
  end

  defp producer_authorized(funding, plan, budget) do
    with :ok <- authorized(funding, plan.bytes),
         true <- funding.unavailable == plan.unavailable or {:error, :funding_lineage_mismatch},
         true <- budget.retained >= plan.unavailable or {:error, :invalid_lineage},
         true <-
           funding.retained_capacity >= budget.retained - plan.unavailable or
             {:error, {:limit, :retained_capacity}},
         :ok <- root_authorized(funding, plan.root_ownership, plan.root_bytes) do
      :ok
    end
  end

  defp root_authorized(funding, :borrowed, bytes) do
    if funding.backing_capacity >= bytes,
      do: :ok,
      else: {:error, {:limit, :backing_capacity}}
  end

  defp root_authorized(funding, :retained, bytes) do
    if funding.retained_capacity >= bytes,
      do: :ok,
      else: {:error, {:limit, :retained_capacity}}
  end

  def plan_source(path, bytes, source_revision, root_ownership)
      when is_binary(bytes) and is_reference(source_revision) and
             root_ownership in [:borrowed, :retained] do
    with {:ok, plan} <- plan_bytes(:archive, path, bytes) do
      {:ok,
       %{
         plan
         | kind: :source,
           area: :source,
           source_revision: source_revision,
           root_ownership: root_ownership,
           root_bytes: :binary.referenced_byte_size(bytes)
       }}
    end
  end

  def plan_bytes(:archive, path, bytes) when is_binary(bytes) do
    if Paths.relative_file?(path) do
      digest = :crypto.hash(:sha256, bytes)

      {:ok,
       %Plan{
         kind: :archive,
         area: :archive,
         path: path,
         bytes: byte_size(bytes),
         digest: digest
       }}
    else
      {:error, :invalid_path}
    end
  end

  def plan_metadata(
        path,
        source,
        analysis,
        original,
        bound,
        css_revision,
        lineage,
        edges_digest \\ nil
      )

  def plan_metadata(
        path,
        %Plan{kind: :source} = source,
        %Analysis{} = analysis,
        original,
        bound,
        css_revision,
        %{unavailable: unavailable, root: root_ownership} = lineage,
        edges_digest
      )
      when is_integer(unavailable) and unavailable >= 0 and
             root_ownership in [:borrowed, :retained] and map_size(lineage) == 2 do
    with true <- Paths.relative_file?(path) or {:error, :invalid_path},
         true <-
           (source.digest === source_digest(analysis) and
              source.bytes == byte_size(root_source(analysis))) or
             {:error, :source_revision_mismatch},
         {:ok, _} <- Analysis.continuation_budget(analysis, original),
         {:ok, budget} <-
           Analysis.continuation_budget(%{analysis | budget: original.budget}, bound),
         true <-
           same_bindings?(original.occurrences, bound.occurrences) or
             {:error, :changed_occurrence_collection},
         true <- budget.retained >= unavailable or {:error, :invalid_lineage},
         true <-
           root_ownership != :retained or
             budget.retained - unavailable >= root_bytes(analysis) or {:error, :invalid_lineage},
         bundle =
           bundle(analysis, original, bound, css_revision, source.source_revision, lineage),
         {:ok, decoded_bytes} <- Plan.measure(bundle, budget.limit),
         bytes = :erlang.external_size(strip(bundle)),
         {:ok, _} <- Budget.reserve(budget, bytes),
         replacement = decoded_bytes + bytes,
         {:ok, empty} <- Budget.refund(budget, budget.retained - unavailable),
         {:ok, _} <- Budget.reserve(empty, replacement + 1),
         {:ok, edges_digest} <- resolved_edges_digest(bound, analysis.revision, edges_digest) do
      {:ok,
       %Plan{
         kind: :metadata,
         area: :metadata,
         path: path,
         bytes: bytes,
         digest: nil,
         source_revision: source.source_revision,
         source_digest: source.digest,
         source_path: source.path,
         source_bytes: source.bytes,
         analysis_revision: analysis.revision,
         css_revision: css_revision,
         limit: budget.limit,
         occurrences: budget.counts.occurrences,
         read_capacity: replacement,
         edges_digest: edges_digest,
         unavailable: unavailable,
         root_ownership: root_ownership,
         root_bytes: root_bytes(analysis)
       }}
    end
  end

  def plan_metadata(_path, _source, _analysis, _original, _bound, _css, _lineage, _edges_digest),
    do: {:error, :invalid_lineage}

  defp resolved_edges_digest(_bound, _revision, digest)
       when is_binary(digest) and byte_size(digest) == 32,
       do: {:ok, digest}

  defp resolved_edges_digest(bound, revision, _digest) do
    with {:ok, edges} <- Manifest.edges(bound.occurrences, revision),
         do: {:ok, Plan.edge_digest(edges)}
  end

  @doc "Encode the planned bundle; the caller passes the same inputs it planned."
  def encode(%Plan{kind: :metadata} = plan, analysis, original, bound, funding) do
    with :ok <- producer_authorized(funding, plan, bound.budget),
         {:ok, reserved} <- Budget.reserve(bound.budget, plan.bytes) do
      lineage = %{unavailable: plan.unavailable, root: plan.root_ownership}

      bytes =
        analysis
        |> bundle(original, bound, plan.css_revision, plan.source_revision, lineage)
        |> strip()
        |> :erlang.term_to_binary()

      with true <- byte_size(bytes) == plan.bytes or {:error, :encoded_size_mismatch},
           {:ok, budget} <- Budget.settle(reserved, plan.bytes, plan.bytes) do
        {:ok, %{plan | digest: :crypto.hash(:sha256, bytes)}, bytes, budget}
      end
    end
  end

  def read(%Plan{} = plan, receipt, funding) do
    with :ok <- authorized(funding, plan.bytes + 1),
         {:ok, bytes} <- read_exact(plan, receipt),
         :ok <- authorized(funding, plan.bytes + 1) do
      {:ok, bytes}
    end
  end

  def replay(%Plan{kind: :metadata} = plan, receipt, funding),
    do: do_replay(plan, receipt, funding, :full)

  @doc false
  def replay_for_render(%Plan{kind: :metadata} = plan, receipt, funding),
    do: do_replay(plan, receipt, funding, :render)

  defp do_replay(plan, receipt, funding, mode) do
    with :ok <- authorized(funding, plan.read_capacity + 1),
         true <- funding.unavailable == plan.unavailable or {:error, :funding_lineage_mismatch},
         true <-
           plan.unavailable + plan.read_capacity < plan.limit or
             {:error, {:limit, :analysis_bytes}},
         {:ok, bytes} <- read_exact(plan, receipt),
         {:ok, source} <- read_exact(source_plan(plan), receipt) do
      plan |> decode(bytes, source, funding, mode) |> decoded(plan.bytes)
    end
  end

  defp source_plan(plan),
    do: %Plan{
      kind: :source,
      area: :source,
      path: plan.source_path,
      bytes: plan.source_bytes,
      digest: plan.source_digest
    }

  # The decoded terms refer to nothing of their encoding, which ends with the
  # collection, so that what follows has the room that it took.
  defp decoded({:ok, replay}, bytes) do
    :erlang.garbage_collect()

    with {:ok, budget} <- Budget.refund(replay.bound.budget, bytes) do
      analysis = %{replay.analysis | budget: %{budget | counts: replay.analysis.budget.counts}}
      {:ok, %{replay | analysis: analysis, bound: %{replay.bound | budget: budget}}}
    end
  end

  defp decoded(error, _bytes), do: error

  # Of what a metadata file takes to read, the rest is its encoding.
  defp decoded_bytes(plan), do: plan.read_capacity - plan.bytes

  defp decode(_plan, <<131, 80, _::binary>>, _source, _funding, _mode),
    do: {:error, :compressed_metadata}

  defp decode(plan, bytes, source, funding, mode) do
    decoded = decoded_bytes(plan)

    with :ok <- authorized(funding, plan.read_capacity + 1),
         {stripped, used} <- :erlang.binary_to_term(bytes, [:safe, :used]),
         true <- used == plan.bytes or {:error, :trailing_metadata},
         {:ok, bundle} <- attach(stripped, source),
         :ok <- verify_capsules(plan, bundle, mode),
         original_budget = bundle.original.budget,
         {:ok, original_bytes} <- measure_original_bytes(bundle, decoded, mode),
         held = bundle.bound.budget,
         {:ok, empty} <- Budget.refund(held, held.retained - plan.unavailable),
         {:ok, reserved} <- Budget.reserve(empty, plan.read_capacity + 1),
         {:ok, budget} <- Budget.settle(reserved, plan.read_capacity + 1, plan.read_capacity),
         {:ok, budget} <- Budget.refund(budget, original_bytes) do
      analysis = %{bundle.analysis | budget: %{budget | counts: bundle.analysis.budget.counts}}
      bound = %{bundle.bound | budget: budget}

      with {:ok, _} <- Analysis.continuation_budget(analysis, bound),
           :ok <- authorized(funding, plan.read_capacity + 1) do
        {:ok,
         %{
           analysis: analysis,
           original_budget: original_budget,
           bound: bound,
           css_revision: plan.css_revision,
           source_revision: plan.source_revision
         }}
      end
    else
      false -> {:error, :invalid_metadata}
      error -> error
    end
  rescue
    ArgumentError -> {:error, :invalid_metadata}
  end

  # Both `bundle` (6 keys) and `bundle.original` (<= 32 keys) are flat maps in
  # `Plan.measure/2`, so removing `:original` and `:budget` shifts the structural
  # measure by exactly 16 bytes each (32 bytes total). Render mode skips walking
  # the discarded `bundle.original.occurrences`; full mode walks it at most once.
  defp measure_original_bytes(%{original: original} = bundle, decoded, :render)
       when is_map(original) and map_size(original) <= 32 and is_map_key(original, :budget) do
    original_budget = original.budget
    rest = Map.delete(bundle, :original)

    with {:ok, rest_bytes} <- Plan.measure(rest, decoded),
         {:ok, budget_bytes} <- Plan.measure(original_budget, decoded),
         original_bytes = decoded - rest_bytes - 32 - budget_bytes,
         true <- original_bytes >= 0 or {:error, :metadata_shape_mismatch},
         do: {:ok, original_bytes}
  end

  defp measure_original_bytes(%{original: original} = bundle, decoded, :full)
       when is_map(original) and map_size(original) <= 32 and is_map_key(original, :budget) do
    with {:ok, rest_bytes} <- Plan.measure(Map.delete(bundle, :original), decoded),
         {:ok, original_bytes} <- Plan.measure(Map.delete(original, :budget), decoded),
         {:ok, budget_bytes} <- Plan.measure(original.budget, decoded),
         true <-
           rest_bytes + 32 + original_bytes + budget_bytes == decoded or
             {:error, :metadata_shape_mismatch},
         do: {:ok, original_bytes}
  end

  defp measure_original_bytes(bundle, decoded, _mode) do
    with {:ok, measured} <- Plan.measure(bundle, decoded),
         true <- measured == decoded or {:error, :metadata_shape_mismatch},
         do: Plan.measure(Map.delete(bundle.original, :budget), decoded)
  end

  defp verify_capsules(plan, bundle, :full), do: capsules(plan, bundle)
  defp verify_capsules(plan, bundle, :render), do: capsules_for_render(plan, bundle)

  defp capsules(plan, bundle) do
    with :ok <- capsules_for_render(plan, bundle),
         true <-
           same_bindings?(bundle.original.occurrences, bundle.bound.occurrences) or
             {:error, :metadata_capsule_mismatch},
         do: :ok
  end

  defp capsules_for_render(plan, %{
         analysis: %Analysis{} = analysis,
         original: original,
         bound: bound,
         css_revision: css_revision,
         source_revision: source_revision,
         lineage: lineage
       }) do
    if analysis.revision == plan.analysis_revision and
         source_revision == plan.source_revision and
         source_digest(analysis) == plan.source_digest and
         css_revision == plan.css_revision and
         lineage == %{unavailable: plan.unavailable, root: plan.root_ownership} and
         byte_size(analysis.regions[analysis.root].source) <= plan.root_bytes and
         bound.budget.limit == plan.limit and
         bound.budget.counts.occurrences == plan.occurrences and
         original.source_revision == plan.analysis_revision and
         bound.source_revision == plan.analysis_revision,
       do: :ok,
       else: {:error, :metadata_capsule_mismatch}
  end

  defp capsules_for_render(_plan, _bundle), do: {:error, :metadata_capsule_mismatch}

  defp strip(%{analysis: analysis} = bundle),
    do: %{bundle | analysis: put_root_source(analysis, "")}

  defp attach(%{analysis: %Analysis{regions: regions, root: root} = analysis} = bundle, source)
       when is_map_key(regions, root) do
    if root_source(analysis) == "",
      do: {:ok, %{bundle | analysis: put_root_source(analysis, source)}},
      else: {:error, :metadata_capsule_mismatch}
  end

  defp attach(_bundle, _source), do: {:error, :metadata_capsule_mismatch}

  defp put_root_source(analysis, source),
    do: %{
      analysis
      | regions: Map.update!(analysis.regions, analysis.root, &%{&1 | source: source})
    }

  defp root_source(analysis), do: analysis.regions[analysis.root].source

  defp bundle(analysis, original, bound, revision, source_revision, lineage),
    do: %{
      analysis: analysis,
      original: original,
      bound: bound,
      css_revision: revision,
      source_revision: source_revision,
      lineage: lineage
    }

  defp root_bytes(analysis),
    do: :binary.referenced_byte_size(analysis.regions[analysis.root].source)

  defp source_digest(analysis),
    do: :crypto.hash(:sha256, analysis.regions[analysis.root].source)

  defp same_bindings?([], []), do: true

  defp same_bindings?([original | originals], [bound | bounds]),
    do:
      map_size(original) == map_size(bound) and
        same_occurrence?(:maps.iterator(original), bound) and same_bindings?(originals, bounds)

  defp same_bindings?(_original, _bound), do: false

  defp same_occurrence?(iterator, bound) do
    case :maps.next(iterator) do
      :none ->
        true

      {:target, _value, next} ->
        same_occurrence?(next, bound)

      {key, value, next} ->
        match?({:ok, ^value}, Map.fetch(bound, key)) and same_occurrence?(next, bound)
    end
  end

  defp read_exact(plan, receipt) do
    with true <- Paths.relative_file?(plan.path) or {:error, :invalid_path},
         true <- plan.area in [:source, :metadata, :archive] or {:error, :invalid_area},
         :ok <- unchanged_directory(receipt.root, receipt.root_id),
         :ok <- unchanged_directory(receipt.stage, receipt.stage_id),
         path = Path.join([receipt.stage, Atom.to_string(plan.area), plan.path]),
         :ok <- directories(Path.dirname(path), receipt.stage),
         {:ok, %{type: :regular, size: size}} <- Filesystem.lstat(path),
         true <- size == plan.bytes or {:error, :size_mismatch} do
      case File.open(path, [:read, :binary, :raw], &read_bytes(&1, plan)) do
        {:ok, result} -> result
        error -> error
      end
    else
      {:ok, _} -> {:error, :unsafe_path}
      error -> error
    end
  end

  defp read_bytes(file, plan) do
    result =
      case :file.read(file, plan.bytes + 1) do
        :eof when plan.bytes == 0 -> {:ok, ""}
        other -> other
      end

    case result do
      {:ok, bytes} when byte_size(bytes) == plan.bytes ->
        if :crypto.hash(:sha256, bytes) == plan.digest,
          do: {:ok, bytes},
          else: {:error, :digest_mismatch}

      _ ->
        {:error, :size_mismatch}
    end
  end

  defp directories(path, stop) when path == stop, do: :ok

  defp directories(path, stop) do
    with {:ok, %{type: :directory}} <- Filesystem.lstat(path),
         do: directories(Path.dirname(path), stop)
  end

  defp unchanged_directory(path, expected) do
    with {:ok, info} <- Filesystem.lstat(path),
         true <- {info.type, info.major_device, info.minor_device, info.inode} == expected do
      :ok
    else
      _ -> {:error, :ownership_changed}
    end
  end
end

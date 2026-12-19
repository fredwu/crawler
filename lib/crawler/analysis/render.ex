defmodule Crawler.Analysis.Render do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Core
  alias Crawler.Analysis.Limits
  alias Crawler.Analysis.Regions
  alias Crawler.Analysis.Render.Edits
  alias Crawler.Analysis.Render.Escape
  alias Crawler.Analysis.Render.Structural
  alias Crawler.Analysis.SourceRegion

  defdelegate safe_online(url), to: Escape

  def run(analysis, occurrences, resolver, opts) when is_function(resolver, 1) do
    words = Core.live_heap(analysis, occurrences)

    with {:ok, occurrences, budget} <- render_input(analysis, occurrences) do
      if occurrences == [],
        do: unchanged(analysis, budget),
        else: render(analysis, occurrences, resolver, opts, words, budget)
    end
  end

  # Without an occurrence there is no edit.
  defp unchanged(analysis, budget) do
    source = analysis.regions[analysis.root].source
    limit = analysis.limits.max_output_bytes

    with :ok <- Limits.check(byte_size(source), limit, :rendered_bytes),
         do: {:ok, source, %{batches: 1, edits: 0, budget: Budget.snapshot(budget)}}
  end

  defp render(analysis, occurrences, resolver, opts, words, budget) do
    with {:ok, budget} <- Budget.begin_render(budget, words),
         read = read_scratch(analysis),
         generation = Budget.generation(words),
         {:ok, budget} <- Budget.charge(budget, generation),
         {:ok, budget} <- Budget.reserve(budget, read) do
      state = initial_state(analysis, opts, budget)

      with :ok <-
             Limits.check(length(occurrences), analysis.limits.max_occurrences, :occurrences),
           :ok <- compatible_interpretations(analysis, occurrences),
           {:ok, state} <- resolve_all(occurrences, resolver, state),
           {:ok, budget} <- Budget.refund(state.budget, generation),
           state = %{state | budget: Budget.collect(budget)},
           {:ok, state} <- Structural.structural_edits(occurrences, state),
           {:ok, state} <- Edits.drop_marks(state),
           {:ok, state} <- Edits.built_edits(state),
           {:ok, edits, state} <- Edits.region_edits(analysis.root, state),
           {:ok, body, state} <-
             Edits.batch(analysis.regions[analysis.root].source, edits, state),
           {:ok, budget} <- Budget.release(state.budget, state.quote_mapping_bytes + read) do
        budget = Budget.finish_render(budget, words)

        {:ok, body,
         %{batches: state.batches + 1, edits: state.count, budget: Budget.snapshot(budget)}}
      end
    end
  end

  defp initial_state(analysis, opts, budget) do
    %{
      analysis: analysis,
      edits: %{},
      pending_edits: [],
      changed_regions: [],
      local_regions: [],
      local_integrity: [],
      kept: [],
      source_map_locals: [],
      marks: 0,
      count: 0,
      options: Map.new(opts),
      batches: 0,
      budget: budget,
      built: %{},
      quote_mappings: %{},
      quote_mapping_bytes: 0
    }
  end

  defp render_input(analysis, %{occurrences: refs} = collection) when is_list(refs) do
    with {:ok, budget} <- Core.continuation_budget(analysis, collection),
         true <-
           budget.counts.occurrences >= length(refs) || {:error, :invalid_budget_continuation},
         do: {:ok, refs, budget}
  end

  defp render_input(analysis, refs) when is_list(refs) do
    with {:ok, budget} <- Budget.count(analysis.budget, :occurrences, length(refs)),
         {:ok, budget} <- Core.adopt(budget, refs),
         do: {:ok, refs, budget}
  end

  defp render_input(_analysis, _refs), do: {:error, :invalid_occurrences}

  defp compatible_interpretations(%{mode: :json}, occurrences) do
    roles = occurrences |> Enum.map(& &1.source_role) |> Enum.uniq()

    if length(roles) <= 1 and
         Enum.all?(roles, &(&1 in [:manifest, :speculation_rules, :source_map])),
       do: :ok,
       else: {:error, :incompatible_interpretations}
  end

  defp compatible_interpretations(_analysis, _occurrences), do: :ok

  defp resolve_all(occurrences, resolver, state) do
    Enum.reduce_while(occurrences, {:ok, state}, fn occurrence, {:ok, state} ->
      resolve_occurrence(occurrence, resolver, state)
    end)
  end

  defp resolve_occurrence(occurrence, resolver, state) do
    if valid_occurrence?(occurrence, state.analysis) do
      case resolved_edit(occurrence, resolver.(occurrence), state) do
        {:ok, state} -> {:cont, {:ok, state}}
        error -> {:halt, error}
      end
    else
      {:halt, {:error, :invalid_occurrence}}
    end
  end

  defp valid_occurrence?(occurrence, analysis) do
    if occurrence.source_revision != analysis.revision or
         occurrence.source_mode != analysis.mode do
      false
    else
      valid_region_occurrence?(occurrence, analysis)
    end
  end

  defp valid_region_occurrence?(occurrence, analysis) do
    case Regions.size(analysis, occurrence.region) do
      nil -> false
      size -> valid_span?(occurrence.span, size)
    end
  end

  defp valid_span?(nil, _size), do: true

  defp valid_span?({at, len}, size),
    do: is_integer(at) and at >= 0 and is_integer(len) and len >= 0 and at + len <= size

  defp valid_span?(_other, _size), do: false

  defp resolved_edit(occurrence, :keep, state), do: Edits.selection(occurrence, :keep, state)
  defp resolved_edit(_occurrence, {:error, reason}, _state), do: {:error, reason}
  defp resolved_edit(%{target: nil}, {:local, _path}, _state), do: {:error, :unbound_local_target}

  defp resolved_edit(occurrence, {:local, path}, state) when is_binary(path),
    do: Edits.resolved_target(occurrence, path, true, state)

  defp resolved_edit(occurrence, {:online, url}, state) when is_binary(url),
    do: Edits.resolved_target(occurrence, url, false, state)

  defp resolved_edit(_occurrence, _result, _state), do: {:error, :invalid_resolution}

  defp read_scratch(analysis) do
    analysis.regions |> Map.values() |> Enum.map(&SourceRegion.read_scratch/1) |> Enum.max()
  end
end

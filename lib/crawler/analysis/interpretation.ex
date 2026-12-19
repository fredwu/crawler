defmodule Crawler.Analysis.Interpretation do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Core
  alias Crawler.Analysis.CSS
  alias Crawler.Analysis.Interpretation.Document
  alias Crawler.Analysis.Interpretation.Emit
  alias Crawler.Analysis.Interpretation.Resources
  alias Crawler.Analysis.Interpretation.Snapshot
  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans
  alias Crawler.ImportMap

  defdelegate context_key(context), to: Emit
  defdelegate css_groups(analysis, opts, budget), to: Document

  @doc """
  Whether the headers of the options, or the document, forbid to follow links. One
  tag is read at a time. The caller has reserved what its reading takes.
  """
  defdelegate nofollow_result(region, opts, budget), to: Document

  def run(analysis, context, budget) do
    state = %{analysis: analysis, occurrences: [], count: 0, budget: budget, contexts: []}
    context = Map.new(context)
    context = Map.put(context, :managed_css_snapshot, Map.has_key?(context, :css_tokens))

    with {:ok, budget} <-
           Core.adopt(
             budget,
             Map.take(context, [:css_tokens, :css_references, :import_map])
           ),
         :ok <- Snapshot.validate_snapshot(context, analysis),
         {:ok, budget} <- Snapshot.snapshot_facts(context, budget),
         root = analysis.regions[analysis.root],
         {:ok, state} <- interpret(root, context, %{state | budget: budget}) do
      {:ok, Enum.reverse(state.occurrences), state.budget}
    end
  end

  defp interpret(%{id: id} = region, opts, state) do
    case region.kind do
      kind when kind in [:html, :xml] ->
        document(region, opts, state)

      {:javascript, goal} ->
        Resources.javascript(region, goal, opts, state)

      :css ->
        interpret_css(region, id, opts, state)

      :json ->
        interpret_json(region, opts, state)

      :speculation_rules ->
        Resources.rules(region, opts, state)

      :source_map ->
        Resources.source_map(region, opts, state)

      :import_map ->
        {:ok, state}

      :attribute ->
        Resources.attribute(region, opts, state)
    end
  end

  defp interpret_css(%{parent: nil} = region, id, opts, state) do
    opts = Snapshot.root_css_options(opts)

    if opts[:managed_css_snapshot] do
      with {:ok, snapshot, budget} <-
             CSS.snapshot_result(state.analysis, [], opts, state.budget) do
        opts = Snapshot.with_snapshot(opts, snapshot)
        Resources.css(region, opts, %{state | budget: budget})
      end
    else
      base = opts[:referrer_url] || opts[:url]

      with {:ok, sheets, budget} <-
             CSS.sheets_result(state.analysis, [{id, 0}], %{id => base}, state.budget),
           {:ok, snapshot, budget} <- CSS.snapshot_result(state.analysis, sheets, opts, budget) do
        Resources.css(region, Snapshot.with_snapshot(opts, snapshot), %{state | budget: budget})
      end
    end
  end

  defp interpret_css(region, _id, opts, state), do: Resources.css(region, opts, state)

  defp interpret_json(region, opts, state) do
    case opts[:fetch_kind] do
      :manifest -> Resources.manifest(region, opts, state)
      :speculation_rules -> Resources.rules(region, opts, state)
      :source_map -> Resources.source_map(region, opts, state)
      _kind -> {:error, :invalid_json_role}
    end
  end

  defp document(region, opts, state) do
    sheets? = not opts[:managed_css_snapshot]

    with {:ok, prepared, budget} <-
           Document.prepare_document(region, opts, state.analysis, state.budget, sheets?),
         {:ok, opts, budget} <- Document.robots_options(region, prepared.options, budget),
         {:ok, opts, budget} <-
           Document.document_css(prepared.sheets, opts, state.analysis, budget),
         {:ok, state} <- Resources.instructions(region, opts, %{state | budget: budget}) do
      walk_document_children(prepared, opts, state)
    end
  end

  defp walk_document_children(prepared, opts, state) do
    initial = %{opts: Map.put(opts, :import_map, ImportMap.empty()), manifest: false}

    result =
      Document.walk_document(
        prepared,
        state.analysis,
        {:ok, state, initial},
        &walk_document_tag/4
      )

    case result do
      {:ok, state, _walk} ->
        with {:ok, budget} <- Budget.release(state.budget, prepared.scratch),
             do: {:ok, %{state | budget: budget}}

      error ->
        error
    end
  end

  defp walk_document_tag(tag, [], _base, {:ok, state, walk}) do
    if tag.name == "link" and tag.namespace == :html and not walk.manifest do
      case Document.manifest_result(tag, state.budget) do
        {:ok, candidate, budget} ->
          {:cont, {:ok, %{state | budget: budget}, %{walk | manifest: candidate}}}

        error ->
          {:halt, error}
      end
    else
      {:cont, {:ok, state, walk}}
    end
  end

  defp walk_document_tag(tag, children, base, {:ok, state, walk}) do
    current = Document.entry_options(walk.opts, base)
    hold = Core.policy_scratch(tag)

    with {:ok, budget} <- Budget.reserve(state.budget, hold) do
      attrs = HTMLSpans.policy_attributes(tag)

      choice =
        if tag.name == "link" and tag.namespace == :html,
          do: HTMLReferences.link_choice(attrs)

      candidate = match?(%{fetch_kind: :manifest}, choice)
      children = if candidate and walk.manifest, do: [], else: children
      allowed = HTMLReferences.tag_attributes(tag, attrs, current)
      tag_policy = {attrs, allowed, choice}

      step_document_children(
        children,
        tag_policy,
        hold,
        current,
        candidate,
        walk,
        %{state | budget: budget}
      )
    else
      error -> {:halt, error}
    end
  end

  defp step_document_children(children, tag_policy, hold, current, candidate, walk, state) do
    case document_children(children, tag_policy, current, state) do
      {:ok, state, current} ->
        case Budget.release(state.budget, hold) do
          {:ok, budget} ->
            walk = %{
              walk
              | opts: Map.put(walk.opts, :import_map, current[:import_map]),
                manifest: walk.manifest or candidate
            }

            {:cont, {:ok, %{state | budget: budget}, walk}}

          error ->
            {:halt, error}
        end

      error ->
        {:halt, error}
    end
  end

  defp document_children(regions, tag_policy, opts, state) do
    Enum.reduce_while(regions, {:ok, state, opts}, fn region, {:ok, state, opts} ->
      cond do
        region.kind == :attribute ->
          continue(Resources.attribute_prepared(region, tag_policy, opts, state), opts)

        region.kind == :import_map ->
          import_map_child(region, opts, state)

        region.metadata[:name] == "srcdoc" ->
          continue(interpret(region, Document.srcdoc_options(opts, region), state), opts)

        true ->
          continue(interpret(region, opts, state), opts)
      end
    end)
  end

  defp import_map_child(region, opts, state) do
    tag = region.metadata.tag

    result =
      if HTMLReferences.enabled?(opts, "js") and not tag.in_shadow_root?,
        do: merge_import_map(region, opts, state.budget),
        else: {:ok, opts[:import_map], state.budget}

    case result do
      {:ok, map, budget} ->
        {:cont, {:ok, %{state | budget: budget}, Map.put(opts, :import_map, map)}}

      error ->
        {:halt, error}
    end
  end

  defp merge_import_map(region, opts, budget) do
    case ImportMap.from_located_result(region.facts, opts[:document_base] || "", budget) do
      {:error, :invalid_import_map, budget} -> {:ok, opts[:import_map], budget}
      {:error, reason, _budget} -> {:error, reason}
      {:ok, parsed, budget} -> ImportMap.merge_result(parsed, opts[:import_map], budget)
      error -> error
    end
  end

  defp continue({:ok, state}, opts), do: {:cont, {:ok, state, opts}}
  defp continue(error, _opts), do: {:halt, error}
end

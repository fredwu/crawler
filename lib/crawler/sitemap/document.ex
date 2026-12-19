defmodule Crawler.Sitemap.Document do
  @moduledoc false

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Charset
  alias Crawler.Sitemap.Document.Scanner
  alias Crawler.Sitemap.Document.State
  alias Crawler.Sitemap.Document.Text

  # Limits must already be normalized by the public options boundary.
  # Spans refer to the decoded UTF-8 document, before entity decoding.
  def parse(body, document_url, opts)
      when is_binary(body) and is_binary(document_url) and is_map(opts) do
    limits = State.document_limits(opts)
    deadline = Map.get(opts, :deadline)

    try do
      State.check_deadline!(deadline)
      State.bound!(byte_size(body), limits.max_body, :max_body)
      budget = State.new_budget(limits)
      {text, budget} = decode_body(body, limits, deadline, budget)
      decode_peak = budget.peak
      decoded_retained = budget.retained
      State.check_deadline!(deadline)
      State.bound!(byte_size(text), limits.max_body, :max_body)
      state = State.initial(limits, document_url, budget, deadline)
      state = scan_text(text, state)
      state = release_decoded(state, decoded_retained, decode_peak)
      State.check_deadline!(deadline)
      {:ok, State.document(state, byte_size(body), byte_size(text))}
    catch
      {:document_error, reason} -> {:error, reason}
    end
  end

  # The caller retains the analysis and collection while semantic output is live.
  # Only local frame/operation scratch is released; output stays on the carried ledger.
  def from_analysis(%Analysis{} = analysis, collection, opts) when is_map(opts) do
    with {:ok, budget} <- Analysis.continuation_budget(analysis, collection),
         :xml <- analysis.mode,
         %{kind: :xml, facts: %{document_summary: _}} = root <- analysis.regions[analysis.root] do
      run_from_analysis(root, collection, budget, opts)
    else
      {:error, _reason} = error -> error
      _root -> {:error, :unsupported_analysis_mode}
    end
  end

  defp decode_body(body, limits, deadline, budget) do
    case Charset.control_document_result(
           body,
           %{max_body: limits.max_body, deadline: deadline},
           budget
         ) do
      {:ok, decoded, budget} -> {decoded, budget}
      {:error, {:limit, _} = reason} -> State.document_error(reason)
      {:error, {:deadline, _} = reason} -> State.document_error(reason)
      {:error, _reason} -> State.document_error(:invalid_encoding)
    end
  end

  defp release_decoded(state, 0, decode_peak) do
    %{state | peak_working_bytes: max(state.peak_working_bytes, decode_peak)}
  end

  defp release_decoded(state, bytes, decode_peak) do
    case Budget.refund(state.budget, bytes) do
      {:ok, budget} ->
        peak_working =
          decode_peak
          |> max(state.peak_working_bytes + bytes)
          |> max(budget.peak - state.output_bytes)

        %{
          state
          | budget: budget,
            prior_retained: state.prior_retained - bytes,
            working_bytes: 0,
            peak_working_bytes: peak_working,
            peak_analysis_bytes: budget.peak
        }

      {:error, reason} ->
        State.document_error(reason)
    end
  end

  defp scan_text(text, state) do
    if String.starts_with?(String.trim_leading(text), "<"),
      do: Scanner.scan(text, state),
      else: Text.scan(text, state)
  end

  defp run_from_analysis(root, collection, budget, opts) do
    limits = State.document_limits(opts)
    deadline = Map.get(opts, :deadline)

    try do
      State.check_deadline!(deadline)

      if budget.limit != limits.max_analysis_bytes,
        do: State.document_error(:incompatible_analysis_limits)

      State.bound!(byte_size(root.source), limits.max_body, :max_body)
      State.lexical_limits!(root.facts, limits)
      base = opts[:referrer_url] || opts[:url] || ""

      state =
        limits
        |> State.initial(base, budget, deadline)
        |> then(&fact_elements(root.facts.tags, &1, 0, 0))
        |> State.finish(byte_size(root.source))
        |> State.lexical_stats(root.facts)

      State.check_deadline!(deadline)
      document = State.document(state, byte_size(root.source), byte_size(root.source))
      {:ok, document, %{collection | budget: state.budget}}
    catch
      {:document_error, reason} -> {:error, reason}
    end
  end

  defp fact_elements([], state, 0, _step), do: state

  defp fact_elements([%{header?: true} | rest], state, skipped, step),
    do: fact_elements(rest, state, skipped, step)

  defp fact_elements([tag | rest], state, skipped, step) do
    State.check_periodic_deadline!(state.deadline, step)

    cond do
      tag.closing? and skipped > 1 ->
        fact_elements(rest, state, skipped - 1, step + 1)

      tag.closing? ->
        fact_elements(rest, State.pop_frame(state), 0, step + 1)

      skipped > 0 ->
        state =
          state
          |> State.attributes(length(tag.attributes))
          |> State.record_depth(state.depth + skipped)

        skipped = if tag.self_closing?, do: skipped, else: skipped + 1
        fact_elements(rest, state, skipped, step + 1)

      true ->
        {state, next_skipped} = fact_open_element(tag, state)
        fact_elements(rest, state, next_skipped, step + 1)
    end
  end

  defp fact_open_element(tag, state) do
    {state, workspace} = State.reserve_workspace(state, elem(tag.span, 1))
    local = State.downcase_ascii(tag.name)

    located_attrs =
      Enum.map(tag.attributes, fn attr ->
        {State.downcase_ascii(attr.qualified_name), attr.decoded, attr.value_span}
      end)

    attrs = State.element_attributes(located_attrs)

    {frame, parent, depth, state} =
      State.begin_element(local, attrs, length(located_attrs), state)

    text? = State.text_element?(local) and not tag.self_closing?
    prose? = State.prose?(local, attrs) and not tag.self_closing?
    {text, span, state, scalar_workspace} = fact_text(tag, local, parent, attrs, text?, state)
    state = State.add_entry(state, local, parent, attrs, text, frame.base, located_attrs, span)

    state =
      if tag.self_closing?,
        do: State.release_frame(state, frame),
        else: %{state | stack: [frame | state.stack], depth: depth}

    state = State.release_working(state, workspace + scalar_workspace)
    {state, if(text? or prose?, do: 1, else: 0)}
  end

  defp fact_text(_tag, _local, _parent, _attrs, false, state), do: {"", nil, state, 0}

  defp fact_text(tag, local, parent, attrs, true, state) do
    cond do
      tag.content_scalar? ->
        {_, size} = tag.content_span
        state = State.scalar(state, size)
        {state, workspace} = State.reserve_workspace(state, size)
        {String.trim(tag.content), tag.content_span, state, workspace}

      State.text_candidate?(local, parent, attrs) ->
        State.document_error(:unsupported_control_scalar_markup)

      true ->
        {"", nil, state, 0}
    end
  end
end

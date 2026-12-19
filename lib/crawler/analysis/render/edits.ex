defmodule Crawler.Analysis.Render.Edits do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Limits
  alias Crawler.Analysis.Regions
  alias Crawler.Analysis.Render.Escape
  alias Crawler.Analysis.SourceRegion
  alias Crawler.HTMLSpans
  alias Crawler.Parser.CssParser.Value
  alias Crawler.Parser.SourceMap

  # A selection, or a change with its place in two sets, by the id of its occurrence.
  @selection_words 6
  @change_words 12
  # An edit with its span, its cells, and its place in the edits of its region.
  @edit_words 16
  # An edit of the parent, with its span and its cells, which can be flattened.
  @mapped_words 16
  # An edit in the lists that sort it, and its parts of the output.
  @batch_words 32
  # An edited region in the lists that group and sort them.
  @built_words 12

  def resolved_target(
        %{encoding: :plain, span: {_at, _len} = span, fragment: nil} = occurrence,
        value,
        true,
        state
      ) do
    resolved_plain_local(occurrence, span, value, state)
  end

  def resolved_target(occurrence, value, local?, state) do
    hold = 512 * (byte_size(value) + byte_size(occurrence.fragment || "") + 1) + 512

    with {:ok, state} <- selection(occurrence, if(local?, do: :local, else: :online), state),
         {:ok, budget} <- Budget.reserve(state.budget, hold),
         {:ok, value} <- target_value(value, local?) do
      apply_resolved_target(occurrence, value, local?, hold, %{state | budget: budget})
    end
  end

  defp resolved_plain_local(occurrence, span, value, state) do
    size = byte_size(value)
    hold1 = 512 * (size + 1) + 512

    cond do
      not String.valid?(value) ->
        with {:ok, _budget} <- Budget.grow(state.budget, @selection_words),
             {:ok, _budget} <- check_scratch_peak(state.budget, hold1) do
          {:error, :invalid_resolution}
        end

      value == occurrence.value ->
        with {:ok, budget} <- Budget.grow(state.budget, @selection_words),
             {:ok, budget} <- check_scratch_peak(budget, hold1) do
          state = %{state | budget: budget, marks: state.marks + @selection_words}
          {:ok, record_selection(occurrence, :local, state)}
        end

      true ->
        resolved_plain_local_change(occurrence, span, value, size, hold1, state)
    end
  end

  defp resolved_plain_local_change(occurrence, span, value, size, hold1, state) do
    hold_peak = hold1 + 32 * size + 512
    words = @selection_words + @change_words + @edit_words + Budget.binary_words(size)
    bytes = Budget.binary_bytes(size)

    with :ok <- Limits.check(state.count + 1, state.analysis.limits.max_edits, :edits),
         {:ok, budget} <- check_scratch_peak(state.budget, hold_peak),
         {:ok, budget} <- Budget.grow(budget, words, bytes, edits: 1) do
      state = %{
        state
        | budget: budget,
          marks: state.marks + @selection_words + @change_words,
          count: state.count + 1,
          pending_edits: [{occurrence.region, {span, value}} | state.pending_edits],
          local_regions: [occurrence.region | state.local_regions],
          changed_regions: [occurrence.region | state.changed_regions]
      }

      state =
        if occurrence.integrity != nil,
          do: %{state | local_integrity: [occurrence.integrity | state.local_integrity]},
          else: state

      {:ok, record_source_map_local(occurrence, state)}
    end
  end

  defp check_scratch_peak(budget, hold) do
    total = budget.retained + budget.scratch + hold

    if budget.limit != :infinity and total > budget.limit do
      {:error, {:limit, :analysis_bytes}}
    else
      {:ok, %{budget | peak: max(budget.peak, total)}}
    end
  end

  defp target_value(value, true), do: {:ok, value}
  defp target_value(value, false), do: Escape.safe_online(value)

  defp apply_resolved_target(occurrence, value, local?, hold, state) do
    value = Escape.with_fragment(value, occurrence.fragment)

    with {:ok, state} <- change(occurrence, value, local?, state),
         {:ok, budget} <- Budget.release(state.budget, hold),
         do: {:ok, %{state | budget: budget}}
  end

  def selection(occurrence, kind, state) do
    with {:ok, state} <- mark(@selection_words, state) do
      {:ok, record_selection(occurrence, kind, state)}
    end
  end

  defp record_selection(occurrence, :keep, state),
    do: %{state | kept: [occurrence | state.kept]}

  defp record_selection(occurrence, :local, state) do
    state =
      if occurrence.span != nil,
        do: %{state | local_regions: [occurrence.region | state.local_regions]},
        else: state

    record_source_map_local(occurrence, state)
  end

  defp record_selection(_occurrence, :online, state), do: state

  defp record_source_map_local(occurrence, state) do
    if occurrence.source_role == :source_map and occurrence.context[:fetch_kind] == nil and
         occurrence.span != nil do
      %{
        state
        | source_map_locals: [{occurrence.region, occurrence.span} | state.source_map_locals]
      }
    else
      state
    end
  end

  def drop_marks(state) do
    with {:ok, budget} <- Budget.shrink_heap(state.budget, state.marks) do
      {:ok,
       %{
         state
         | budget: budget,
           marks: 0,
           changed_regions: [],
           local_regions: [],
           local_integrity: [],
           kept: [],
           source_map_locals: []
       }}
    end
  end

  def add_all(edits, state) do
    Enum.reduce_while(edits, {:ok, state}, fn {id, edit}, {:ok, state} ->
      case add(id, edit, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        error -> {:halt, error}
      end
    end)
  end

  def add(id, edit, state) do
    with :ok <- Limits.check(state.count + 1, state.analysis.limits.max_edits, :edits),
         {:ok, budget} <- Budget.grow(state.budget, @edit_words, 0, edits: 1) do
      {:ok,
       %{
         state
         | budget: budget,
           count: state.count + 1,
           edits: Map.update(state.edits, id, [edit], &[edit | &1])
       }}
    end
  end

  def built_edits(%{analysis: analysis} = state) do
    edits = merge_pending_edits(state.pending_edits, state.edits)
    state = %{state | edits: edits, pending_edits: []}
    built = for {id, _edits} <- edits, not is_map_key(analysis.regions, id), do: id
    words = @built_words * length(built)

    with {:ok, budget} <- Budget.grow(state.budget, words) do
      built = Enum.group_by(built, &(analysis |> Regions.place(&1) |> elem(0)))
      {:ok, %{state | budget: budget, built: built}}
    end
  end

  defp merge_pending_edits([], edits), do: edits

  defp merge_pending_edits(pending, edits) do
    pending
    |> Enum.reverse()
    |> Enum.reduce(edits, fn {id, edit}, acc ->
      Map.update(acc, id, [edit], &[edit | &1])
    end)
  end

  def region_edits(id, state) do
    initial = {:ok, Map.get(state.edits, id, []), state}

    id
    |> edited_children(state)
    |> Enum.reduce_while(initial, &reduce_child_edits/2)
    |> case do
      {:ok, edits, state} ->
        with {:ok, budget} <- Budget.grow(state.budget, 2 * edit_count(edits)),
             do: {:ok, List.flatten(edits), %{state | budget: budget}}

      error ->
        error
    end
  end

  def batch(source, [], state) do
    with :ok <-
           Limits.check(
             byte_size(source),
             state.analysis.limits.max_output_bytes,
             :rendered_bytes
           ),
         do: {:ok, source, state}
  end

  def batch(source, edits, state) do
    scratch = Budget.heap(@batch_words, length(edits))

    with {:ok, budget} <- Budget.reserve(state.budget, scratch) do
      apply_batch(source, edits, scratch, %{state | budget: budget})
    end
  rescue
    ArgumentError -> {:error, :conflicting_source_edits}
  end

  defp apply_batch(source, edits, scratch, state) do
    edits = Enum.uniq(edits)

    output_size =
      Enum.reduce(edits, byte_size(source), fn {{_at, len}, value}, size ->
        size - len + byte_size(value)
      end)

    with :ok <- Limits.check(length(edits), state.analysis.limits.max_edits, :edits),
         :ok <-
           Limits.check(output_size, state.analysis.limits.max_output_bytes, :rendered_bytes),
         {:ok, budget} <-
           Budget.reserve(state.budget, max(output_size, 0) + Budget.cost(:binary)) do
      body = HTMLSpans.rewrite(source, edits)

      with {:ok, budget} <-
             Budget.settle(
               budget,
               output_size + Budget.cost(:binary),
               byte_size(body) + Budget.cost(:binary)
             ),
           {:ok, budget} <- Budget.release(budget, scratch),
           do: {:ok, body, %{state | budget: budget}}
    end
  end

  defp reduce_child_edits(child, {:ok, edits, state}) do
    if is_map_key(state.analysis.regions, child) do
      with {:ok, child_edits, state} <- region_edits(child, state),
           region = Regions.fetch(state.analysis, child),
           {:ok, mapped, state} <- parent_edits(region, child_edits, state),
           {:ok, state} <- drop_edits(child, state) do
        {:cont, {:ok, [mapped | edits], state}}
      else
        error -> {:halt, error}
      end
    else
      reduce_built_child_edits(child, edits, state)
    end
  end

  defp reduce_built_child_edits(child, edits, state) do
    child_edits = Map.get(state.edits, child, [])

    case child_edits do
      [{{0, size}, value}] when size > 0 ->
        reduce_single_built_child_edit(child, child_edits, size, value, edits, state)

      _other ->
        reduce_built_child_full(child, child_edits, edits, state)
    end
  end

  defp reduce_single_built_child_edit(child, child_edits, size, value, edits, state) do
    case Regions.attribute_value_span(state.analysis, child, size) do
      {:ok, span} ->
        reduce_attribute_child_edit(span, value, edits, state)

      :fallback ->
        reduce_built_child_full(child, child_edits, edits, state)
    end
  end

  defp reduce_attribute_child_edit(span, value, edits, state) do
    hold = Budget.cost(:edit, 4) + 32 * byte_size(value) + 512

    with {:ok, budget} <- check_scratch_peak(state.budget, hold),
         escaped = Escape.attribute_escape(value),
         esc_size = byte_size(escaped),
         peak_hold = max(hold, Budget.heap(@mapped_words + Budget.binary_words(esc_size) + 2)),
         net_words = Budget.binary_words(esc_size) + 2,
         bytes = Budget.binary_bytes(esc_size),
         {:ok, budget} <- check_scratch_peak(budget, peak_hold),
         {:ok, budget} <- Budget.grow(budget, net_words, bytes) do
      {:cont, {:ok, [{span, escaped} | edits], %{state | budget: budget}}}
    else
      error -> {:halt, error}
    end
  end

  defp reduce_built_child_full(child, child_edits, edits, state) do
    region = Regions.fetch(state.analysis, child)

    with {:ok, budget} <- Budget.grow(state.budget, 2 * length(child_edits)),
         {:ok, mapped, state} <- parent_edits(region, child_edits, %{state | budget: budget}),
         {:ok, budget} <- Budget.shrink_heap(state.budget, @edit_words * length(child_edits)) do
      {:cont, {:ok, [mapped | edits], %{state | budget: budget}}}
    else
      error -> {:halt, error}
    end
  end

  # The reservation becomes the binary that it was for.
  defp keep_binary(value, hold, state) do
    size = byte_size(value)

    with {:ok, budget} <- Budget.release(state.budget, hold),
         {:ok, budget} <-
           Budget.grow(budget, Budget.binary_words(size), Budget.binary_bytes(size)),
         do: {:ok, %{state | budget: budget}}
  end

  # What the edits are found by is not needed when they are written.
  defp mark(words, state) do
    with {:ok, budget} <- Budget.grow(state.budget, words),
         do: {:ok, %{state | budget: budget, marks: state.marks + words}}
  end

  defp change(%{span: nil}, _value, _local, state), do: {:ok, state}

  defp change(occurrence, value, local?, state) do
    if String.valid?(value),
      do: change_valid(occurrence, value, local?, state),
      else: {:error, :invalid_resolution}
  end

  defp change_valid(occurrence, value, local?, state) do
    if value == occurrence.value do
      {:ok, state}
    else
      apply_change(occurrence, value, local?, state)
    end
  end

  defp apply_change(occurrence, value, local?, state) do
    hold = 32 * byte_size(value) + 512

    with {:ok, budget} <- Budget.reserve(state.budget, hold),
         {:ok, span, replacement, state} <-
           encoded_replacement(occurrence, value, %{state | budget: budget}),
         {:ok, state} <- keep_binary(replacement, hold, state),
         {:ok, state} <- mark(@change_words, state),
         {:ok, state} <- add(occurrence.region, {span, replacement}, state) do
      state = %{state | changed_regions: [occurrence.region | state.changed_regions]}

      state =
        if local? and occurrence.integrity != nil,
          do: %{state | local_integrity: [occurrence.integrity | state.local_integrity]},
          else: state

      {:ok, state}
    end
  end

  defp encoded_replacement(%{encoding: {:css, quote, closed?}} = occurrence, value, state)
       when quote in ["\"", "'"] do
    region = Regions.fetch(state.analysis, occurrence.region)

    if SourceRegion.attribute?(region) do
      css_attribute_replacement(region, occurrence.span, value, quote, closed?, state)
    else
      {:ok, occurrence.span, Escape.encode(value, occurrence.encoding, region.source), state}
    end
  end

  defp encoded_replacement(%{encoding: encoding} = occurrence, value, state) do
    region = state.analysis.regions[occurrence.region]
    {:ok, occurrence.span, Escape.encode(value, encoding, region && region.source), state}
  end

  defp css_attribute_replacement(region, {at, length}, value, quote, closed?, state) do
    suffix = if closed?, do: 1, else: 0

    valid =
      length >= 1 + suffix and binary_part(region.source, at, 1) == quote and
        (not closed? or binary_part(region.source, at + length - 1, 1) == quote)

    if valid do
      normalize_css_attribute(region, at, length, suffix, value, quote, closed?, state)
    else
      {:error, :invalid_css_quote_span}
    end
  end

  defp normalize_css_attribute(region, at, length, suffix, value, quote, closed?, state) do
    parent = state.analysis.regions[region.parent]
    closing_at = at + length - 1

    with {:ok, index, state} <- quote_mapping_index(region, state),
         {:ok, opening} <- quote_source_span(index, at, byte_size(parent.source)),
         {:ok, closing} <-
           closing_quote_span(index, closing_at, byte_size(parent.source), closed?),
         {:ok, state} <-
           normalize_quote_edits(region.parent, parent.source, opening, closing, state) do
      {:ok, {at + 1, length - 1 - suffix}, Escape.css_escape(value, quote), state}
    end
  end

  defp closing_quote_span(_index, _offset, _size, false), do: {:ok, nil}
  defp closing_quote_span(index, offset, size, true), do: quote_source_span(index, offset, size)

  defp quote_mapping_index(region, state) do
    case Map.fetch(state.quote_mappings, region.id) do
      {:ok, index} ->
        {:ok, index, state}

      :error ->
        bytes = Budget.cost(:context) + SourceRegion.mapping_bytes(region)

        with {:ok, budget} <- Budget.reserve(state.budget, bytes) do
          index = region |> SourceRegion.mapping() |> List.to_tuple()

          {:ok, index,
           %{
             state
             | budget: budget,
               quote_mappings: Map.put(state.quote_mappings, region.id, index),
               quote_mapping_bytes: state.quote_mapping_bytes + bytes
           }}
        end
    end
  end

  defp quote_source_span(index, offset, size),
    do: quote_source_span(index, offset, size, 0, tuple_size(index) - 1)

  defp quote_source_span(_index, _offset, _size, left, right) when left > right,
    do: {:error, :unmapped_source_span}

  defp quote_source_span(index, offset, size, left, right) do
    middle = div(left + right, 2)
    %{decoded_span: {at, length}, span: {source_at, source_length}} = elem(index, middle)

    cond do
      offset < at ->
        quote_source_span(index, offset, size, left, middle - 1)

      offset >= at + length ->
        quote_source_span(index, offset, size, middle + 1, right)

      source_at < 0 or source_length < 0 or source_at + source_length > size ->
        {:error, :unmapped_source_span}

      length == source_length ->
        {:ok, {source_at + offset - at, 1}}

      length == 1 ->
        {:ok, {source_at, source_length}}

      true ->
        {:error, :split_entity_span}
    end
  end

  defp normalize_quote_edits(parent, source, {_, length} = opening, closing, state) do
    hold = 512 + 256 * length

    with {:ok, budget} <- Budget.reserve(state.budget, hold) do
      quote = source |> HTMLSpans.slice(opening) |> Value.source_quote()

      if quote == "" do
        {:error, :invalid_css_quote_span}
      else
        apply_quote_edits(parent, source, opening, closing, quote, hold, state, budget)
      end
    end
  end

  defp apply_quote_edits(parent, source, opening, closing, quote, hold, state, budget) do
    edits = Enum.reject([opening, closing], &(&1 == nil or HTMLSpans.slice(source, &1) == quote))

    if edits == [] do
      with {:ok, budget} <- Budget.release(budget, hold), do: {:ok, %{state | budget: budget}}
    else
      with {:ok, budget} <-
             Budget.settle(budget, hold, byte_size(quote) + Budget.cost(:binary)) do
        add_quote_spans(edits, parent, quote, state, budget)
      end
    end
  end

  defp add_quote_spans(edits, parent, quote, state, budget) do
    Enum.reduce_while(edits, {:ok, %{state | budget: budget}}, fn span, {:ok, state} ->
      case add(parent, {span, quote}, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        error -> {:halt, error}
      end
    end)
  end

  defp drop_edits(id, state) do
    {edits, rest} = Map.pop(state.edits, id, [])

    with {:ok, budget} <- Budget.shrink_heap(state.budget, @edit_words * length(edits)),
         do: {:ok, %{state | budget: budget, edits: rest}}
  end

  # The children with a region of their own, and the edited ones that are built.
  defp edited_children(id, state) do
    case state.analysis.regions[id] do
      nil ->
        []

      %{kind: :html, children: children} ->
        Enum.sort(Map.get(state.built, id, []) ++ children)

      region ->
        region.children
    end
  end

  defp edit_count([]), do: 0
  defp edit_count([head | tail]) when is_list(head), do: edit_count(head) + edit_count(tail)
  defp edit_count([_edit | tail]), do: 1 + edit_count(tail)

  defp parent_edits(_region, [], state), do: {:ok, [], state}

  defp parent_edits(%{metadata: %{name: "srcdoc"}} = region, edits, state) do
    with {:ok, source, state} <- batch(region.source, edits, state),
         {:ok, value, state} <- expanded(source, &Escape.attribute_escape/1, state, 32) do
      {:ok, [{region.span, value}], %{state | batches: state.batches + 1}}
    end
  end

  defp parent_edits(%{mapping: {:data, meta, encoding}} = region, edits, state) do
    with {:ok, source, state} <- batch(region.source, edits, state),
         {:ok, data, state} <-
           expanded(
             source,
             &encode_data_source(&1, region, meta, encoding, state),
             state,
             32,
             byte_size(meta)
           ) do
      {:ok, [{region.span, data}], %{state | batches: state.batches + 1}}
    end
  end

  defp parent_edits(%{mapping: :identity, span: {offset, _length}}, edits, state) do
    with {:ok, budget} <- Budget.grow(state.budget, @mapped_words * length(edits)),
         do:
           {:ok, Enum.map(edits, fn {{at, len}, value} -> {{offset + at, len}, value} end),
            %{state | budget: budget}}
  end

  defp parent_edits(
         %{mapping: :attribute, span: {_at, _len} = span, source: source},
         [{{0, size}, value}],
         state
       )
       when size == byte_size(source) and size > 0 do
    hold = Budget.cost(:edit, 4) + 32 * byte_size(value) + 512

    with {:ok, budget} <- Budget.reserve(state.budget, hold) do
      escaped = Escape.attribute_escape(value)
      settle_mapped_edits([{span, escaped}], hold, %{state | budget: budget})
    end
  end

  defp parent_edits(%{mapping: mapping} = region, edits, state)
       when is_list(mapping) or mapping == :attribute do
    bytes = Enum.reduce(edits, 0, fn {_span, value}, n -> n + byte_size(value) end)

    hold =
      Budget.cost(:edit, 4 * length(edits)) + SourceRegion.mapping_bytes(region) + 32 * bytes +
        512 * length(edits)

    with {:ok, budget} <- Budget.reserve(state.budget, hold),
         {:ok, mapped, state} <-
           mapped_edits(SourceRegion.mapping(region), edits, %{state | budget: budget}) do
      settle_mapped_edits(mapped, hold, state)
    end
  end

  defp encode_data_source(source, region, meta, encoding, state) do
    data = SourceMap.encode_data(source, meta, encoding)

    if region.metadata.header?,
      do:
        Escape.directive(
          data,
          region.metadata.directive_kind,
          state.analysis.regions[region.parent].source
        ),
      else: data
  end

  defp settle_mapped_edits(mapped, hold, state) do
    {words, bytes} =
      Enum.reduce(mapped, {@mapped_words * length(mapped), 0}, fn {_span, value}, {words, n} ->
        size = byte_size(value)
        {words + Budget.binary_words(size), n + Budget.binary_bytes(size)}
      end)

    with {:ok, budget} <- Budget.release(state.budget, hold),
         {:ok, budget} <- Budget.grow(budget, words, bytes),
         do: {:ok, mapped, %{state | budget: budget}}
  end

  defp mapped_edits(mapping, edits, state) do
    edits
    |> Enum.uniq()
    |> Enum.sort_by(fn {{at, len}, _value} -> {at, len} end)
    |> Enum.reduce_while({:ok, [], mapping}, fn {{start, _length}, _value} = edit,
                                                {:ok, mapped, remaining} ->
      remaining =
        Enum.drop_while(remaining, fn %{decoded_span: {at, len}} -> at + len < start end)

      case map_edit(remaining, edit) do
        {:ok, parts} -> {:cont, {:ok, [parts | mapped], remaining}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, mapped, _remaining} -> {:ok, List.flatten(mapped), state}
      error -> error
    end
  end

  defp map_edit(mapping, {{start, length}, value}) do
    finish = start + length

    segments =
      mapping
      |> Enum.take_while(fn %{decoded_span: {at, _len}} -> at <= finish end)
      |> Enum.filter(fn %{decoded_span: {at, len}} ->
        if length == 0,
          do: start >= at and start <= at + len,
          else: at < finish and at + len > start
      end)

    segments = if length == 0, do: Enum.take(segments, 1), else: segments

    if segments == [] do
      {:error, :unmapped_source_span}
    else
      map_segments(segments, start, finish, value)
    end
  end

  defp map_segments(segments, start, finish, value) do
    segments
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {segment, index}, {:ok, edits} ->
      map_segment(segment, index, start, finish, value, edits)
    end)
    |> case do
      {:ok, edits} -> {:ok, Enum.reverse(edits)}
      error -> error
    end
  end

  defp map_segment(segment, index, start, finish, value, edits) do
    %{decoded_span: {at, len}, span: {source_at, source_len}, kind: kind} = segment
    left = max(start, at)
    right = min(finish, at + len)

    if len != source_len and (left != at or right != at + len) do
      {:halt, {:error, :split_entity_span}}
    else
      span =
        if len == source_len,
          do: {source_at + left - at, right - left},
          else: {source_at, source_len}

      replacement = if index == 0, do: Escape.mapped_escape(value, kind), else: ""
      {:cont, {:ok, [{span, replacement} | edits]}}
    end
  end

  defp expanded(value, fun, state, factor, extra \\ 0) do
    hold = factor * byte_size(value) + 512 + extra

    with {:ok, budget} <- Budget.reserve(state.budget, hold) do
      result = fun.(value)

      with {:ok, budget} <- Budget.settle(budget, hold, byte_size(result) + Budget.cost(:binary)),
           do: {:ok, result, %{state | budget: budget}}
    end
  end
end

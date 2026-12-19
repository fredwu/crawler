defmodule Crawler.Parser.Callbacks do
  @moduledoc false

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Interpretation
  alias Crawler.Analysis.Occurrence
  alias Crawler.Analysis.Regions
  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans

  def prepare(analysis, opts, collection),
    do: Budget.sweeping(fn -> project(analysis, opts, collection) end)

  defp project(analysis, opts, %{occurrences: occurrences, budget: budget} = collection) do
    occurrences = Enum.reject(occurrences, &conflict?/1)
    documents = for {_id, %{facts: %{tags: _tags}} = region} <- analysis.regions, do: region
    entry = Budget.cost(:map_entry, 8 + map_size(opts))
    scratch = length(documents) * entry + Regions.read_scratch(analysis, documents)

    with {:ok, budget} <- Budget.begin_work(budget, Analysis.live_heap(analysis, collection)),
         {:ok, budget} <- Budget.reserve(budget, scratch),
         {:ok, budget} <- Budget.grow(budget, 0, entry),
         {:ok, policies, budget} <- document_policies(analysis, opts, budget) do
      {groups, members, budget} = groups(analysis, opts, occurrences, policies, budget)

      with {:ok, budget} <- Budget.release(budget, scratch) do
        {budget, heap} = Budget.finish_work(budget)
        {:ok, groups, members, Map.merge(collection, %{budget: budget, heap: heap})}
      end
    end
  catch
    {:callback_budget, error} -> error
  end

  # No text is right for a token that names more than one picture. Each picture has a
  # reference of its own, and the token's is not fetched.
  defp conflict?(%{metadata: %{css_base: :conflict}}), do: true
  defp conflict?(_occurrence), do: false

  # An element with its cell, which a reversal copies, and the cell of an id. An
  # entry without an element. A duplicate in the list of its representative, or a
  # representative in the map of them. What finds the duplicates of one element.
  @group_words 8
  @id_words 2
  @entry_words 7
  @member_words 2
  @members_words 10
  @seen_words 16

  defp groups(analysis, opts, occurrences, policies, budget) do
    root = analysis.regions[analysis.root]

    case root.kind do
      kind when kind in [:html, :xml] ->
        {groups, _occurrences, members, budget} =
          document(analysis, root, opts, policies, {occurrences, %{}, budget})

        {groups, members, budget}

      :css ->
        {kept, members, budget} =
          deduplicate(occurrences, %{}, budget, &plain?(&1, analysis))

        {groups, budget} = entries(kept, budget)
        {groups, members, budget}

      _kind ->
        {groups, budget} = entries(occurrences, budget)
        {groups, %{}, budget}
    end
  end

  def emit(groups, occurrences, opts, handler) do
    indexed = Map.new(occurrences, &{&1.id, &1})
    Enum.map(groups, &emit_group(&1, indexed, opts, handler))
  end

  def emit_bound(groups, occurrences, opts, members, handler, observer) do
    indexed = Map.new(occurrences, &{&1.id, &1})
    emit = fn id -> emit_observed(id, indexed, opts, members, handler, observer) end

    with {:ok, results} <- map_results(groups, &emit_observed_group(&1, emit)), do: results
  end

  defp emit_observed(id, indexed, opts, members, handler, observer) do
    occurrence = Map.fetch!(indexed, id)
    raw = emit_occurrence(occurrence, opts, handler)

    Map.get(members, id, [id])
    |> Enum.reduce_while(:ok, fn member, :ok ->
      case observer.(Map.fetch!(indexed, member), raw) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
        _other -> {:halt, {:error, :invalid_observer_result}}
      end
    end)
    |> case do
      :ok -> {:ok, raw}
      error -> error
    end
  end

  defp emit_observed_group({:entry, id}, emit), do: emit.(id)

  defp emit_observed_group({:element, ids, children}, emit) do
    with {:ok, results} <- map_results(ids, emit),
         {:ok, nested} <- map_results(children, &emit_observed_group(&1, emit)) do
      {:ok, combine(normalize(results), nested)}
    end
  end

  defp map_results(entries, fun) do
    result =
      Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, results} ->
        case fun.(entry) do
          {:ok, result} -> {:cont, {:ok, [result | results]}}
          error -> {:halt, error}
        end
      end)

    case result do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp entries(occurrences, budget) do
    Enum.map_reduce(occurrences, budget, fn occurrence, budget ->
      {{:entry, occurrence.id}, take!(Budget.grow(budget, @entry_words))}
    end)
  end

  defp take!({:ok, budget}), do: budget
  defp take!({:error, _reason} = error), do: throw({:callback_budget, error})

  defp document(analysis, region, opts, policies, {occurrences, members, budget}) do
    opts = Map.put(opts, :robots_nofollow, Map.fetch!(policies, region.id))
    {own, occurrences} = take_region(occurrences, region.id, region.id, analysis, [])

    {groups, _count, {occurrences, members, budget}} =
      Regions.walk_lazy(
        analysis,
        region,
        {[], 0, {occurrences, members, budget}},
        fn tag_loader, place_refs, own_children, result ->
          {:cont,
           tag_group_lazy(
             tag_loader,
             place_refs,
             own_children,
             region,
             opts,
             analysis,
             policies,
             result
           )}
        end
      )

    {own, budget} = entries(own, budget)
    {own ++ Enum.reverse(groups), occurrences, members, budget}
  end

  # The occurrences are in the order of the children of their document.
  defp tag_group_lazy(
         tag_loader,
         place_refs,
         own_children,
         region,
         opts,
         analysis,
         policies,
         {groups, count, state}
       ) do
    {found, nested, {occurrences, members, budget}} =
      take_lazy_children(place_refs, own_children, region, opts, analysis, policies, state)

    next_count = count + 1
    if rem(next_count, 32) == 0, do: Budget.collect(budget)

    emit_tag_group(
      found,
      nested,
      tag_loader,
      place_refs,
      own_children,
      opts,
      analysis,
      {groups, next_count, {occurrences, members, budget}}
    )
  end

  defp emit_tag_group(
         [],
         [],
         tag_loader,
         _place_refs,
         _own_children,
         opts,
         _analysis,
         {groups, next_count, {occurrences, members, budget}}
       ) do
    tag = tag_loader.()

    if HTMLReferences.reference_element?(tag, HTMLSpans.policy_attributes(tag), opts) do
      budget = take!(Budget.grow(budget, @group_words))
      {[{:element, [], []} | groups], next_count, {occurrences, members, budget}}
    else
      {groups, next_count, {occurrences, members, budget}}
    end
  end

  defp emit_tag_group(
         found,
         nested,
         tag_loader,
         place_refs,
         own_children,
         opts,
         analysis,
         {groups, next_count, {occurrences, members, budget}}
       ) do
    {plain, refs} = Enum.split_with(found, &plain?(&1, analysis))
    budget = take!(Budget.grow(budget, @group_words + @id_words * length(found)))

    {plain, members, budget} =
      plain
      |> ordered_plain_lazy(tag_loader, opts, place_refs, own_children)
      |> deduplicate(members, budget, fn _occurrence -> true end)

    group = {:element, Enum.map(plain ++ refs, & &1.id), nested}
    {[group | groups], next_count, {occurrences, members, budget}}
  end

  defp take_lazy_children([], [], _region, _opts, _analysis, _policies, state),
    do: {[], [], state}

  defp take_lazy_children(place_refs, [], region, _opts, analysis, _policies, state) do
    {found, state} =
      Enum.reduce(place_refs, {[], state}, fn {id, _attr_idx}, {found, {occ, members, budget}} ->
        {own, occ} = take_region(occ, id, region.id, analysis, [])
        found = if own == [], do: found, else: [own | found]
        {found, {occ, members, budget}}
      end)

    {flatten_reversed(found), [], state}
  end

  defp take_lazy_children([], own_children, region, opts, analysis, policies, state) do
    {found, nested, state} =
      Enum.reduce(own_children, {[], [], state}, fn child, result ->
        take_child(child, region, opts, analysis, policies, result)
      end)

    {flatten_reversed(found), flatten_reversed(nested), state}
  end

  defp take_lazy_children(place_refs, own_children, region, opts, analysis, policies, state) do
    merged = merge_lazy_children(place_refs, own_children)

    {found, nested, state} =
      Enum.reduce(merged, {[], [], state}, fn
        {:place, id}, {found, nested, {occ, members, budget}} ->
          {own, occ} = take_region(occ, id, region.id, analysis, [])
          found = if own == [], do: found, else: [own | found]
          {found, nested, {occ, members, budget}}

        {:region, child}, result ->
          take_child(child, region, opts, analysis, policies, result)
      end)

    {flatten_reversed(found), flatten_reversed(nested), state}
  end

  defp merge_lazy_children(place_refs, own_children) do
    tagged_places = Enum.map(place_refs, fn {id, _attr} -> {id, {:place, id}} end)
    tagged_own = Enum.map(own_children, fn child -> {child.id, {:region, child}} end)

    (tagged_places ++ tagged_own)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp flatten_reversed([]), do: []
  defp flatten_reversed([single]), do: single
  defp flatten_reversed(lists), do: lists |> Enum.reverse() |> Enum.concat()

  defp take_child(child, region, opts, analysis, policies, {found, nested, state}) do
    {occurrences, members, budget} = state
    {own, occurrences} = take_region(occurrences, child.id, region.id, analysis, [])

    if srcdoc?(child) do
      nested_opts =
        opts
        |> Map.drop([:headers, :robots_nofollow])
        |> Map.put(:content_type, "text/html")

      {groups, _own, members, budget} =
        document(analysis, child, nested_opts, policies, {own, members, budget})

      nested = if groups == [], do: nested, else: [groups | nested]
      {found, nested, {occurrences, members, budget}}
    else
      found = if own == [], do: found, else: [own | found]
      {found, nested, {occurrences, members, budget}}
    end
  end

  defp take_region([%{region: child} = occurrence | rest], child, parent, analysis, taken),
    do: take_region(rest, child, parent, analysis, [occurrence | taken])

  defp take_region([occurrence | rest] = occurrences, child, parent, analysis, taken) do
    if direct_child(occurrence.region, parent, analysis) == child,
      do: take_region(rest, child, parent, analysis, [occurrence | taken]),
      else: {Enum.reverse(taken), occurrences}
  end

  defp take_region([], _child, _parent, _analysis, taken), do: {Enum.reverse(taken), []}

  defp document_policies(analysis, opts, budget) do
    Enum.reduce_while(analysis.regions, {:ok, %{}, budget}, fn
      {id, %{kind: kind} = region}, {:ok, policies, budget} when kind in [:html, :xml] ->
        current =
          if region.parent == nil,
            do: opts,
            else:
              opts
              |> Map.drop([:headers, :robots_nofollow])
              |> Map.put(:content_type, "text/html")

        case document_policy(region, current, budget) do
          {:ok, nofollow, budget} -> {:cont, {:ok, Map.put(policies, id, nofollow), budget}}
          error -> {:halt, error}
        end

      _region, result ->
        {:cont, result}
    end)
  end

  defp document_policy(region, opts, budget) do
    cond do
      opts[:respect_robots] == false ->
        {:ok, false, budget}

      opts[:robots_nofollow] == true ->
        {:ok, true, budget}

      true ->
        Interpretation.nofollow_result(region, opts, budget)
    end
  end

  defp direct_child(id, parent, _analysis) when id == parent, do: id

  defp direct_child(id, parent, analysis) do
    case Regions.owner(analysis, id) do
      {^parent, _kind} -> id
      {nil, _kind} -> nil
      {previous, _kind} -> direct_child(previous, parent, analysis)
    end
  end

  defp srcdoc?(region), do: region.kind == :html and region.metadata[:name] == "srcdoc"

  defp plain?(%{encoding: {:source_map, _kind, _note}}, _analysis), do: false

  defp plain?(%{region: id}, %{regions: regions}) do
    case regions do
      %{^id => %{kind: kind}} -> kind in [:attribute, :css]
      _places -> true
    end
  end

  defp ordered_plain_lazy([], _tag_loader, _opts, _place_refs, _own_children), do: []

  defp ordered_plain_lazy(
         [_single] = occurrences,
         _tag_loader,
         _opts,
         _place_refs,
         _own_children
       ),
       do: occurrences

  defp ordered_plain_lazy(
         [%{element: "src"}, %{element: "srcset"}] = occurrences,
         _tag_loader,
         _opts,
         _place_refs,
         _own_children
       ),
       do: occurrences

  defp ordered_plain_lazy(
         [%{element: "srcset"} = second, %{element: "src"} = first],
         _tag_loader,
         _opts,
         _place_refs,
         _own_children
       ),
       do: [first, second]

  defp ordered_plain_lazy(occurrences, tag_loader, opts, place_refs, own_children) do
    tag = tag_loader.()
    names_by_region = lazy_region_names(tag, place_refs, own_children)
    names = HTMLReferences.tag_attributes(tag, HTMLSpans.policy_attributes(tag), opts)
    positions = names |> Enum.with_index() |> Map.new()

    Enum.sort_by(occurrences, fn occurrence ->
      name = names_by_region[occurrence.region]
      attribute = Map.get(positions, name, length(names))

      offset =
        case occurrence.span do
          {start, _length} -> start
          nil -> :infinity
        end

      {attribute, occurrence.region, offset}
    end)
  end

  defp lazy_region_names(_tag, [], own_children),
    do: Map.new(own_children, &{&1.id, &1.metadata[:name]})

  defp lazy_region_names(tag, place_refs, own_children) do
    own_names = Map.new(own_children, &{&1.id, &1.metadata[:name]})
    active = HTMLSpans.active_attributes(tag, :html)

    Enum.reduce(place_refs, own_names, fn {id, attr_idx}, acc ->
      attr = if attr_idx == 0, do: hd(tag.attributes), else: Enum.at(active, attr_idx)
      Map.put(acc, id, attr && attr.name)
    end)
  end

  defp deduplicate([], members, budget, _eligible?), do: {[], members, budget}
  defp deduplicate([occurrence], members, budget, _eligible?), do: {[occurrence], members, budget}

  defp deduplicate([%{url: url_a}, %{url: url_b}] = occurrences, members, budget, _eligible?)
       when url_a != url_b,
       do: {occurrences, members, budget}

  defp deduplicate(occurrences, members, budget, eligible?) do
    seen = Budget.heap(@seen_words, length(occurrences))
    budget = take!(Budget.reserve(budget, seen))

    {kept, _seen, own, budget} =
      Enum.reduce(occurrences, {[], %{}, %{}, budget}, &first_or_member(&1, &2, eligible?))

    own = Map.new(own, fn {representative, ids} -> {representative, Enum.reverse(ids)} end)
    budget = take!(Budget.release(budget, seen))
    {Enum.reverse(kept), Map.merge(members, own), budget}
  end

  defp first_or_member(occurrence, {kept, seen, own, budget}, eligible?) do
    key = emission_key(occurrence)

    case {eligible?.(occurrence), Map.fetch(seen, key)} do
      {true, {:ok, representative}} ->
        words = if is_map_key(own, representative), do: 0, else: @members_words
        budget = take!(Budget.grow(budget, words + @member_words))
        first = [occurrence.id, representative]
        {kept, seen, Map.update(own, representative, first, &[occurrence.id | &1]), budget}

      {true, :error} ->
        {[occurrence | kept], Map.put(seen, key, occurrence.id), own, budget}

      {false, _found} ->
        {[occurrence | kept], seen, own, budget}
    end
  end

  defp emission_key(occurrence),
    do: {occurrence.value, occurrence.url, Analysis.context_key(occurrence.context)}

  defp emit_group({:entry, id}, indexed, opts, handler),
    do: emit_occurrence(Map.fetch!(indexed, id), opts, handler)

  defp emit_group({:element, ids, children}, indexed, opts, handler) do
    result =
      ids |> Enum.map(&emit_occurrence(Map.fetch!(indexed, &1), opts, handler)) |> normalize()

    nested = Enum.map(children, &emit_group(&1, indexed, opts, handler))
    combine(result, nested)
  end

  defp emit_occurrence(occurrence, opts, handler) do
    handler.(Occurrence.handler_element(occurrence), Occurrence.handler_options(occurrence, opts))
  end

  defp normalize([]), do: nil
  defp normalize([result]), do: result
  defp normalize(results), do: results

  defp combine(result, []), do: result
  defp combine(nil, [result]), do: result
  defp combine(nil, results), do: results
  defp combine(result, results) when not is_list(result), do: [result | results]
  defp combine(results, extra), do: results ++ extra
end

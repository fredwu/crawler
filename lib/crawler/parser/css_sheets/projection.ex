defmodule Crawler.Parser.CssSheets.Projection do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLReferences
  alias Crawler.Limits
  alias Crawler.Parser.CssParser.Variables
  alias Crawler.URL

  @metadata_bytes 16_384

  def empty_context, do: %{css_tokens: %{}, css_references: %{}, css_revision: []}

  def merge_context(left, right) do
    %{
      css_tokens: Map.merge(left.css_tokens, right.css_tokens),
      css_references: Map.merge(left.css_references, right.css_references),
      css_revision: [right.css_revision | List.wrap(left.css_revision)]
    }
  end

  def empty_group do
    %{
      sheets: %{},
      slots: %{},
      sheet_receipts: %{},
      next: 0,
      pending: MapSet.new(),
      joined: MapSet.new(),
      failed: MapSet.new(),
      receipts: %{},
      emitted: MapSet.new(),
      revision: nil,
      outcome: nil,
      output_receipt: nil,
      output_bytes: 0
    }
  end

  def resolve_picture(%{token: %{value: value}, base_url: base}), do: resolve_value(value, base)

  def resolve_value(value, base) do
    if HTMLReferences.local_reference?(value) do
      nil
    else
      case URL.resolve(value, base) do
        {:ok, url} -> url
        :skip -> nil
      end
    end
  end

  def prepare_group(raw, opts) do
    source = raw.source_revision

    sheets =
      Enum.map(raw.sheets, fn sheet ->
        id = {source, sheet.id, sheet.base}
        tagged = fn items -> Enum.map(items, &Map.put(&1, :sheet_id, id)) end

        %{
          sheet
          | id: id,
            bindings: tagged.(sheet.bindings),
            registrations: tagged.(sheet.registrations),
            uses: tagged.(sheet.uses)
        }
        |> Map.put(:region_id, sheet.id)
        |> Map.put(:source_revision, source)
        |> Map.put(
          :imports,
          Enum.reject(
            Enum.map(Map.get(sheet, :imports, []), &resolve_value(&1.value, sheet.base)),
            &is_nil/1
          )
        )
      end)

    {:ok,
     %{
       style_group: raw.style_group,
       source_revision: source,
       sheets: sheets,
       failed: Map.get(raw, :failed, []),
       joined: Enum.filter([opts[:url], opts[:referrer_url]], &is_binary/1)
     }}
  end

  def compute_input_bytes(group) do
    2 * (compute_receipt_bytes(:maps.iterator(group.receipts), 0) + group.output_bytes) +
      @metadata_bytes
  end

  def adopt_snapshot_result(snapshot, budget) do
    with {:ok, budget} <- Budget.reserve(budget, 512),
         {:ok, budget} <- Budget.charge(budget, compute_input_bytes(snapshot.group)),
         {:ok, budget} <- Budget.release(budget, 512),
         do: {:ok, budget}
  end

  def compute_result(snapshot, opts, budget) do
    count = map_size(snapshot.group.sheets)
    scratch = 512 + Budget.cost(:list_cell, 10 * count)

    with {:ok, budget} <- adopt_snapshot_result(snapshot, budget),
         {:ok, budget} <- Budget.reserve(budget, scratch) do
      sheets = snapshot.group.sheets |> Map.values() |> Enum.sort_by(& &1.order)
      limits = Keyword.put(Limits.css(opts), :graph_revision, snapshot.revision)

      with {:ok, outcome, budget} <-
             Variables.analyze_result(
               sheets,
               MapSet.size(snapshot.group.pending) == 0,
               limits,
               budget
             ),
           {:ok, budget} <- Budget.release(budget, scratch) do
        finish_compute(outcome, snapshot, budget)
      end
    end
  end

  def project(pictures, request, group, revision) do
    {:ok, context, _budget} =
      project_result(pictures, request, group, revision, Budget.unlimited())

    context
  end

  def project_result(pictures, request, group, revision, budget) do
    case projection_result(pictures, request, group, revision, budget) do
      {:ok, context, _urls, budget} -> {:ok, context, budget}
      error -> error
    end
  end

  def projection_result(pictures, request, group, revision, budget) do
    budget = projection_take!(Budget.reserve(budget, 1024))
    {pictures, budget, held} = projection_pictures(pictures, budget, 1024)
    {own, tokens, budget, held} = sheet_tokens(pictures, request.sheets, budget, held)
    {covered, cache, budget, held} = covered_urls(request.sheets, tokens, budget, held)

    {extras, urls, _seen, _cache, budget, held} =
      Enum.reduce(
        pictures,
        {[], [], MapSet.new(), cache, budget, held},
        &collect_picture_reference(&1, group.emitted, own, covered, &2)
      )

    budget = projection_take!(Budget.charge(budget, Budget.cost(:context, 3)))

    region =
      case request.sheets do
        [sheet | _] -> sheet.region_id
        [] -> :settlement
      end

    context = %{
      css_tokens: tokens,
      css_references: %{region => Enum.reverse(extras)},
      css_revision: revision
    }

    urls = Enum.reverse(urls)
    {:ok, context, urls, projection_take!(Budget.release(budget, held))}
  catch
    {:css_projection_budget, reason} -> {:error, reason}
  end

  defp finish_compute(%{status: {:limited, limit}}, _snapshot, _budget),
    do: {:error, {:limit, {:css_graph, limit}}}

  defp finish_compute(%{status: :ok} = outcome, snapshot, budget) do
    with {:ok, budget} <-
           Budget.charge(
             budget,
             Budget.cost(:context, 2) + Budget.cost(:map_entry, map_size(snapshot.group))
           ),
         {:ok, context, urls, budget} <-
           projection_result(
             outcome.pictures,
             snapshot.request,
             snapshot.group,
             snapshot.revision,
             budget
           ) do
      {:ok, %{outcome: outcome, context: context, urls: urls}, budget}
    end
  end

  defp compute_receipt_bytes(iterator, bytes) do
    case :maps.next(iterator) do
      :none -> bytes
      {_receipt, size, next} -> compute_receipt_bytes(next, bytes + size)
    end
  end

  defp sheet_tokens(_pictures, [], budget, held), do: {MapSet.new(), %{}, budget, held}

  defp sheet_tokens(pictures, sheets, budget, held) do
    # Index pictures by token_sheet once so projection scales O(S + P) instead of O(S * P).
    index_bytes =
      Budget.cost(:map_entry, length(sheets) * 2) + Budget.cost(:list_cell, length(pictures))

    budget = projection_take!(Budget.reserve(budget, index_bytes))
    held = held + index_bytes
    own = MapSet.new(sheets, & &1.id)

    by_sheet =
      Enum.reduce(pictures, %{}, fn picture, acc ->
        if MapSet.member?(own, picture.token_sheet),
          do: Map.update(acc, picture.token_sheet, [picture], &[picture | &1]),
          else: acc
      end)

    {tokens, budget} =
      Enum.reduce(sheets, {%{}, budget}, fn sheet, {tokens, budget} ->
        budget = projection_take!(Budget.charge(budget, Budget.cost(:map_entry)))
        own_pictures = by_sheet |> Map.get(sheet.id, []) |> Enum.reverse()

        case Variables.picture_spans_result(own_pictures, sheet.id, budget) do
          {:ok, spans, budget} -> {Map.put(tokens, sheet.region_id, spans), budget}
          {:error, reason} -> throw({:css_projection_budget, reason})
        end
      end)

    {own, tokens, budget, held}
  end

  defp covered_urls(sheets, tokens, budget, held) do
    Enum.reduce(sheets, {MapSet.new(), %{}, budget, held}, fn sheet, acc ->
      Enum.reduce(Map.get(tokens, sheet.region_id, []), acc, &projection_covered(&1, sheet, &2))
    end)
  end

  # A settlement of an archive marks pictures as emitted and finds none of them, so the
  # sheet that has a picture's token finds it at each revision.
  defp collect_picture_reference(picture, emitted, own, covered, acc) do
    {extras, urls, seen, cache, budget, held} = acc

    {url, cache, budget, held} =
      projection_url(picture.token.value, picture.base_url, cache, budget, held)

    {urls, seen, budget, held} = track_picture_url(url, urls, seen, budget, held)

    {extras, budget, held} =
      maybe_add_extra_picture(picture, url, emitted, own, covered, extras, budget, held)

    {extras, urls, seen, cache, budget, held}
  end

  defp track_picture_url(url, urls, seen, budget, held) do
    if is_nil(url) or MapSet.member?(seen, url) do
      {urls, seen, budget, held}
    else
      budget = projection_take!(Budget.charge(budget, Budget.cost(:list_cell)))
      bytes = Budget.cost(:map_entry) + Budget.cost(:list_cell)
      budget = projection_take!(Budget.reserve(budget, bytes))
      {[url | urls], MapSet.put(seen, url), budget, held + bytes}
    end
  end

  defp maybe_add_extra_picture(picture, url, emitted, own, covered, extras, budget, held) do
    skip? =
      is_nil(url) or MapSet.member?(covered, url) or
        (MapSet.member?(emitted, url) and not MapSet.member?(own, picture.token_sheet))

    if skip? do
      {extras, budget, held}
    else
      budget = projection_take!(Budget.charge(budget, Budget.cost(:list_cell)))
      budget = projection_take!(Budget.reserve(budget, Budget.cost(:list_cell)))
      {[picture | extras], budget, held + Budget.cost(:list_cell)}
    end
  end

  # The pictures of a token that names more than one are references of their own.
  defp projection_covered(%{conflict?: true}, _sheet, result), do: result

  defp projection_covered(token, sheet, {covered, cache, budget, held}) do
    {url, cache, budget, held} =
      projection_url(token.value, Map.get(token, :base, sheet.base), cache, budget, held)

    budget = projection_take!(Budget.reserve(budget, Budget.cost(:map_entry)))
    {MapSet.put(covered, url), cache, budget, held + Budget.cost(:map_entry)}
  end

  defp projection_pictures(pictures, budget, held) do
    {pictures, budget, held} =
      Enum.reduce(pictures, {[], budget, held}, fn picture, {pictures, budget, held} ->
        scratch = Budget.cost(:binary) + byte_size(picture.token.value)
        budget = projection_take!(Budget.reserve(budget, scratch))
        local? = HTMLReferences.local_reference?(picture.token.value)
        budget = projection_take!(Budget.release(budget, scratch))

        if local? do
          {pictures, budget, held}
        else
          bytes = Budget.cost(:list_cell, 2)
          budget = projection_take!(Budget.reserve(budget, bytes))
          {[picture | pictures], budget, held + bytes}
        end
      end)

    {Enum.reverse(pictures), budget, held}
  end

  defp projection_url(value, base, cache, budget, held) do
    key = {value, base}

    case Map.fetch(cache, key) do
      {:ok, url} ->
        {url, cache, budget, held}

      :error ->
        resolve_cached_url(key, value, base, cache, budget, held)
    end
  end

  defp resolve_cached_url(key, value, base, cache, budget, held) do
    bytes = Budget.cost(:map_entry) + 64
    budget = projection_take!(Budget.reserve(budget, bytes))

    {url, budget} =
      case URL.resolve_result(value, base, budget) do
        {:ok, url, budget} -> {url, budget}
        {:skip, budget} -> {nil, budget}
        {:error, reason} -> throw({:css_projection_budget, reason})
      end

    {url, Map.put(cache, key, url), budget, held + bytes}
  end

  defp projection_take!({:ok, budget}), do: budget
  defp projection_take!({:error, reason}), do: throw({:css_projection_budget, reason})
end

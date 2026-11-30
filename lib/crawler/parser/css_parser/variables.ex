defmodule Crawler.Parser.CssParser.Variables do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.CssParser.Facts
  alias Crawler.Parser.CssParser.VariableGraph
  alias Crawler.URL

  defmodule LimitError do
    @moduledoc false

    defexception [:limit]

    @impl true
    def message(%{limit: limit}), do: "CSS graph exceeded #{limit} limit"
  end

  def sheet_result(analysis, id, base, order, budget) do
    budget = take!(Budget.charge(budget, Budget.cost(:context)))
    {bindings, budget} = tag(analysis.bindings, :binding, id, base, budget)
    {registrations, budget} = tag(analysis.registrations, :registration, id, base, budget)
    {uses, budget} = tag(analysis.uses, :use, id, base, budget)

    {:ok,
     %{
       id: id,
       base: base,
       order: order,
       bindings: bindings,
       registrations: registrations,
       uses: uses
     }, budget}
  catch
    {:css_budget, reason} -> {:error, reason}
  end

  @doc """
  The tokens of a sheet that pictures are fetched by, each once. An unregistered
  property's relative URL resolves against the sheet that uses it, so a token can name
  another picture than the base of its own sheet gives. It then has the `:base` that
  gives it. A token that names more than one picture is a `:conflict?`, and its base
  gives the first of them.
  """
  def picture_spans_result(pictures, sheet_id, budget) do
    budget = take!(Budget.reserve(budget, 512))

    {entries, order, budget, held} =
      Enum.reduce(pictures, {%{}, [], budget, 512}, fn
        %{token_sheet: ^sheet_id} = picture, result -> name_picture(picture, result)
        _picture, result -> result
      end)

    {tokens, budget} = Enum.reduce(order, {[], budget}, &named_token(entries[&1], &2))
    {:ok, tokens, take!(Budget.release(budget, held))}
  catch
    {:css_budget, reason} -> {:error, reason}
  end

  defp name_picture(%{token: token} = picture, {entries, order, budget, held}) do
    identity = {token.start, token.length}
    entry = entries[identity]
    {named, budget} = name(picture, entry, budget)

    cond do
      is_nil(named) ->
        {entries, order, budget, held}

      is_nil(entry) ->
        bytes = Budget.cost(:map_entry) + Budget.cost(:list_cell) + 64 + url_bytes(named)
        budget = take!(Budget.reserve(budget, bytes))
        budget = take!(Budget.charge(budget, Budget.cost(:list_cell)))
        {Map.put(entries, identity, named), [identity | order], budget, held + bytes}

      true ->
        more = max(url_bytes(named) - url_bytes(entry), 0)
        budget = take!(Budget.reserve(budget, more))
        {Map.put(entries, identity, named), order, budget, held + more}
    end
  end

  # The URL of an entry is not resolved until another base must be compared with it.
  defp name(%{base_url: base}, %{base: base} = entry, budget), do: {entry, budget}

  defp name(%{token: token, token_base: base, base_url: base}, nil, budget) when not is_nil(base),
    do: {%{token: token, url: nil, own?: true, base: base, conflict?: false}, budget}

  defp name(%{token: token, token_base: own, base_url: base}, entry, budget)
       when is_binary(own) and is_binary(base) do
    {left, budget} = named_url(token, own, budget)
    {right, budget} = if base == own, do: {left, budget}, else: named_url(token, base, budget)
    own? = left == right
    base = if own?, do: own, else: base
    named = %{token: token, url: right, own?: own?, base: base, conflict?: false}
    compare(if(right, do: named), entry, budget)
  end

  defp name(_picture, entry, budget), do: {entry, budget}

  defp compare(named, nil, budget), do: {named, budget}
  defp compare(nil, entry, budget), do: {entry, budget}

  # Pictures come in no certain order, so the least of them gives a token's base.
  defp compare(named, entry, budget) do
    {url, budget} =
      if entry.url, do: {entry.url, budget}, else: named_url(entry.token, entry.base, budget)

    conflict? = entry.conflict? or url != named.url
    least = Enum.min_by([%{entry | url: url}, named], &{&1.url, not &1.own?, &1.base})
    {%{least | conflict?: conflict?}, budget}
  end

  defp named_url(%{value: value}, base, budget) when is_binary(value) do
    before = budget.retained
    {url, budget} = resolved_url_result(value, base, budget)
    {url, take!(Budget.refund(budget, budget.retained - before))}
  end

  defp named_url(_token, _base, budget), do: {nil, budget}

  defp url_bytes(%{url: nil}), do: 0
  defp url_bytes(%{url: url}), do: Budget.cost(:binary) + byte_size(url)

  # The order of the identities is that of the last first.
  defp named_token(%{token: token, own?: true, conflict?: false}, {tokens, budget}),
    do: {[token | tokens], budget}

  defp named_token(%{token: token, base: base, conflict?: conflict?}, {tokens, budget}) do
    budget = take!(Budget.charge(budget, Budget.cost(:map_entry, 2)))
    token = Map.put(token, :base, base)
    token = if conflict?, do: Map.put(token, :conflict?, true), else: token
    {[token | tokens], budget}
  end

  def analyze(sheets, fallbacks? \\ true, opts \\ []) do
    {:ok, outcome, _budget} = analyze_result(sheets, fallbacks?, opts, Budget.unlimited())
    outcome
  end

  def analyze_result(sheets, fallbacks?, opts, budget),
    do: VariableGraph.run_result(sheets, fallbacks?, opts, budget)

  defp resolved_url_result(value, base, budget) do
    case URL.resolve_result(value, base, budget) do
      {:ok, url, budget} -> {url, budget}
      {:skip, budget} -> {nil, budget}
      {:error, reason} -> throw({:css_budget, reason})
    end
  end

  # The fields of its sheet in a fact.
  @tag_words 2

  defp tag(facts, kind, id, base, budget, tagged \\ [])
  defp tag(<<>>, _kind, _id, _base, budget, tagged), do: {Enum.reverse(tagged), budget}

  defp tag(facts, kind, id, base, budget, tagged) do
    {words, bytes} = Facts.cost(facts)
    budget = take!(Budget.grow(budget, words + @tag_words, bytes, facts: 1))
    {item, facts} = Facts.next(facts, kind)
    tag(facts, kind, id, base, budget, [tagged(item, id, base) | tagged])
  end

  # The maps of one shape share their keys.
  defp tagged(%{name: name, urls: urls, aliases: aliases, rule_id: rule}, id, base),
    do: %{name: name, urls: urls, aliases: aliases, rule_id: rule, sheet_id: id, base: base}

  defp tagged(%{name: name, fallback: fallback, rule_id: rule}, id, base),
    do: %{name: name, fallback: fallback, rule_id: rule, sheet_id: id, base: base}

  defp tagged(%{name: name, syntax_url?: syntax_url?, initial: initial}, id, base),
    do: %{name: name, syntax_url?: syntax_url?, initial: initial, sheet_id: id, base: base}

  defp take!({:ok, budget}), do: budget
  defp take!({:error, reason}), do: throw({:css_budget, reason})
end

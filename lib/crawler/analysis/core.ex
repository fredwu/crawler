defmodule Crawler.Analysis.Core do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLSpans

  def live_heap(_analysis, %{heap: heap}), do: heap
  def live_heap(%{allocation: %{heap: heap}}, _collection), do: heap

  def continuation_budget(
        %{budget: base, revision: revision},
        %{source_revision: revision, budget: %Budget{} = budget}
      ) do
    validate_budget(base, budget)
  end

  def continuation_budget(_analysis, _continuation), do: {:error, :invalid_budget_continuation}

  def validate_budget(base, %Budget{} = budget) do
    valid =
      budget.limit == base.limit and budget.caps == base.caps and budget.scratch == 0 and
        is_integer(budget.retained) and is_integer(budget.peak) and is_map(budget.counts) and
        budget.retained >= base.retained and budget.peak >= base.peak and
        budget.peak >= budget.retained and budget.peak <= budget.limit and
        Map.keys(budget.counts) == Map.keys(base.counts) and
        Enum.all?(base.counts, fn {key, value} ->
          n = budget.counts[key]
          is_integer(n) and n >= value and n <= budget.caps[key]
        end)

    if valid, do: {:ok, budget}, else: {:error, :invalid_budget_continuation}
  end

  def validate_budget(_base, _budget), do: {:error, :invalid_budget_continuation}

  def policy_scratch(tag), do: HTMLSpans.policy_scratch(tag.attributes)

  def adopt(budget, term), do: adopt_term(budget, term, 0)

  defp adopt_term(_budget, _term, depth) when depth > 256, do: {:error, {:limit, :analysis_depth}}

  defp adopt_term(budget, term, _depth) when is_binary(term),
    do: Budget.charge(budget, byte_size(term) + Budget.cost(:binary))

  defp adopt_term(budget, [], _depth), do: {:ok, budget}

  defp adopt_term(budget, [head | tail], depth) do
    with {:ok, budget} <- Budget.charge(budget, Budget.cost(:list_cell)),
         {:ok, budget} <- adopt_term(budget, head, depth + 1),
         do: adopt_term(budget, tail, depth)
  end

  defp adopt_term(budget, term, depth) when is_map(term) do
    with {:ok, budget} <- Budget.charge(budget, Budget.cost(:json_container)),
         do: adopt_map(budget, :maps.iterator(term), depth)
  end

  defp adopt_term(budget, term, depth) when is_tuple(term) do
    with {:ok, budget} <- Budget.charge(budget, 16 + 8 * tuple_size(term)),
         do: adopt_tuple(budget, term, 0, depth)
  end

  defp adopt_term(budget, _term, _depth), do: Budget.charge(budget, 16)

  defp adopt_map(budget, iterator, depth) do
    case :maps.next(iterator) do
      :none ->
        {:ok, budget}

      {key, value, next} ->
        with {:ok, budget} <- Budget.charge(budget, Budget.cost(:map_entry)),
             {:ok, budget} <- adopt_term(budget, key, depth + 1),
             {:ok, budget} <- adopt_term(budget, value, depth + 1),
             do: adopt_map(budget, next, depth)
    end
  end

  defp adopt_tuple(budget, tuple, index, _depth) when index == tuple_size(tuple),
    do: {:ok, budget}

  defp adopt_tuple(budget, tuple, index, depth) do
    with {:ok, budget} <- adopt_term(budget, elem(tuple, index), depth + 1),
         do: adopt_tuple(budget, tuple, index + 1, depth)
  end
end

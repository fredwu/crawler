defmodule Crawler.ImportMap do
  @moduledoc false
  alias Crawler.Analysis.Budget
  alias Crawler.URL

  # A map of specifiers with its scopes.
  @map_words 12
  # A specifier with its place in a map, and a scope with its cells while they are
  # sorted.
  @binding_words 14
  @scope_words 24
  # The size of a scope with its pair and its place in the index of the sizes.
  @index_words 16
  # A large map that gets another key has one new node in each of its levels.
  @node_words 17

  def empty, do: %{imports: %{}, scopes: []}

  def from_located_result(decoded, base, budget) do
    case from_located_attempt(decoded, base, budget) do
      {:error, reason, latest} ->
        with {:ok, latest} <- Budget.release(latest, latest.scratch - budget.scratch),
             {:ok, latest} <- Budget.shrink(latest, Budget.growth(latest, budget)),
             do: {:error, reason, latest}

      result ->
        result
    end
  end

  defp from_located_attempt({:object, pairs}, base, budget) when is_binary(base) do
    with {:ok, budget} <- grow(budget, @map_words),
         {:ok, imports, budget} <- specifier_map(member(pairs, "imports"), base, budget),
         {:ok, scopes, budget} <- scopes(member(pairs, "scopes"), base, budget) do
      {:ok, %{imports: imports, scopes: scopes}, budget}
    end
  end

  defp from_located_attempt(_decoded, _base, budget), do: {:error, :invalid_import_map, budget}

  def merge_result(new, old, budget) do
    index = Budget.heap(@index_words, length(old.scopes))

    with {:ok, budget} <- Budget.reserve(budget, index),
         words =
           @map_words + merge_words(map_size(new.imports), map_size(old.imports)) +
             scope_words(new.scopes, old.scopes),
         {:ok, budget} <- Budget.release(budget, index),
         {:ok, budget} <- Budget.grow(budget, words) do
      imports = Map.merge(new.imports, old.imports)
      {:ok, %{imports: imports, scopes: merge_scopes(new.scopes, old.scopes)}, budget}
    end
  end

  # Maps of up to 32 keys are copied. Larger ones share what did not change.
  defp merge_words(0, _size), do: 0
  defp merge_words(_size, 0), do: 0
  defp merge_words(left, right) when left + right <= 32, do: 2 * (left + right) + 5

  defp merge_words(left, right) do
    levels = 1 + div(length(Integer.digits(max(left, right), 2)), 4)
    min(min(left, right) * @node_words * levels, @binding_words * (left + right))
  end

  defp scope_words([], []), do: 0

  defp scope_words(new, old) do
    sizes = Map.new(old, fn {prefix, imports} -> {prefix, map_size(imports)} end)

    Enum.reduce(new, @scope_words * (length(new) + length(old)), fn {prefix, imports}, words ->
      words + merge_words(map_size(imports), Map.get(sizes, prefix, 0))
    end)
  end

  def resolve_result(specifier, %{imports: imports, scopes: scopes}, base, budget)
      when is_binary(specifier) and is_binary(base) do
    case classify(specifier, base, budget) do
      {:skip, budget} ->
        {:unmapped, budget}

      {:ok, kind, normalized, budget} ->
        case scoped_match(scopes, normalized, base) do
          :miss -> finish_match(match_imports(imports, normalized), kind, normalized, budget)
          match -> finish_match(match, kind, normalized, budget)
        end

      error ->
        error
    end
  end

  def resolve_result(_specifier, _map, _base, budget), do: {:unmapped, budget}

  defp member(pairs, key) do
    case List.keyfind(pairs, key, 0) do
      nil -> :absent
      {_key, value} -> {:present, value}
    end
  end

  defp specifier_map(:absent, _base, budget), do: {:ok, %{}, budget}

  defp specifier_map({:present, {:object, pairs}}, base, budget),
    do: normalize_pairs(pairs, base, budget)

  defp specifier_map(_value, _base, budget), do: {:error, :invalid_import_map, budget}

  defp scopes(:absent, _base, budget), do: {:ok, [], budget}

  defp scopes({:present, {:object, pairs}}, base, budget) do
    with {:ok, scopes, budget} <- each(pairs, [], budget, &normalize_scope(&1, base, &2, &3)),
         do: {:ok, sort_scopes(scopes), budget}
  end

  defp scopes(_value, _base, budget), do: {:error, :invalid_import_map, budget}

  defp normalize_scope({key, {:object, entries}}, base, acc, budget) when key != "" do
    case resolve_url(key, base, budget) do
      {:ok, prefix, budget} ->
        with {:ok, imports, budget} <- normalize_pairs(entries, base, budget),
             {:ok, budget} <- grow(budget, @scope_words, 0, facts: 1) do
          acc =
            if List.keymember?(acc, prefix, 0),
              do: acc,
              else: [{prefix, imports} | acc]

          {:ok, acc, budget}
        end

      {:skip, budget} ->
        {:ok, acc, budget}

      error ->
        error
    end
  end

  defp normalize_scope(_entry, _base, acc, budget), do: {:ok, acc, budget}

  defp normalize_pairs(pairs, base, budget),
    do: each(pairs, %{}, budget, &normalize_pair(&1, base, &2, &3))

  defp normalize_pair({"", _value}, _base, acc, budget), do: {:ok, acc, budget}

  defp normalize_pair({key, value}, base, acc, budget) do
    with {:ok, budget} <- grow(budget, @binding_words, 0, facts: 1) do
      case normalize_key(key, base, budget) do
        {:ok, normalized, budget} ->
          case normalize_address(text(value), base, String.ends_with?(key, "/"), budget) do
            {:ok, address, budget} -> {:ok, Map.put_new(acc, normalized, address), budget}
            {:ignore, budget} -> {:ok, acc, budget}
            error -> error
          end

        {:ignore, budget} ->
          {:ok, acc, budget}

        error ->
          error
      end
    end
  end

  defp normalize_key(key, base, budget) do
    if url_like?(key) do
      case resolve_url(key, base, budget) do
        {:skip, budget} -> {:ignore, budget}
        result -> result
      end
    else
      # A context that outlives the source has the specifier, but not the source.
      size = byte_size(key)

      with {:ok, budget} <-
             grow(budget, Budget.binary_words(size), Budget.binary_bytes(size)),
           do: {:ok, :binary.copy(key), budget}
    end
  end

  # The resolver charges the bytes of the URL.
  defp resolve_url(value, base, budget) do
    with {:ok, url, budget} <- URL.resolve_result(value, base, budget),
         {:ok, budget} <- grow(budget, Budget.binary_words(byte_size(url))),
         do: {:ok, url, budget}
  end

  defp normalize_address(nil, _base, _prefix, budget), do: {:ok, :blocked, budget}

  defp normalize_address(value, base, prefix?, budget) when is_binary(value) do
    case resolve_url(value, base, budget) do
      {:ok, url, budget} ->
        if prefix? and not String.ends_with?(url, "/"),
          do: {:ignore, budget},
          else: {:ok, url, budget}

      {:skip, budget} ->
        if prefix? and not String.ends_with?(value, "/"),
          do: {:ignore, budget},
          else: {:ok, :blocked, budget}

      error ->
        error
    end
  end

  defp normalize_address(_value, _base, _prefix, budget), do: {:ignore, budget}

  defp classify(specifier, base, budget) do
    if url_like?(specifier) do
      case URL.resolve_result(specifier, base, budget) do
        {:ok, url, budget} -> {:ok, :url, url, budget}
        other -> other
      end
    else
      {:ok, :bare, specifier, budget}
    end
  end

  defp scoped_match(scopes, normalized, base) do
    Enum.reduce_while(scopes, :miss, fn {prefix, imports}, :miss ->
      if prefix == base or (String.ends_with?(prefix, "/") and String.starts_with?(base, prefix)) do
        scoped_match_result(match_imports(imports, normalized))
      else
        {:cont, :miss}
      end
    end)
  end

  defp scoped_match_result(:miss), do: {:cont, :miss}
  defp scoped_match_result(match), do: {:halt, match}

  defp match_imports(imports, normalized) do
    case Map.fetch(imports, normalized) do
      {:ok, address} ->
        {:exact, address}

      :error ->
        Enum.reduce(imports, :miss, &match_prefix(&1, &2, normalized))
    end
  end

  defp match_prefix({key, address}, best, normalized) do
    if String.ends_with?(key, "/") and String.starts_with?(normalized, key) and
         (best == :miss or byte_size(key) > byte_size(elem(best, 1))),
       do: {:prefix, key, address},
       else: best
  end

  defp finish_match(:miss, :url, normalized, budget), do: {:ok, normalized, budget}
  defp finish_match(:miss, _kind, _normalized, budget), do: {:unmapped, budget}
  defp finish_match({:exact, :blocked}, _kind, _normalized, budget), do: {:blocked, budget}
  defp finish_match({:exact, address}, _kind, _normalized, budget), do: {:ok, address, budget}
  defp finish_match({:prefix, _key, :blocked}, _kind, _normalized, budget), do: {:blocked, budget}

  defp finish_match({:prefix, key, address}, _kind, normalized, budget) do
    rest = binary_part(normalized, byte_size(key), byte_size(normalized) - byte_size(key))

    case URL.resolve_result(rest, address, budget) do
      {:ok, url, budget} ->
        if String.starts_with?(url, address), do: {:ok, url, budget}, else: {:blocked, budget}

      {:skip, budget} ->
        {:blocked, budget}

      error ->
        error
    end
  end

  defp merge_scopes(new, old) do
    new = Map.new(new)
    old = Map.new(old)

    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.map(fn prefix ->
      {prefix, Map.merge(Map.get(new, prefix, %{}), Map.get(old, prefix, %{}))}
    end)
    |> sort_scopes()
  end

  defp sort_scopes(scopes),
    do: Enum.sort_by(scopes, fn {prefix, _imports} -> -byte_size(prefix) end)

  defp each(items, acc, budget, fun) do
    Enum.reduce_while(items, {:ok, acc, budget}, fn item, {:ok, acc, budget} ->
      case fun.(item, acc, budget) do
        {:ok, acc, budget} -> {:cont, {:ok, acc, budget}}
        error -> {:halt, error}
      end
    end)
  end

  defp grow(budget, words, bytes \\ 0, counters \\ []),
    do: ledger_result(Budget.grow(budget, words, bytes, counters), budget)

  defp ledger_result({:ok, budget}, _previous), do: {:ok, budget}
  defp ledger_result({:error, reason}, budget), do: {:error, reason, budget}

  defp text({:str, value, _at, _len}), do: value
  defp text(value), do: value

  defp url_like?(specifier) do
    String.starts_with?(specifier, "/") or String.starts_with?(specifier, "./") or
      String.starts_with?(specifier, "../") or specifier =~ ~r/^[A-Za-z][A-Za-z0-9+.-]*:/
  end
end

defmodule Crawler.Store.Retained do
  @moduledoc false

  def bytes(term, limit) when is_integer(limit) and limit >= 0 do
    measure(term, limit, :retained)
  end

  def copy_bytes(term, limit) when is_integer(limit) and limit >= 0 do
    measure(term, limit, :copy)
  end

  def return_bytes(term, certificate, limit) when is_integer(limit) and limit >= 0 do
    with {:ok, copy} <- copy_bytes(term, limit),
         {:ok, backing} <-
           backings([{term, {:known, certificate}, 0}], 0, first_work(), limit - copy) do
      {:ok, copy + backing}
    end
  end

  defp measure(term, limit, mode) do
    case walk([{term, 0}], 0, first_work(), limit, mode) do
      {:ok, bytes} -> {:ok, bytes}
      :limited -> {:error, {:limit, :max_retained_bytes}}
    end
  end

  # A map of at most this many entries keeps its keys and values in two arrays.
  # A larger one is a tree: an entry takes three words, and each of its nodes,
  # of which there are fewer than entries, two more. Nodes on a path that a few
  # keys share add to that.
  @flat_map 32

  # What the walk's own pending work may take, under the callers' workspace.
  @continuation_limit 65_536
  # A map iterator holds one batch of entries, four words each, however large
  # the map is: the VM ends a batch when the reductions of one schedule are
  # spent, after fewer than 1,000 entries. The rest of an entry's tariff pays
  # the garbage that the batch leaves.
  @iterator_batch 1_024
  @iterator_entry 48
  @iterator_header 512

  defp walk(items, bytes, work, limit, mode), do: walk(items, bytes, work, limit, mode, 0)

  # A measure visits this many terms at most. The Store answers every crawl, so its
  # turn must stay short. Another process may take as long as a page of some
  # thousand links needs.
  @max_work 100_000
  @max_process_work 2_000_000

  @doc "The work that a measure begins with, to end after the terms that it may visit."
  def first_work do
    case Process.info(self(), :registered_name) do
      {:registered_name, Crawler.Store} -> 0
      _other -> @max_work - @max_process_work
    end
  end

  defp walk(_items, bytes, work, limit, _mode, _space) when bytes > limit or work > @max_work,
    do: :limited

  defp walk([], bytes, _work, _limit, _mode, _space), do: {:ok, bytes}

  defp walk([{_term, depth} | _], _bytes, _work, _limit, _mode, _space) when depth > 256,
    do: :limited

  defp walk([{:release, cost, :workspace} | rest], bytes, work, limit, mode, space),
    do: walk(rest, bytes, work, limit, mode, space - cost)

  defp walk([{:tuple, _term, 0, _depth} | rest], bytes, work, limit, mode, space),
    do: walk(rest, bytes, work, limit, mode, space - 256)

  defp walk([{:tuple, term, index, depth} | rest], bytes, work, limit, mode, space),
    do:
      walk(
        [{elem(term, index - 1), depth + 1}, {:tuple, term, index - 1, depth} | rest],
        bytes + 8,
        work + 1,
        limit,
        mode,
        space
      )

  defp walk([{:map, iterator, depth, cost, size} | rest], bytes, work, limit, mode, space) do
    case :maps.next(iterator) do
      :none ->
        walk(rest, bytes, work, limit, mode, space - cost)

      {key, value, iterator} ->
        walk(
          push(
            key,
            depth + 1,
            push(value, depth + 1, [{:map, iterator, depth, cost, size} | rest])
          ),
          bytes + entry_bytes(size, key),
          work + 1,
          limit,
          mode,
          space
        )
    end
  end

  defp walk([{term, depth} | rest], bytes, work, limit, mode, space) do
    cond do
      is_binary(term) ->
        walk(rest, bytes + binary_bytes(term, mode), work + 1, limit, mode, space)

      is_bitstring(term) ->
        :limited

      is_integer(term) and (term > 134_217_727 or term < -134_217_728) ->
        walk(rest, bytes + 64 + :erlang.external_size(term), work + 1, limit, mode, space)

      immediate?(term) ->
        walk(rest, bytes, work + 1, limit, mode, space)

      is_list(term) ->
        [head | tail] = term

        walk(
          push(head, depth + 1, push(tail, depth, rest)),
          bytes + 16,
          work + 1,
          limit,
          mode,
          space
        )

      is_tuple(term) ->
        if space + 256 > @continuation_limit,
          do: :limited,
          else:
            walk(
              [{:tuple, term, tuple_size(term), depth} | rest],
              bytes + 8,
              work,
              limit,
              mode,
              space + 256
            )

      is_map(term) ->
        cost = iterator_cost(map_size(term))

        if space + cost > @continuation_limit,
          do: :limited,
          else:
            walk(
              [{:map, :maps.iterator(term), depth, cost, map_size(term)} | rest],
              bytes + 64,
              work,
              limit,
              mode,
              space + cost
            )

      is_function(term) ->
        cost = if mode == :retained, do: 0, else: 512 + 32 * :erlang.external_size(term)

        if space + cost > @continuation_limit do
          :limited
        else
          {:env, env} = :erlang.fun_info(term, :env)

          walk(
            [{env, depth + 1}, {:release, cost, :workspace} | rest],
            bytes + 128,
            work + 1,
            limit,
            mode,
            space + cost
          )
        end

      true ->
        walk(rest, bytes + 64, work + 1, limit, mode, space)
    end
  end

  @doc """
  The most entries of one map that the walk holds at a time.
  """
  def iterator_batch, do: @iterator_batch

  # An immediate takes the one word that the term which holds it pays.
  defp push(term, depth, rest), do: if(immediate?(term), do: rest, else: [{term, depth} | rest])

  defp immediate?(term),
    do:
      is_atom(term) or term == [] or
        (is_integer(term) and term <= 134_217_727 and term >= -134_217_728)

  # A large map is a tree of 16-way nodes. With the keys that the crawler makes an
  # entry takes at most 34 bytes beside its key and value. Keys that come from a
  # site can be chosen so that their hashes share prefixes: two of them then share
  # up to eight levels of two words each, with the leaves and branches 11 words.
  @tree_entry 48
  @chosen_entry 96

  @doc "What one entry of a map with `size` entries takes beside its key and value."
  def entry_bytes(size, key \\ nil)
  def entry_bytes(size, _key) when size <= @flat_map, do: 16
  def entry_bytes(_size, key) when is_atom(key) or is_reference(key), do: @tree_entry
  def entry_bytes(_size, _key), do: @chosen_entry

  # Binaries of at most 64 bytes live on the heap of the process that holds them.
  defp binary_bytes(term, :copy) when byte_size(term) <= 64, do: 24 + byte_size(term)
  defp binary_bytes(_term, :copy), do: 128 + 64

  defp binary_bytes(term, :retained) do
    case :binary.referenced_byte_size(term) do
      size when size <= 64 -> 24 + size
      size -> 64 + size
    end
  end

  defp iterator_cost(size), do: @iterator_header + @iterator_entry * min(size, @iterator_batch)

  defp previous_map_value({:known, original}, key) when is_map(original) do
    case Map.fetch(original, key) do
      {:ok, previous} -> {:known, previous}
      :error -> :unknown
    end
  end

  defp previous_map_value(_old, _key), do: :unknown

  defp backings(items, bytes, work, limit), do: backings(items, bytes, work, limit, 0)

  defp backings(_items, bytes, work, limit, _space) when bytes > limit or work > @max_work,
    do: {:error, {:limit, :max_retained_bytes}}

  defp backings([], bytes, _work, _limit, _space), do: {:ok, bytes}

  defp backings([{_term, _old, depth} | _], _bytes, _work, _limit, _space)
       when is_integer(depth) and depth > 256,
       do: {:error, {:limit, :max_retained_bytes}}

  defp backings([{:release, cost, :workspace} | rest], bytes, work, limit, space),
    do: backings(rest, bytes, work, limit, space - cost)

  defp backings([{:map, iterator, old, depth, cost} | rest], bytes, work, limit, space) do
    case :maps.next(iterator) do
      :none ->
        backings(rest, bytes, work, limit, space - cost)

      {key, value, iterator} ->
        previous = previous_map_value(old, key)

        backings(
          [
            {key, :unknown, depth + 1},
            {value, previous, depth + 1},
            {:map, iterator, old, depth, cost} | rest
          ],
          bytes,
          work + 1,
          limit,
          space
        )
    end
  end

  defp backings([{:tuple, _term, 0, _old, _depth} | rest], bytes, work, limit, space),
    do: backings(rest, bytes, work, limit, space - 256)

  defp backings([{:tuple, term, index, old, depth} | rest], bytes, work, limit, space) do
    previous =
      case old do
        {:known, original} when is_tuple(original) and tuple_size(original) >= index ->
          {:known, elem(original, index - 1)}

        _ ->
          :unknown
      end

    backings(
      [
        {elem(term, index - 1), previous, depth + 1},
        {:tuple, term, index - 1, old, depth} | rest
      ],
      bytes,
      work + 1,
      limit,
      space
    )
  end

  defp backings([{term, old, depth} | rest], bytes, work, limit, space) do
    trusted? =
      case old do
        {:known, original} -> :erts_debug.same(term, original)
        :unknown -> false
      end

    cond do
      trusted? ->
        backings(rest, bytes, work + 1, limit, space)

      is_binary(term) ->
        backing = :binary.referenced_byte_size(term)
        backings(rest, bytes + if(backing > 64, do: backing, else: 0), work + 1, limit, space)

      term == [] ->
        backings(rest, bytes, work + 1, limit, space)

      is_list(term) ->
        [head | tail] = term

        {old_head, old_tail} =
          case old do
            {:known, [head | tail]} -> {{:known, head}, {:known, tail}}
            _ -> {:unknown, :unknown}
          end

        backings(
          [{head, old_head, depth + 1}, {tail, old_tail, depth} | rest],
          bytes,
          work + 1,
          limit,
          space
        )

      is_tuple(term) ->
        if space + 256 > @continuation_limit,
          do: {:error, {:limit, :max_retained_bytes}},
          else:
            backings(
              [{:tuple, term, tuple_size(term), old, depth} | rest],
              bytes,
              work,
              limit,
              space + 256
            )

      is_map(term) ->
        cost = iterator_cost(map_size(term))

        if space + cost > @continuation_limit,
          do: {:error, {:limit, :max_retained_bytes}},
          else:
            backings(
              [{:map, :maps.iterator(term), old, depth, cost} | rest],
              bytes,
              work,
              limit,
              space + cost
            )

      is_function(term) ->
        cost = 512 + 32 * :erlang.external_size(term)

        if space + cost > @continuation_limit do
          {:error, {:limit, :max_retained_bytes}}
        else
          {:env, env} = :erlang.fun_info(term, :env)

          backings(
            [{env, :unknown, depth + 1}, {:release, cost, :workspace} | rest],
            bytes,
            work + 1,
            limit,
            space + cost
          )
        end

      true ->
        backings(rest, bytes, work + 1, limit, space)
    end
  end
end

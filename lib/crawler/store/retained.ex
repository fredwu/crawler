defmodule Crawler.Store.Retained do
  @moduledoc false

  @max_depth 256

  @retained_policy %{
    binary: :retained,
    bitstring: :limit,
    big_int: 64,
    float: 64,
    reference: 64,
    other: 64,
    function: :env_free,
    list: 16,
    tuple: :sized,
    map_header: 64,
    map_entry: :retained,
    map_space: :iterator
  }

  @copy_policy %{@retained_policy | binary: :copy, function: :env_cost}

  def bytes(term, limit) when is_integer(limit) and limit >= 0 do
    measure(term, limit, @retained_policy)
  end

  def copy_bytes(term, limit) when is_integer(limit) and limit >= 0 do
    measure(term, limit, @copy_policy)
  end

  def return_bytes(term, certificate, limit) when is_integer(limit) and limit >= 0 do
    with {:ok, copy} <- copy_bytes(term, limit),
         {:ok, backing} <-
           backings([{term, {:known, certificate}, 0}], 0, first_work(), limit - copy) do
      {:ok, copy + backing}
    end
  end

  @doc """
  Walks a bounded stack of Erlang terms under `policy`, enforcing depth, work,
  continuation workspace, and optional byte limits.
  """
  def walk(items, bytes, limit, policy) do
    walk(items, bytes, first_work(), limit, 0, policy)
  end

  defp measure(term, limit, policy) do
    case walk([{term, 0}], 0, limit, policy) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _reason} -> {:error, {:limit, :max_retained_bytes}}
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

  defp walk(_items, bytes, _work, limit, _space, _policy)
       when is_integer(limit) and bytes > limit,
       do: {:error, :bytes}

  defp walk(_items, _bytes, work, _limit, _space, _policy) when work > @max_work,
    do: {:error, :work}

  defp walk([], bytes, _work, _limit, _space, _policy), do: {:ok, bytes}

  defp walk([{_term, depth} | _], _bytes, _work, _limit, _space, _policy)
       when depth > @max_depth,
       do: {:error, :depth}

  defp walk([{:release, cost, :workspace} | rest], bytes, work, limit, space, policy),
    do: walk(rest, bytes, work, limit, space - cost, policy)

  defp walk([{:add, amount, :bytes} | rest], bytes, work, limit, space, policy),
    do: walk(rest, bytes + amount, work, limit, space, policy)

  defp walk([{:tuple, term, index, _depth} | rest], bytes, work, limit, space, policy)
       when index == tuple_size(term),
       do: walk(rest, bytes, work, limit, space - 256, policy)

  defp walk([{:tuple, term, index, depth} | rest], bytes, work, limit, space, policy) do
    items = [{elem(term, index), depth + 1}, {:tuple, term, index + 1, depth} | rest]
    walk(items, bytes, work + 1, limit, space, policy)
  end

  defp walk([{:map, iterator, depth, cost, size} | rest], bytes, work, limit, space, policy) do
    case :maps.next(iterator) do
      :none ->
        walk(rest, bytes, work, limit, space - cost, policy)

      {key, value, next} ->
        items =
          push(
            key,
            depth + 1,
            push(value, depth + 1, [{:map, next, depth, cost, size} | rest])
          )

        added = map_entry_bytes(size, key, policy.map_entry)
        walk(items, bytes + added, work + 1, limit, space, policy)
    end
  end

  defp walk([{:map_values, map, shared, depth} | rest], bytes, work, limit, space, policy) do
    cost = map_space_cost(map_size(map), policy.map_space)

    if space + cost > @continuation_limit do
      {:error, :space}
    else
      frame = {:map_values_iter, :maps.iterator(map), shared, depth, cost}
      walk([frame | rest], bytes, work, limit, space + cost, policy)
    end
  end

  defp walk(
         [{:map_values_iter, iterator, shared, depth, cost} | rest],
         bytes,
         work,
         limit,
         space,
         policy
       ) do
    case :maps.next(iterator) do
      :none ->
        walk(rest, bytes, work, limit, space - cost, policy)

      {key, value, next} ->
        tail = [{:map_values_iter, next, shared, depth, cost} | rest]
        items = if key in shared, do: tail, else: push(value, depth, tail)
        walk(items, bytes, work + 1, limit, space, policy)
    end
  end

  defp walk([{term, depth} | rest], bytes, work, limit, space, policy) do
    cond do
      is_binary(term) ->
        walk(rest, bytes + binary_bytes(term, policy.binary), work + 1, limit, space, policy)

      is_bitstring(term) ->
        walk_bitstring(rest, bytes, work, limit, space, policy)

      immediate?(term) ->
        walk(rest, bytes, work + 1, limit, space, policy)

      is_integer(term) ->
        walk(rest, bytes + big_int_bytes(term, policy.big_int), work + 1, limit, space, policy)

      is_list(term) ->
        [head | tail] = term
        items = push(head, depth + 1, push(tail, depth, rest))
        walk(items, bytes + policy.list, work + 1, limit, space, policy)

      is_tuple(term) ->
        walk_tuple(term, depth, rest, bytes, work, limit, space, policy)

      is_map(term) ->
        walk_map(term, depth, rest, bytes, work, limit, space, policy)

      is_function(term) ->
        walk_function(term, depth, rest, bytes, work, limit, space, policy)

      true ->
        walk_scalar(term, rest, bytes, work, limit, space, policy)
    end
  end

  defp walk_bitstring(rest, bytes, work, limit, space, %{bitstring: :zero} = policy),
    do: walk(rest, bytes, work + 1, limit, space, policy)

  defp walk_bitstring(_rest, _bytes, _work, _limit, _space, %{bitstring: reason}),
    do: {:error, reason}

  defp walk_tuple(term, depth, rest, bytes, work, limit, space, policy) do
    if space + 256 > @continuation_limit do
      {:error, :space}
    else
      added = tuple_bytes(term, policy.tuple)
      walk([{:tuple, term, 0, depth} | rest], bytes + added, work, limit, space + 256, policy)
    end
  end

  defp walk_map(term, depth, rest, bytes, work, limit, space, policy) do
    size = map_size(term)
    cost = map_space_cost(size, policy.map_space)

    if space + cost > @continuation_limit do
      {:error, :space}
    else
      frame = {:map, :maps.iterator(term), depth, cost, size}
      walk([frame | rest], bytes + policy.map_header, work, limit, space + cost, policy)
    end
  end

  defp walk_function(_term, _depth, _rest, _bytes, _work, _limit, _space, %{function: :reject}),
    do: {:error, :function}

  defp walk_function(
         _term,
         _depth,
         _rest,
         _bytes,
         _work,
         _limit,
         _space,
         %{function: :unsupported}
       ),
       do: {:error, :unsupported}

  defp walk_function(term, depth, rest, bytes, work, limit, space, policy) do
    cost = if policy.function == :env_free, do: 0, else: 512 + 32 * :erlang.external_size(term)

    if space + cost > @continuation_limit do
      {:error, :space}
    else
      {:env, env} = :erlang.fun_info(term, :env)
      items = [{env, depth + 1}, {:release, cost, :workspace} | rest]
      walk(items, bytes + 128, work + 1, limit, space + cost, policy)
    end
  end

  defp walk_scalar(term, rest, bytes, work, limit, space, policy) when is_float(term) do
    walk(rest, bytes + float_bytes(term, policy.float), work + 1, limit, space, policy)
  end

  defp walk_scalar(term, rest, bytes, work, limit, space, policy) when is_reference(term) do
    walk(rest, bytes + policy.reference, work + 1, limit, space, policy)
  end

  defp walk_scalar(_term, _rest, _bytes, _work, _limit, _space, %{other: :unsupported}),
    do: {:error, :unsupported}

  defp walk_scalar(_term, rest, bytes, work, limit, space, policy) do
    walk(rest, bytes + policy.other, work + 1, limit, space, policy)
  end

  @doc """
  The most entries of one map that the walk holds at a time.
  """
  def iterator_batch, do: @iterator_batch

  # An immediate takes the one word that the term which holds it pays.
  defp push(term, depth, rest) when depth <= @max_depth do
    if immediate?(term), do: rest, else: [{term, depth} | rest]
  end

  defp push(term, depth, rest), do: [{term, depth} | rest]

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
  defp binary_bytes(_term, :zero), do: 0
  defp binary_bytes(term, :copy) when byte_size(term) <= 64, do: 24 + byte_size(term)
  defp binary_bytes(_term, :copy), do: 128 + 64
  defp binary_bytes(term, :byte_size) when byte_size(term) <= 64, do: 24 + byte_size(term)
  defp binary_bytes(term, :byte_size), do: 64 + byte_size(term)

  defp binary_bytes(term, :retained) do
    case :binary.referenced_byte_size(term) do
      size when size <= 64 -> 24 + size
      size -> 64 + size
    end
  end

  defp big_int_bytes(_term, :zero), do: 0
  defp big_int_bytes(term, base), do: base + :erlang.external_size(term)

  defp float_bytes(term, :external_16), do: 16 + :erlang.external_size(term)
  defp float_bytes(_term, bytes), do: bytes

  defp tuple_bytes(_term, :zero), do: 0
  defp tuple_bytes(term, :sized), do: 8 + 8 * tuple_size(term)

  defp map_entry_bytes(_size, _key, :zero), do: 0
  defp map_entry_bytes(size, key, :retained), do: entry_bytes(size, key)

  defp map_space_cost(size, :iterator), do: iterator_cost(size)
  defp map_space_cost(size, :linear_128), do: 512 + 128 * size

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
       when is_integer(depth) and depth > @max_depth,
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

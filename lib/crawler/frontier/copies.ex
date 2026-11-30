defmodule Crawler.Frontier.Copies do
  @moduledoc false

  # Large terms that the jobs of a run have in common. A copy has an id, its term,
  # its bytes, and the number of jobs that use it. A job keeps references to the
  # parts of the copy that equal its own, and is charged only for the rest.

  alias Crawler.Job.Options
  alias Crawler.Store.Retained

  # A job is compared with each copy, so there are few. A small term has no copy,
  # because a job that shares it would keep almost as much. The first pages of a run
  # all differ from its root in the same options, so the run adds a few copies also
  # for jobs that would keep more than `@near_bytes` beside the nearest one.
  @max_copies 8
  @near_copies 3
  @near_bytes 768
  @min_bytes 1_024

  # A flat map takes three words and one for each value. An update shares its keys.
  @word 8
  @flat_map 32
  @map_words 3

  # More than any limit, for a term that cannot be measured.
  @unmeasured 1_125_899_906_842_624

  def new, do: []

  @doc """
  Finds or adds the copy for `term`, which takes `bytes` bytes. `share` relates the
  term to that of a copy, as `share/3` does. A copy fits when the job's own part is
  at most half of the term.

  Returns `{id, term, own_bytes, added_bytes, seen, copies}`. Without an id, the
  job keeps the term alone.
  """
  def place(copies, term, bytes, seen, share) do
    nearest = nearest(copies, term, seen, share)

    case nearest do
      {id, {term, own, seen}} when own <= @near_bytes and 2 * own <= bytes ->
        {id, term, own, 0, seen, copies}

      _ when bytes >= @min_bytes and length(copies) < @near_copies ->
        add(copies, term, bytes, seen)

      {id, {term, own, seen}} when 2 * own <= bytes ->
        {id, term, own, 0, seen, copies}

      _ when bytes >= @min_bytes and length(copies) < @max_copies ->
        add(copies, term, bytes, seen)

      _ ->
        {nil, term, bytes, 0, seen, copies}
    end
  end

  defp add(copies, term, bytes, seen) do
    id = make_ref()
    {id, term, 0, bytes, seen, [{id, term, bytes, 0} | copies]}
  end

  defp nearest(copies, term, seen, share) do
    Enum.reduce_while(copies, nil, fn {id, held, _bytes, _jobs}, nearest ->
      {_term, own, _seen} = shared = share.(term, held, seen)

      case nearest do
        _ when own <= @near_bytes -> {:halt, {id, shared}}
        {_id, {_held, least, _parts}} when least <= own -> {:cont, nearest}
        _ -> {:cont, {id, shared}}
      end
    end)
  end

  @doc "Adds a job to a copy. Returns the bytes of a copy that no other job uses."
  def join(copies, id), do: count(copies, id, 1, 1)

  @doc "Removes a job from a copy. Returns the bytes of a copy that no other job uses."
  def leave(copies, id), do: count(copies, id, -1, 0)

  defp count(copies, nil, _step, _alone), do: {copies, 0}

  defp count(copies, id, step, alone) do
    {_id, _term, bytes, jobs} = copy = List.keyfind!(copies, id, 0)
    copies = List.keyreplace(copies, id, 0, put_elem(copy, 3, jobs + step))
    {copies, if(jobs + step == alone, do: bytes, else: 0)}
  end

  @doc "Drops the copies that no job uses."
  def drop_unused(copies), do: Enum.reject(copies, &(elem(&1, 3) == 0))

  @doc """
  Takes the parts of `term` from `held`, where it has equal ones in the same place,
  and from `seen`, the parts that the job already keeps. Returns the term, what it
  takes beside them in bytes, and `seen` with its own parts.
  """
  def share(term, held, seen) do
    cond do
      is_tuple(term) and is_tuple(held) -> share_tuple(term, held, seen)
      is_map(term) and is_map(held) -> share_map(term, held, seen)
      term === held -> {held, 0, seen}
      true -> keep(term, seen)
    end
  end

  @doc "Takes `term` from `seen`, or keeps it whole."
  def keep(term, seen) do
    case seen do
      _ when is_atom(term) or term == [] -> {term, 0, seen}
      %{^term => known} -> {known, 0, seen}
      _ -> {term, bytes(term), Map.put(seen, term, term)}
    end
  end

  @doc """
  Like `share/3` for a map of options of any size. The job keeps the whole of
  `held`, and beside it the options that differ.
  """
  def share_options(opts, held, seen) do
    {own, bytes, seen} = :maps.fold(&own_option(&1, &2, held, &3), {%{}, 0, seen}, opts)
    dropped = for {key, _value} <- held, not is_map_key(opts, key), do: key

    if own == %{} and dropped == [],
      do: {held, 0, seen},
      else: {Options.new(held, own, dropped), bytes + options_bytes(own, dropped), seen}
  end

  defp own_option(key, value, held, {own, bytes, seen}) do
    {value, size, seen} = share(value, Map.get(held, key), seen)

    case held do
      %{^key => other} when other === value -> {own, bytes, seen}
      _ -> {Map.put(own, key, value), bytes + size, seen}
    end
  end

  defp options_bytes(own, dropped) do
    size = map_size(own)
    names = for name <- Map.keys(own) ++ dropped, not is_atom(name), do: bytes(name)

    @word * (2 * @map_words + 5 + 2 * length(dropped)) + size * Retained.entry_bytes(size) +
      Enum.sum(names)
  end

  defp share_tuple(term, held, seen) when tuple_size(term) == tuple_size(held) do
    others = Tuple.to_list(held)

    {parts, {bytes, known}} =
      term
      |> Tuple.to_list()
      |> Enum.zip(others)
      |> Enum.map_reduce({0, seen}, fn {part, other}, {bytes, seen} ->
        {part, size, seen} = share(part, other, seen)
        {part, {bytes + size, seen}}
      end)

    if same?(parts, others),
      do: {held, 0, seen},
      else: adopt(List.to_tuple(parts), bytes + @word * (tuple_size(term) + 1), seen, known)
  end

  defp share_tuple(term, _held, seen), do: keep(term, seen)

  defp same?([], []), do: true

  defp same?([part | parts], [other | others]),
    do: :erts_debug.same(part, other) and same?(parts, others)

  defp share_map(term, held, seen)
       when map_size(term) == map_size(held) and map_size(term) <= @flat_map do
    if Enum.all?(Map.keys(term), &is_map_key(held, &1)) do
      {changed, {bytes, known}} = changed_values(term, held, seen)
      size = @word * (@map_words + map_size(term))

      if changed == [],
        do: {held, 0, seen},
        else: adopt(update(held, changed), bytes + size, seen, known)
    else
      keep(term, seen)
    end
  end

  defp share_map(term, held, seen),
    do: if(term === held, do: {held, 0, seen}, else: keep(term, seen))

  defp changed_values(term, held, seen) do
    Enum.flat_map_reduce(Map.to_list(term), {0, seen}, fn {key, value}, {bytes, seen} ->
      other = Map.fetch!(held, key)
      {value, size, seen} = share(value, other, seen)
      changed = if :erts_debug.same(value, other), do: [], else: [{key, value}]
      {changed, {bytes + size, seen}}
    end)
  end

  defp update(held, changed),
    do: Enum.reduce(changed, held, fn {key, value}, map -> Map.put(map, key, value) end)

  # When the job already keeps the whole term, it does not keep its parts again.
  defp adopt(term, bytes, seen, known) do
    case seen do
      %{^term => earlier} -> {earlier, 0, seen}
      _ -> {term, bytes, Map.put(known, term, term)}
    end
  end

  @doc "What `term` takes, in bytes."
  def bytes(term) do
    case Retained.bytes(term, @unmeasured) do
      {:ok, bytes} -> bytes
      {:error, _} -> @unmeasured
    end
  end
end

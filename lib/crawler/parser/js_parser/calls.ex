defmodule Crawler.Parser.JsParser.Calls do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.JsParser.CallSites
  alias Crawler.Parser.JsParser.StringLiteral
  alias Crawler.Parser.JsParser.StringSpans

  # `self.location.href` and `location.href` name the same base.
  @known_bases [
    script: ["import", ".", "meta", ".", "url", ")"],
    location: ["self", ".", "location", ".", "href", ")"],
    location: ["location", ".", "href", ")"],
    document: ["document", ".", "baseURI", ")"]
  ]
  # A worklet and `importScripts` keep `import.meta.url` in a classic script.
  # A worker, service worker, and `import()` do not.
  @entry_bases [:script, :location, :document]
  @entry_kinds [:worker, :worklet, :register]
  @result_order [
    {:constructed, :worker},
    {:constructed, :worklet},
    {:constructed, :register},
    {:literal, :worker},
    {:literal, :worklet},
    {:literal, :register},
    :url,
    :scripts,
    :import
  ]

  # The scanner keeps `import` visible and masks every other identifier, so
  # these calls are matched on the original source. Paren depth still uses the
  # mask, where string and comment contents are spaces.

  # The pattern and the state of the search.
  @search_scratch 32_768
  # A site with its first argument, its entries in the lists that pair its parens
  # and its braces, their sort, and the ends of its groups.
  @site_words 72
  # A call, its cells, and its span in the set of the spans. A short decoded URL.
  @call_words 24
  @text_words 10
  # An option key with its level, its place among the keys of that level, and the
  # cells of the lists that find it.
  @key_words 32

  @option_keys ["type", "credentials"]
  @parens {?(, ?(, ?(, ?), ?), ?)}
  @braces {?{, ?{, ?{, ?}, ?}, ?}}
  @groups {?(, ?[, ?{, ?), ?], ?}}

  def spans_result(source, goal, {masked, strings, _comments}, budget)
      when is_binary(source) and goal in [:script, :module] do
    scratch = @search_scratch + Budget.heap(length(strings) + 1)
    budget = reserve(budget, scratch)
    scan = %{source: source, masked: masked, strings: StringSpans.new(strings), goal: goal}
    {sites, {budget, held}} = sites(scan, {budget, scratch})
    decoded = if sites == [], do: 0, else: decoded_bytes(strings)
    state = %{budget: reserve(budget, decoded), held: held + decoded, words: 0, bytes: 0}
    sites = first_arguments(sites, scan)
    {options, state} = options(sites, scan, state)
    scan = Map.merge(scan, %{options: options, groups: groups(sites, masked)})
    {calls, state} = calls(sites, scan, state)

    with {:ok, budget} <- Budget.release(state.budget, state.held),
         {:ok, budget} <- Budget.grow(budget, state.words, state.bytes),
         do: {:ok, calls, budget}
  catch
    {:js_calls_budget, error} -> error
  end

  # A literal is decoded at most once as a call and once as a `new URL`, beside
  # the block in which the decoded text of one literal grows.
  defp decoded_bytes(strings) do
    bytes = Enum.reduce(strings, 0, fn {at, stop}, bytes -> bytes + stop - at end)
    bytes + StringLiteral.scratch(bytes)
  end

  # A site is `{kind, paren, close}`. A site that is not a call has no paren, and
  # still counts as a fact. A call without an end has no close.
  defp sites(%{source: source, masked: masked, strings: strings, goal: goal}, state) do
    # The facts are counted when the calls are collected. Sites that exceed them
    # end the search here, before their parens are paired.
    {sites, _facts, state} =
      CallSites.reduce(source, {[], 0, state}, fn
        {:url, _start, _paren}, found when goal != :module ->
          found

        {kind, start, paren}, {sites, facts, {budget, held}} ->
          facts = facts + site_facts(kind)
          take_budget(Budget.count(budget, :facts, facts))
          bytes = Budget.heap(@site_words)
          budget = reserve(budget, bytes)
          paren = if call?(masked, strings, start, paren), do: paren
          {[{kind, paren} | sites], facts, {budget, held + bytes}}
      end)

    sites = Enum.reverse(sites)
    parens = for {kind, paren} <- sites, kind != :url and paren != nil, do: paren
    {put_ends(sites, pairs(masked, parens, @parens)), state}
  end

  defp reserve(budget, bytes), do: take_budget(Budget.reserve(budget, bytes))

  defp take_budget({:ok, budget}), do: budget
  defp take_budget({:error, _reason} = error), do: throw({:js_calls_budget, error})

  defp put_ends([{kind, paren} | sites], [{paren, close} | ends]),
    do: [{kind, paren, close} | put_ends(sites, ends)]

  defp put_ends([{kind, paren} | sites], ends), do: [{kind, paren, nil} | put_ends(sites, ends)]
  defp put_ends([], _ends), do: []

  # A site becomes `{kind, paren, close, first}`. An entry call has its first
  # argument and the start of its options.
  defp first_arguments(sites, scan) do
    Enum.map(sites, fn {kind, paren, close} ->
      first =
        if kind in @entry_kinds and paren != nil and close != nil,
          do: entry_argument(kind, paren, close, scan)

      {kind, paren, close, first}
    end)
  end

  defp entry_argument(kind, paren, close, scan) do
    bases = if kind == :worklet, do: @entry_bases, else: allowed_bases(scan.goal)

    with :error <- literal_url(scan, paren), :error <- constructed_url(scan, paren, bases) do
      nil
    else
      {:ok, argument, next} -> {argument, options_start(scan.masked, next, close)}
    end
  end

  # The end of the group that each call opens. An argument list skips the groups of
  # the calls in it.
  defp groups(sites, masked) do
    if Enum.any?(sites, &match?({:scripts, paren, _close, _first} when paren != nil, &1)) do
      parens = for {kind, paren, _close, _first} <- sites, kind != :url, paren != nil, do: paren
      ends = masked |> pairs(parens, @groups) |> Map.new()
      Map.new(parens, &{&1, ends[&1]})
    else
      %{}
    end
  end

  # The keys in the options of a call are those on the level of its brace. They are
  # found once, so the options of a call are not read again for the calls around it.
  defp options(sites, %{masked: masked} = scan, state) do
    starts = for {_kind, _paren, _close, {_argument, start}} <- sites, start != nil, do: start

    case pairs(masked, starts, @braces) do
      [] ->
        {%{ends: %{}, levels: %{}, keys: %{}}, state}

      [{first, _stop} | _ends] = ends ->
        {keys, state} = option_keys(scan, ends, state)
        marks = Enum.sort(for({start, _stop} <- ends, do: {start, :start}) ++ keys)
        <<_::binary-size(first), text::binary>> = masked
        {levels, keys} = levels(text, first, {0, 0, 0}, marks, {%{}, %{}})

        keys =
          Map.new(keys, fn {level, found} ->
            {level, found |> Enum.reverse() |> List.to_tuple()}
          end)

        {%{ends: Map.new(ends), levels: levels, keys: keys}, state}
    end
  end

  defp option_keys(scan, [{first, _stop} | _ends] = ends, state),
    do: option_keys(scan, ends, first, 0, :binary.compile_pattern(@option_keys), [], state)

  # `stop` is the last end of the options that start before `from`.
  defp option_keys(scan, ends, from, stop, pattern, keys, state) do
    case :binary.match(scan.source, pattern, scope: {from, byte_size(scan.source) - from}) do
      {at, size} ->
        {stop, ends} = reached(ends, at, stop)
        name = binary_part(scan.source, at, size)

        if at < stop and option_key?(scan.masked, scan.strings, at, size) do
          state = hold(state, Budget.heap(@key_words))
          option_keys(scan, ends, at + size, stop, pattern, [{at, key(name)} | keys], state)
        else
          option_keys(scan, ends, at + size, stop, pattern, keys, state)
        end

      :nomatch ->
        {keys, state}
    end
  end

  defp reached([{start, close} | ends], at, stop) when start < at,
    do: reached(ends, at, max(stop, close))

  defp reached(ends, _at, stop), do: {stop, ends}

  defp key("type"), do: :type
  defp key("credentials"), do: :credentials

  # The level of brackets after each start, and the keys on each level.
  defp levels(_text, _index, _level, [], found), do: found

  defp levels(<<char, rest::binary>>, index, level, [{index, :start} | marks], {starts, keys}) do
    level = level(char, level)
    levels(rest, index + 1, level, marks, {Map.put(starts, index, level), keys})
  end

  defp levels(
         <<char, rest::binary>>,
         index,
         level,
         [{index, _name} = key | marks],
         {starts, keys}
       ) do
    keys = Map.update(keys, level, [key], &[key | &1])
    levels(rest, index + 1, level(char, level), marks, {starts, keys})
  end

  defp levels(<<char, rest::binary>>, index, level, marks, found),
    do: levels(rest, index + 1, level(char, level), marks, found)

  defp level(?{, {braces, parens, brackets}), do: {braces + 1, parens, brackets}
  defp level(?}, {braces, parens, brackets}), do: {braces - 1, parens, brackets}
  defp level(?(, {braces, parens, brackets}), do: {braces, parens + 1, brackets}
  defp level(?), {braces, parens, brackets}), do: {braces, parens - 1, brackets}
  defp level(?[, {braces, parens, brackets}), do: {braces, parens, brackets + 1}
  defp level(?], {braces, parens, brackets}), do: {braces, parens, brackets - 1}
  defp level(_char, level), do: level

  defp hold(state, bytes),
    do: %{state | budget: reserve(state.budget, bytes), held: state.held + bytes}

  # Calls come grouped by kind, and in source order inside a kind. A `new URL`
  # comes after the call that takes it, so that call is already collected.
  defp calls(sites, scan, state) do
    {found, _taken, state} =
      Enum.reduce(sites, {%{}, MapSet.new(), state}, fn site, {found, taken, state} ->
        kind = elem(site, 0)
        collect(site, scan, found, taken, count(state, site_facts(kind)))
      end)

    {Enum.flat_map(@result_order, &(found |> Map.get(&1, []) |> Enum.reverse())), state}
  end

  # An entry call is matched for a literal URL and for a constructed URL.
  defp site_facts(kind) when kind in @entry_kinds, do: 2
  defp site_facts(_kind), do: 1

  defp collect({_kind, nil, _close, _first}, _scan, found, taken, state),
    do: {found, taken, state}

  defp collect({:scripts, paren, close, _first}, scan, found, taken, state) do
    {calls, state} = script_arguments(scan, paren, close, state)

    Enum.reduce(calls, {found, taken, state}, fn call, {found, taken, state} ->
      put_call(call, :scripts, found, taken, state)
    end)
  end

  defp collect({kind, _paren, _close, _first} = site, scan, found, taken, state) do
    case call(site, scan) do
      {:url, at, _len, _text} = call ->
        if MapSet.member?(taken, at),
          do: {found, MapSet.delete(taken, at), state},
          else: put_call(call, :url, found, taken, state)

      {:import, _at, _len, _text, _base} = call ->
        put_call(call, :import, found, taken, state)

      {:worker, _at, _len, _text, _goal, :window, _credentials} = call ->
        put_call(call, {:literal, kind}, found, taken, state)

      {:worker, _at, _len, _text, _goal, _base, _credentials} = call ->
        put_call(call, {:constructed, kind}, found, taken, state)

      nil ->
        {found, taken, state}
    end
  end

  defp put_call(call, group, found, taken, state) do
    found = Map.update(found, group, [call], &[call | &1])
    {found, take(call, taken), keep_call(state, byte_size(elem(call, 3)))}
  end

  # Only a call that constructs its URL shares a span with a `new URL`.
  defp take({:worker, _at, _len, _text, _goal, :window, _credentials}, taken), do: taken

  defp take({:worker, at, _len, _text, _goal, _base, _credentials}, taken),
    do: MapSet.put(taken, at)

  defp take({_kind, at, _len, _text, _base}, taken), do: MapSet.put(taken, at)
  defp take(_call, taken), do: taken

  defp call({:url, paren, _close, _first}, %{source: source, masked: masked, strings: strings}) do
    with {:ok, {at, len, text}, next} <- first_string(masked, source, strings, paren),
         {:ok, _url_close, :script} <- known_base_end(source, next, [:script]) do
      {:url, at, len, text}
    else
      _ -> nil
    end
  end

  # Other calls need an end.
  defp call({_kind, _paren, nil, _first}, _scan), do: nil

  defp call({:import, paren, _close, _first}, scan) do
    case constructed_url(scan, paren, allowed_bases(scan.goal)) do
      {:ok, {at, len, text, base}, _next} -> {:import, at, len, text, base}
      :error -> nil
    end
  end

  defp call({_kind, _paren, _close, nil}, _scan), do: nil

  defp call({kind, _paren, close, {{at, len, text, base}, start}}, scan) do
    {goal, credentials} = entry_options(kind, start, close, scan)
    {:worker, at, len, text, goal, base, credentials}
  end

  # Both return the index after the first argument.
  defp literal_url(%{source: source, masked: masked, strings: strings}, paren) do
    with {:ok, {at, len, text}, next} <- first_string(masked, source, strings, paren),
         true <- literal_argument?(masked, {at, len}) do
      {:ok, {at, len, text, :window}, next}
    else
      _ -> :error
    end
  end

  defp constructed_url(%{source: source, masked: masked, strings: strings}, paren, bases) do
    index = skip(masked, paren + 1, byte_size(masked))
    url_argument(source, masked, strings, index, bases)
  end

  defp url_argument(source, masked, strings, index, bases) do
    with {:ok, url_open} <- url_open_at(source, masked, index),
         {:ok, {at, len, text}, next} <- first_string(masked, source, strings, url_open),
         {:ok, url_close, base} <- known_base_end(source, next, bases),
         true <- literal_argument?(masked, {url_close, 0}) do
      {:ok, {at, len, text, base}, url_close + 1}
    else
      _ -> :error
    end
  end

  defp script_arguments(_scan, _paren, nil, state), do: {[], state}

  defp script_arguments(scan, paren, close, state),
    do: arguments(scan, paren + 1, close, [], state)

  defp arguments(scan, index, stop, acc, state) do
    index = skip(scan.masked, index, stop)

    cond do
      index >= stop ->
        {Enum.reverse(acc), state}

      :binary.at(scan.masked, index) == ?, ->
        arguments(scan, index + 1, stop, acc, state)

      # Unbalanced text can close the call before the paren that ends it.
      :binary.at(scan.masked, index) == ?) ->
        {Enum.reverse(acc), state}

      :binary.at(scan.masked, index) in [?", ?', ?`] ->
        string_argument(scan, index, stop, acc, state)

      true ->
        script_url_argument(scan, index, stop, acc, state)
    end
  end

  defp string_argument(scan, index, stop, acc, state) do
    state = count(state, 1)

    case one_string(scan.masked, scan.source, scan.strings, index, stop) do
      {:ok, {at, len, text}, next} ->
        if literal_argument?(scan.masked, {at, len}),
          do: arguments(scan, next, stop, [{:scripts, at, len, text} | acc], state),
          else: arguments(scan, skip_argument(scan, next, stop), stop, acc, state)

      {:skip, next} ->
        arguments(scan, next, stop, acc, state)

      :error ->
        {Enum.reverse(acc), state}
    end
  end

  defp script_url_argument(scan, index, stop, acc, state) do
    state = count(state, 1)

    case url_argument(scan.source, scan.masked, scan.strings, index, @entry_bases) do
      {:ok, {at, len, text, base}, next} ->
        arguments(scan, next, stop, [{:scripts, at, len, text, base} | acc], state)

      :error ->
        arguments(scan, skip_argument(scan, index, stop), stop, acc, state)
    end
  end

  defp one_string(masked, source, strings, index, stop) do
    mark = :binary.at(masked, index)
    at = index + 1

    if at >= stop do
      :error
    else
      matched_string(masked, source, strings, at, stop - at, mark)
    end
  end

  defp matched_string(masked, source, strings, at, length, mark) do
    case :binary.match(binary_part(masked, at, length), <<mark>>) do
      {len, _match} -> decoded_string(source, strings, at, len)
      :nomatch -> :error
    end
  end

  defp decoded_string(source, strings, at, len) do
    next = at + len + 1

    if StringSpans.member?(strings, at, at + len) do
      decode_text(source, at, len, next)
    else
      {:skip, next}
    end
  end

  defp decode_text(source, at, len, next) do
    case StringLiteral.decode(binary_part(source, at, len)) do
      {:ok, text} -> {:ok, {at, len, text}, next}
      :error -> {:skip, next}
    end
  end

  defp first_string(masked, source, strings, open) do
    index = skip(masked, open + 1, byte_size(masked))

    if index < byte_size(masked) and :binary.at(masked, index) in [?", ?', ?`] do
      one_string(masked, source, strings, index, byte_size(masked))
    else
      :error
    end
  end

  defp url_open_at(source, masked, index) do
    case CallSites.url_open(source, index) do
      nil -> :error
      paren -> if :binary.at(masked, paren) == ?(, do: {:ok, paren}, else: :error
    end
  end

  # The base ends with the `)` of its `new URL(`.
  defp known_base_end(source, index, allowed) do
    index = CallSites.follow(source, index, [","])

    Enum.find_value(@known_bases, :error, fn {kind, tokens} ->
      stop = if kind in allowed, do: CallSites.follow(source, index, tokens)
      if stop, do: {:ok, stop - 1, kind}
    end)
  end

  defp allowed_bases(:module), do: [:script, :location, :document]
  defp allowed_bases(_goal), do: [:location, :document]

  defp literal_argument?(masked, {at, len}) do
    index = skip(masked, at + len + 1, byte_size(masked))
    index < byte_size(masked) and :binary.at(masked, index) in [?,, ?)]
  end

  defp entry_options(kind, start, close, scan) do
    {parsed, credentials} = worker_goal(start, close, scan)
    {goal_for(kind, parsed), credentials_for(kind, parsed, credentials)}
  end

  defp goal_for(:worklet, _parsed), do: :module
  defp goal_for(_kind, parsed), do: parsed

  defp credentials_for(:register, _parsed, _credentials), do: :same_origin
  defp credentials_for(:worklet, _parsed, credentials), do: credentials
  defp credentials_for(_kind, :module, credentials), do: credentials
  defp credentials_for(_kind, _parsed, _credentials), do: :same_origin

  defp worker_goal(start, close, %{options: options} = scan) do
    case options.ends do
      %{^start => stop} when stop < close ->
        keys = Map.get(options.keys, Map.fetch!(options.levels, start), {})
        from = key_index(keys, start, 0, tuple_size(keys))
        read_options(keys, from, start + 1, stop, scan, {:script, :same_origin})

      _ends ->
        {:script, :same_origin}
    end
  end

  # The place of the first key after `start`.
  defp key_index(_keys, _start, low, high) when low >= high, do: low

  defp key_index(keys, start, low, high) do
    middle = div(low + high, 2)

    if elem(elem(keys, middle), 0) < start,
      do: key_index(keys, start, middle + 1, high),
      else: key_index(keys, start, low, middle)
  end

  defp read_options(keys, place, _index, _stop, _scan, found) when place >= tuple_size(keys),
    do: found

  defp read_options(keys, place, index, stop, scan, {goal, credentials} = found) do
    case elem(keys, place) do
      {at, _name} when at >= stop ->
        found

      {at, _name} when at < index ->
        read_options(keys, place + 1, index, stop, scan, found)

      {at, name} ->
        case {name, option_value(scan, at + byte_size(Atom.to_string(name)), stop)} do
          {:type, {:ok, text, next}} ->
            read_options(keys, place + 1, next, stop, scan, {script_goal(text), credentials})

          {:credentials, {:ok, text, next}} ->
            read_options(keys, place + 1, next, stop, scan, {goal, worker_credential(text)})

          {_name, :no} ->
            read_options(keys, place + 1, at + 1, stop, scan, found)
        end
    end
  end

  # The start of the options object after the first argument.
  defp options_start(masked, next, close) do
    comma = skip(masked, next, close)
    start = skip(masked, comma + 1, close)
    if comma < close and start < close and :binary.at(masked, start) == ?{, do: start
  end

  defp option_key?(masked, strings, index, size) do
    masked_key?(masked, index, size) or StringSpans.member?(strings, index, index + size)
  end

  defp masked_key?(masked, index, size) do
    next = index + size

    binary_part(masked, index, size) == String.duplicate("_", size) and
      identifier_boundary?(masked, index) and
      (next >= byte_size(masked) or :binary.at(masked, next) != ?_)
  end

  defp option_value(%{masked: masked} = scan, index, stop) do
    index =
      if index < stop and :binary.at(masked, index) in [?", ?', ?`], do: index + 1, else: index

    index = skip(masked, index, stop)

    if index < stop and :binary.at(masked, index) == ?: do
      read_option(scan.source, scan.strings, masked, skip(masked, index + 1, stop), stop)
    else
      :no
    end
  end

  defp read_option(source, strings, masked, value_at, stop) do
    if value_at < stop and :binary.at(source, value_at) in [?", ?', ?`] do
      decoded_literal(source, strings, masked, value_at, stop)
    else
      :no
    end
  end

  defp decoded_literal(source, strings, masked, quote_at, stop) do
    mark = :binary.at(source, quote_at)
    at = quote_at + 1

    with true <- at < stop,
         {len, _} <- :binary.match(binary_part(masked, at, stop - at), <<mark>>),
         true <- StringSpans.member?(strings, at, at + len),
         {:ok, text} <- StringLiteral.decode(binary_part(source, at, len)),
         true <- type_literal?(masked, at + len + 1, stop) do
      {:ok, text, at + len + 1}
    else
      _ -> :no
    end
  end

  defp script_goal("module"), do: :module
  defp script_goal(_text), do: :script

  defp worker_credential("include"), do: :include
  defp worker_credential("omit"), do: :omit
  defp worker_credential("same-origin"), do: :same_origin
  defp worker_credential(_text), do: :same_origin

  # `stop` is the options object's closing brace, which the scan does not enter.
  defp type_literal?(masked, index, stop) do
    index = skip(masked, index, stop + 1)

    index == stop or (index < stop and :binary.at(masked, index) == ?,)
  end

  defp call?(masked, strings, start, paren) do
    :binary.at(masked, paren) == ?( and not StringSpans.inside?(strings, start) and
      identifier_boundary?(masked, start)
  end

  defp identifier_boundary?(_masked, 0), do: true
  defp identifier_boundary?(masked, at), do: :binary.at(masked, at - 1) != ?_

  # Each fact that is counted can become a call.
  defp count(state, facts) do
    bytes = Budget.heap(@call_words + @text_words)
    budget = take_budget(Budget.count(state.budget, :facts, facts))
    %{state | budget: reserve(budget, bytes), held: state.held + bytes}
  end

  # The reservations for the call and for the decoded text paid this before.
  defp keep_call(state, size) do
    words = state.words + @call_words + Budget.binary_words(size)
    %{state | words: words, bytes: state.bytes + Budget.binary_bytes(size)}
  end

  # Pairs each opening bracket of a list with its closing one, in one pass, and
  # sorts the pairs. Text between the outer pairs is not read.
  defp pairs(masked, openings, brackets),
    do: masked |> pairs(openings, brackets, []) |> Enum.sort()

  defp pairs(_masked, [], _brackets, found), do: found

  defp pairs(masked, [first | _] = openings, brackets, found) do
    <<_::binary-size(first), text::binary>> = masked
    pairs(text, first, 0, [], openings, brackets, masked, found)
  end

  defp pairs(
         <<char, rest::binary>>,
         at,
         depth,
         open,
         openings,
         {a, b, c, _, _, _} = all,
         masked,
         found
       )
       when char == a or char == b or char == c do
    case openings do
      [^at | openings] ->
        pairs(rest, at + 1, depth + 1, [{depth, at} | open], openings, all, masked, found)

      openings ->
        pairs(rest, at + 1, depth + 1, open, openings, all, masked, found)
    end
  end

  defp pairs(
         <<char, rest::binary>>,
         at,
         depth,
         open,
         openings,
         {_, _, _, a, b, c} = all,
         masked,
         found
       )
       when char == a or char == b or char == c do
    case open do
      [{start, first}] when start == depth - 1 ->
        pairs(masked, openings, all, [{first, at} | found])

      [{start, first} | open] when start == depth - 1 ->
        pairs(rest, at + 1, depth - 1, open, openings, all, masked, [{first, at} | found])

      open ->
        pairs(rest, at + 1, depth - 1, open, openings, all, masked, found)
    end
  end

  defp pairs(<<_char, rest::binary>>, at, depth, open, openings, all, masked, found),
    do: pairs(rest, at + 1, depth, open, openings, all, masked, found)

  defp pairs(<<>>, _at, _depth, _open, _openings, _all, _masked, found), do: found

  defp skip(masked, index, stop) when index < stop do
    if :binary.at(masked, index) in [?\s, ?\t, ?\n, ?\r, ?\f],
      do: skip(masked, index + 1, stop),
      else: index
  end

  defp skip(_masked, index, _stop), do: index

  defp skip_argument(scan, index, stop), do: skip_argument(scan, index, stop, 0)

  defp skip_argument(_scan, index, stop, _depth) when index >= stop, do: stop

  defp skip_argument(scan, index, stop, depth) do
    case :binary.at(scan.masked, index) do
      ?, when depth == 0 ->
        index

      ?( when is_map_key(scan.groups, index) ->
        skip_group(scan, Map.fetch!(scan.groups, index), stop, depth)

      open when open in [?(, ?[, ?{] ->
        skip_argument(scan, index + 1, stop, depth + 1)

      ?) when depth == 0 ->
        index

      close when close in [?), ?], ?}] and depth > 0 ->
        skip_argument(scan, index + 1, stop, depth - 1)

      _char ->
        skip_argument(scan, index + 1, stop, depth)
    end
  end

  defp skip_group(_scan, nil, stop, _depth), do: stop
  defp skip_group(scan, close, stop, depth), do: skip_argument(scan, close + 1, stop, depth)
end

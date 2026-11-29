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
  # A site, its entries in the lists that pair its parens, and their sort.
  @site_words 40
  # A call, its cells, and its span in the set of the spans. A short decoded URL.
  @call_words 24
  @text_words 10

  def spans_result(source, goal, {masked, strings, _comments}, budget)
      when is_binary(source) and goal in [:script, :module] do
    scratch = @search_scratch + Budget.heap(length(strings) + 1)
    budget = reserve(budget, scratch)
    scan = %{source: source, masked: masked, strings: StringSpans.new(strings), goal: goal}
    {sites, {budget, held}} = sites(scan, {budget, scratch})
    decoded = if sites == [], do: 0, else: decoded_bytes(strings)
    state = %{budget: reserve(budget, decoded), held: held + decoded, words: 0, bytes: 0}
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
          bytes = Budget.heap(@site_words)
          budget = reserve(budget, bytes)
          take_budget(Budget.count(budget, :facts, facts))
          paren = if call?(masked, strings, start, paren), do: paren
          {[{kind, paren} | sites], facts, {budget, held + bytes}}
      end)

    sites = Enum.reverse(sites)
    parens = for {kind, paren} <- sites, kind != :url and paren != nil, do: paren
    {put_ends(sites, masked |> call_ends(parens, []) |> Enum.sort()), state}
  end

  defp reserve(budget, bytes), do: take_budget(Budget.reserve(budget, bytes))

  defp take_budget({:ok, budget}), do: budget
  defp take_budget({:error, _reason} = error), do: throw({:js_calls_budget, error})

  defp put_ends([{kind, paren} | sites], [{paren, close} | ends]),
    do: [{kind, paren, close} | put_ends(sites, ends)]

  defp put_ends([{kind, paren} | sites], ends), do: [{kind, paren, nil} | put_ends(sites, ends)]
  defp put_ends([], _ends), do: []

  # Calls come grouped by kind, and in source order inside a kind. A `new URL`
  # comes after the call that takes it, so that call is already collected.
  defp calls(sites, scan, state) do
    {found, _taken, state} =
      Enum.reduce(sites, {%{}, MapSet.new(), state}, fn {kind, _paren, _close} = site,
                                                        {found, taken, state} ->
        collect(site, scan, found, taken, count(state, site_facts(kind)))
      end)

    {Enum.flat_map(@result_order, &(found |> Map.get(&1, []) |> Enum.reverse())), state}
  end

  # An entry call is matched for a literal URL and for a constructed URL.
  defp site_facts(kind) when kind in @entry_kinds, do: 2
  defp site_facts(_kind), do: 1

  defp collect({_kind, nil, _close}, _scan, found, taken, state), do: {found, taken, state}

  defp collect({:scripts, paren, close}, scan, found, taken, state) do
    {calls, state} = script_arguments(scan, paren, close, state)

    Enum.reduce(calls, {found, taken, state}, fn call, {found, taken, state} ->
      put_call(call, :scripts, found, taken, state)
    end)
  end

  defp collect({kind, paren, close}, scan, found, taken, state) do
    case call(kind, paren, close, scan) do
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

  defp call(:url, paren, _close, %{source: source, masked: masked, strings: strings}) do
    with {:ok, {at, len, text}, next} <- first_string(masked, source, strings, paren),
         {:ok, _url_close, :script} <- known_base_end(source, next, [:script]) do
      {:url, at, len, text}
    else
      _ -> nil
    end
  end

  # Other calls need an end.
  defp call(_kind, _paren, nil, _scan), do: nil

  defp call(:import, paren, _close, scan) do
    case constructed_url(scan, paren, allowed_bases(scan.goal)) do
      {:ok, {at, len, text, base}, _next} -> {:import, at, len, text, base}
      :error -> nil
    end
  end

  defp call(kind, paren, close, %{source: source, masked: masked, strings: strings} = scan) do
    bases = if kind == :worklet, do: @entry_bases, else: allowed_bases(scan.goal)

    with :error <- literal_url(scan, paren), :error <- constructed_url(scan, paren, bases) do
      nil
    else
      {:ok, {at, len, text, base}, next} ->
        {goal, credentials} = entry_options(kind, source, strings, masked, next, close)
        {:worker, at, len, text, goal, base, credentials}
    end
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

  defp script_arguments(scan, paren, close, state) do
    arguments(scan.masked, scan.source, scan.strings, paren + 1, close, [], state)
  end

  defp arguments(masked, source, strings, index, stop, acc, state) do
    index = skip(masked, index, stop)

    cond do
      index >= stop ->
        {Enum.reverse(acc), state}

      :binary.at(masked, index) == ?, ->
        arguments(masked, source, strings, index + 1, stop, acc, state)

      :binary.at(masked, index) in [?", ?', ?`] ->
        string_argument(masked, source, strings, index, stop, acc, state)

      true ->
        script_url_argument(masked, source, strings, index, stop, acc, state)
    end
  end

  defp string_argument(masked, source, strings, index, stop, acc, state) do
    state = count(state, 1)

    case one_string(masked, source, strings, index, stop) do
      {:ok, {at, len, text}, next} ->
        literal_scripts(masked, source, strings, at, len, text, next, stop, acc, state)

      {:skip, next} ->
        arguments(masked, source, strings, next, stop, acc, state)

      :error ->
        {Enum.reverse(acc), state}
    end
  end

  defp literal_scripts(masked, source, strings, at, len, text, next, stop, acc, state) do
    if literal_argument?(masked, {at, len}) do
      arguments(masked, source, strings, next, stop, [{:scripts, at, len, text} | acc], state)
    else
      arguments(masked, source, strings, skip_argument(masked, next, stop), stop, acc, state)
    end
  end

  defp script_url_argument(masked, source, strings, index, stop, acc, state) do
    state = count(state, 1)

    case url_argument(source, masked, strings, index, @entry_bases) do
      {:ok, {at, len, text, base}, next} ->
        arguments(
          masked,
          source,
          strings,
          next,
          stop,
          [{:scripts, at, len, text, base} | acc],
          state
        )

      :error ->
        arguments(masked, source, strings, skip_argument(masked, index, stop), stop, acc, state)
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

  defp entry_options(kind, source, strings, masked, next, close) do
    {parsed, credentials} = worker_goal(source, strings, masked, next, close)
    {goal_for(kind, parsed), credentials_for(kind, parsed, credentials)}
  end

  defp goal_for(:worklet, _parsed), do: :module
  defp goal_for(_kind, parsed), do: parsed

  defp credentials_for(:register, _parsed, _credentials), do: :same_origin
  defp credentials_for(:worklet, _parsed, credentials), do: credentials
  defp credentials_for(_kind, :module, credentials), do: credentials
  defp credentials_for(_kind, _parsed, _credentials), do: :same_origin

  defp worker_goal(source, strings, masked, next, close) do
    case options_brace(masked, next, close) do
      {start, stop} ->
        scan_options(source, strings, masked, start + 1, stop, 1, 0, 0, :script, :same_origin)

      nil ->
        {:script, :same_origin}
    end
  end

  defp options_brace(masked, next, close) do
    comma = skip(masked, next, close)
    if comma < close, do: brace_at(masked, comma, close)
  end

  defp brace_at(masked, comma, close) do
    start = skip(masked, comma + 1, close)

    if start < close and :binary.at(masked, start) == ?{ do
      brace_span(masked, start, close)
    else
      nil
    end
  end

  defp brace_span(masked, start, close) do
    case brace_end(masked, start + 1, close, 1) do
      nil -> nil
      stop -> {start, stop}
    end
  end

  defp brace_end(_masked, index, stop, _depth) when index >= stop, do: nil

  defp brace_end(masked, index, stop, depth) do
    case :binary.at(masked, index) do
      ?{ -> brace_end(masked, index + 1, stop, depth + 1)
      ?} when depth == 1 -> index
      ?} -> brace_end(masked, index + 1, stop, depth - 1)
      _char -> brace_end(masked, index + 1, stop, depth)
    end
  end

  defp scan_options(
         _source,
         _strings,
         _masked,
         index,
         stop,
         _braces,
         _parens,
         _brackets,
         goal,
         credentials
       )
       when index >= stop do
    {goal, credentials}
  end

  defp scan_options(
         source,
         strings,
         masked,
         index,
         stop,
         braces,
         parens,
         brackets,
         goal,
         credentials
       ) do
    case :binary.at(masked, index) do
      ?{ ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces + 1,
          parens,
          brackets,
          goal,
          credentials
        )

      ?} ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces - 1,
          parens,
          brackets,
          goal,
          credentials
        )

      ?( ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces,
          parens + 1,
          brackets,
          goal,
          credentials
        )

      ?) ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces,
          parens - 1,
          brackets,
          goal,
          credentials
        )

      ?[ ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces,
          parens,
          brackets + 1,
          goal,
          credentials
        )

      ?] ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces,
          parens,
          brackets - 1,
          goal,
          credentials
        )

      _char ->
        advance_options(
          source,
          strings,
          masked,
          index,
          stop,
          braces,
          parens,
          brackets,
          goal,
          credentials
        )
    end
  end

  defp advance_options(
         source,
         strings,
         masked,
         index,
         stop,
         braces,
         parens,
         brackets,
         goal,
         credentials
       ) do
    cond do
      option_level?(braces, parens, brackets) and
          option_key?(source, masked, strings, index, "type") ->
        apply_type(
          source,
          strings,
          masked,
          index,
          stop,
          braces,
          parens,
          brackets,
          goal,
          credentials
        )

      option_level?(braces, parens, brackets) and
          option_key?(source, masked, strings, index, "credentials") ->
        apply_credentials(
          source,
          strings,
          masked,
          index,
          stop,
          braces,
          parens,
          brackets,
          goal,
          credentials
        )

      true ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces,
          parens,
          brackets,
          goal,
          credentials
        )
    end
  end

  defp option_level?(braces, parens, brackets) do
    braces == 1 and parens == 0 and brackets == 0
  end

  defp apply_type(
         source,
         strings,
         masked,
         index,
         stop,
         braces,
         parens,
         brackets,
         goal,
         credentials
       ) do
    case option_value(source, strings, masked, index + 4, stop) do
      {:ok, text, next} ->
        scan_options(
          source,
          strings,
          masked,
          next,
          stop,
          braces,
          parens,
          brackets,
          script_goal(text),
          credentials
        )

      :no ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces,
          parens,
          brackets,
          goal,
          credentials
        )
    end
  end

  defp apply_credentials(
         source,
         strings,
         masked,
         index,
         stop,
         braces,
         parens,
         brackets,
         goal,
         credentials
       ) do
    case option_value(source, strings, masked, index + 11, stop) do
      {:ok, text, next} ->
        scan_options(
          source,
          strings,
          masked,
          next,
          stop,
          braces,
          parens,
          brackets,
          goal,
          worker_credential(text)
        )

      :no ->
        scan_options(
          source,
          strings,
          masked,
          index + 1,
          stop,
          braces,
          parens,
          brackets,
          goal,
          credentials
        )
    end
  end

  defp option_key?(source, masked, strings, index, name) do
    size = byte_size(name)

    index + size <= byte_size(source) and binary_part(source, index, size) == name and
      (masked_key?(masked, index, size) or StringSpans.member?(strings, index, index + size))
  end

  defp masked_key?(masked, index, size) do
    next = index + size

    binary_part(masked, index, size) == String.duplicate("_", size) and
      identifier_boundary?(masked, index) and
      (next >= byte_size(masked) or :binary.at(masked, next) != ?_)
  end

  defp option_value(source, strings, masked, index, stop) do
    index =
      if index < stop and :binary.at(masked, index) in [?", ?', ?`], do: index + 1, else: index

    index = skip(masked, index, stop)

    if index < stop and :binary.at(masked, index) == ?: do
      read_option(source, strings, masked, skip(masked, index + 1, stop), stop)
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

  # Pairs each call's opening paren with its closing paren in one pass. Text
  # between the calls is not read.
  defp call_ends(_masked, [], ends), do: ends

  defp call_ends(masked, [paren | _] = parens, ends) do
    <<_::binary-size(paren), text::binary>> = masked
    call_ends(text, paren, 0, [], parens, masked, ends)
  end

  defp call_ends(<<?(, rest::binary>>, index, depth, open, [index | parens], masked, ends),
    do: call_ends(rest, index + 1, depth + 1, [{depth, index} | open], parens, masked, ends)

  defp call_ends(<<?(, rest::binary>>, index, depth, open, parens, masked, ends),
    do: call_ends(rest, index + 1, depth + 1, open, parens, masked, ends)

  defp call_ends(<<?), rest::binary>>, index, depth, open, parens, masked, ends) do
    case open do
      [{start, paren}] when start == depth - 1 ->
        call_ends(masked, parens, [{paren, index} | ends])

      [{start, paren} | open] when start == depth - 1 ->
        call_ends(rest, index + 1, depth - 1, open, parens, masked, [{paren, index} | ends])

      open ->
        call_ends(rest, index + 1, depth - 1, open, parens, masked, ends)
    end
  end

  defp call_ends(<<_byte, rest::binary>>, index, depth, open, parens, masked, ends),
    do: call_ends(rest, index + 1, depth, open, parens, masked, ends)

  defp call_ends(<<>>, _index, _depth, _open, _parens, _masked, ends), do: ends

  defp skip(masked, index, stop) when index < stop do
    if :binary.at(masked, index) in [?\s, ?\t, ?\n, ?\r, ?\f],
      do: skip(masked, index + 1, stop),
      else: index
  end

  defp skip(_masked, index, _stop), do: index

  defp skip_argument(masked, index, stop), do: skip_argument(masked, index, stop, 0)

  defp skip_argument(_masked, index, stop, _depth) when index >= stop, do: stop

  defp skip_argument(masked, index, stop, depth) do
    case :binary.at(masked, index) do
      ?, when depth == 0 ->
        index

      open when open in [?(, ?[, ?{] ->
        skip_argument(masked, index + 1, stop, depth + 1)

      ?) when depth == 0 ->
        index

      close when close in [?), ?], ?}] and depth > 0 ->
        skip_argument(masked, index + 1, stop, depth - 1)

      _char ->
        skip_argument(masked, index + 1, stop, depth)
    end
  end
end

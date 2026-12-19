defmodule Crawler.Parser.JsParser.Scanner do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.JsParser.BodyContext
  alias Crawler.Parser.JsParser.ContextualKeywords
  alias Crawler.Parser.JsParser.ExpressionBoundary
  alias Crawler.Parser.JsParser.ForHeader
  alias Crawler.Parser.JsParser.Identifier
  alias Crawler.Parser.Spans

  @regex_prefix_keywords ~w(
    await case delete do else export extends in instanceof new return throw typeof void yield
  )
  @statement_heads ~w(if while for with switch catch)
  @block_heads ~w(do else finally try)
  @specifier_keywords ~w(import export from)
  @line_terminators ["\n", "\r", <<0x2028::utf8>>, <<0x2029::utf8>>]
  @white_space [?\s, ?\t, 0x0B, ?\f, 0xA0, 0x1680, 0x202F, 0x205F, 0x3000, 0xFEFF]

  # Comments and regex literals become spaces of the same length, with
  # newlines kept, so later matches use original byte indexes. Quoted contents
  # and non-specifier identifiers are masked too; completed literal ranges
  # identify specifiers. Unicode line terminators become an LF and two spaces
  # to keep original byte indexes. ECMAScript whitespace becomes equal-byte-length spaces.

  # The state, the garbage of one token, and the first blocks of the mask and the spans.
  @state_scratch 13_312
  # The result with the maps that hold it, and a short mask.
  @scan_words 40
  # The most that a token adds to the grammar lists: an open paren or brace, an
  # interpolation with the grammar that it saves, and any other token. What saves
  # the grammar also pays for the changed tops of its stacks.
  @open_words 64
  @template_words 96
  @token_words 24
  @blank String.duplicate(" ", 64)
  @name String.duplicate("_", 64)

  def scan_result(source, goal, budget) when is_binary(source) and goal in [:module, :script] do
    # The mask grows by doubling, so its block holds up to twice its size, and
    # the final copy has its size. The block lives until its next collection.
    mask = 3 * byte_size(source)

    with {:ok, budget} <-
           Budget.grow(budget, @scan_words, mask),
         {:ok, budget} <- Budget.reserve(budget, @state_scratch) do
      run(source, goal, budget, @state_scratch)
    end
  end

  defp run(source, goal, budget, scratch) do
    mask(source, <<>>, %{
      budget: budget,
      scratch: scratch,
      state: :code,
      quote: nil,
      regex_allowed?: true,
      parens: [],
      paren_count: 0,
      braces: [],
      brace_count: 0,
      block_allowed?: true,
      body: BodyContext.new(),
      keywords: ContextualKeywords.new(goal),
      templates: [],
      interpolation_depth: 0,
      statement_header: nil,
      for_headers: [],
      size: byte_size(source),
      string_start: nil,
      strings: <<>>,
      comments: <<>>,
      no_regex: nil,
      words: 0,
      capacity: 0,
      floor: 0,
      floors: [],
      part_count: 0
    })
  catch
    {:js_budget, error} -> error
  end

  defp mask(source, acc, context) do
    context = reserve_grammar(context, grammar_words(source, context))
    scan_token(source, acc, statement_context(source, context))
  end

  # The grammar lists grow only as text nests, so they are paid by what they
  # hold. `words` bounds it: each token adds the most that it can push, and a
  # count of the lists replaces the bound when it reaches the paid capacity. An
  # open template or parameter list keeps the lists of its start alive, so
  # `floor` is their count at that time.
  defp reserve_grammar(context, :none), do: context

  defp reserve_grammar(%{words: words, capacity: capacity} = context, pushed) do
    if words + pushed <= capacity,
      do: %{context | words: words + pushed},
      else: count_grammar(context, pushed)
  end

  defp count_grammar(context, pushed) do
    words = counted_words(context)
    capacity = max(context.capacity, 2 * (words + pushed))
    bytes = Budget.heap(capacity - context.capacity)

    %{
      context
      | words: words + pushed,
        capacity: capacity,
        budget: take(Budget.reserve(context.budget, bytes)),
        scratch: context.scratch + bytes
    }
  end

  defp counted_words(context), do: min(context.words, context.floor + held_words(context))

  # The lists of this time, and what the token adds, stay alive until the part
  # that starts here ends.
  defp raise_floor(context, pushed) do
    words = min(context.words, counted_words(context) + pushed)
    %{context | words: words, floor: words}
  end

  # A part is an open template or an open parameter list.
  defp open_part(context) do
    context = %{context | floors: [context.floor | context.floors]}
    raise_floor(%{context | part_count: context.part_count + 1}, @open_words)
  end

  defp close_part(context) do
    [floor | floors] = context.floors
    %{context | floor: floor, floors: floors, part_count: context.part_count - 1}
  end

  defp held_words(context) do
    BodyContext.words(context.body) +
      ContextualKeywords.words(context.keywords, context.paren_count, context.body.depth) +
      5 * context.paren_count + 2 * context.brace_count + ForHeader.words(context.for_headers) +
      64 * context.part_count
  end

  # The most heap words that the next token can add to the grammar lists.
  defp grammar_words(<<>>, _context), do: :none

  defp grammar_words(source, %{state: :code}), do: code_words(source)
  defp grammar_words(<<"${", _rest::binary>>, %{quote: ?`}), do: @template_words
  defp grammar_words(_source, _context), do: :none

  defp code_words(<<char, _rest::binary>>)
       when char in [?\s, ?\t, ?\n, ?\r, ?,, ?;, ?., ?:, ?!, ?+, ?-, ?/],
       do: :none

  defp code_words(<<char, _rest::binary>>) when char in [?(, ?{], do: @open_words
  defp code_words(<<char, _rest::binary>>) when char in [?), ?], ?}], do: 0
  defp code_words(_source), do: @token_words

  defp reserve_fact(context) do
    budget = take(Budget.grow(context.budget, 0, Spans.record_bytes(), facts: 1))
    %{context | budget: budget}
  end

  defp trim(spans, budget) do
    with {:error, _reason} = error <- Spans.trim(spans, budget), do: throw({:js_budget, error})
  end

  defp take({:ok, budget}), do: budget
  defp take({:error, _reason} = error), do: throw({:js_budget, error})

  defp statement_context(
         source,
         %{state: :code, regex_allowed?: false, body: %{line_boundary?: true}} = context
       ) do
    depth = context.body.depth
    pending? = ContextualKeywords.header_pending?(context.keywords, context.body)

    if ContextualKeywords.expression_owned?(context.keywords, depth) and
         ExpressionBoundary.confirmed?(
           source,
           context.body,
           pending?,
           ContextualKeywords.field_key?(context.keywords)
         ) do
      {_statement?, body} = BodyContext.operator(context.body, ?;)
      conditions = BodyContext.conditions(body)
      keywords = ContextualKeywords.operator(context.keywords, ?;, depth, conditions)
      %{code_context(context, true, true) | body: body, keywords: keywords}
    else
      context
    end
  end

  defp statement_context(_source, context), do: context

  defp scan_token(<<"#!", rest::binary>>, acc, %{state: :code, size: size} = context)
       when byte_size(rest) + 2 == size do
    {line, rest} = split_line(rest)

    mask(rest, blank(line, <<acc::binary, "  ">>), comment_context(context, line))
  end

  defp scan_token(<<>>, acc, context) do
    {:ok, strings, budget} = trim(context.strings, context.budget)
    {:ok, comments, budget} = trim(context.comments, budget)
    scan = {:binary.copy(acc), strings, comments}
    {:ok, budget} = Budget.release(budget, context.scratch)
    {:ok, scan, budget}
  end

  defp scan_token(<<char, rest::binary>>, acc, %{state: :code} = context)
       when char in [?\r, ?\n] do
    mask(rest, <<acc::binary, char>>, line_break_context(context))
  end

  defp scan_token(<<char, rest::binary>>, acc, %{state: :code} = context)
       when char in [?\s, ?\t, 0x0B, ?\f] do
    size = 1 + ascii_space_size(rest, 0)
    <<_run::binary-size(size - 1), rest::binary>> = rest
    mask(rest, fill(acc, @blank, size), context)
  end

  defp scan_token(<<char::utf8, rest::binary>>, acc, %{state: :code} = context)
       when char in @white_space or char in 0x2000..0x200A do
    mask(rest, fill(acc, @blank, byte_size(<<char::utf8>>)), context)
  end

  defp scan_token(<<char::utf8, rest::binary>>, acc, %{state: :code} = context)
       when char in [0x2028, 0x2029] do
    mask(rest, <<acc::binary, "\n  ">>, line_break_context(context))
  end

  defp scan_token(<<"//", rest::binary>>, acc, %{state: :code} = context) do
    context = reserve_fact(context)
    {line, rest_after} = split_line(rest)
    at = context.size - byte_size(rest) - 2
    context = add_comment(context, at, 2 + line_text_size(line))
    mask(rest_after, blank(line, <<acc::binary, "  ">>), comment_context(context, line))
  end

  defp scan_token(<<"/*", rest::binary>>, acc, %{state: :code} = context) do
    context = reserve_fact(context)
    {block, rest_after} = split_block(rest)
    at = context.size - byte_size(rest) - 2
    context = add_comment(context, at, 2 + byte_size(block))
    mask(rest_after, blank(block, <<acc::binary, "  ">>), comment_context(context, block))
  end

  defp scan_token(<<?/, rest::binary>>, acc, %{state: :code, regex_allowed?: true} = context) do
    case regex_size(rest, context.no_regex) do
      {:ok, size} ->
        <<_regex::binary-size(size), rest::binary>> = rest
        mask(rest, fill(acc, @blank, size + 1), code_context(context, false))

      {:no, no_regex} ->
        mask(rest, <<acc::binary, "/">>, %{code_context(context, true) | no_regex: no_regex})
    end
  end

  defp scan_token(<<?/, rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "/">>, code_context(context, true))
  end

  defp scan_token(
         <<?`, rest::binary>>,
         acc,
         %{state: :code, interpolation_depth: interpolation_depth, templates: templates} = context
       ) do
    mask(rest, <<acc::binary, "`">>, %{
      code_context(context, false)
      | state: :string,
        quote: ?`,
        interpolation_depth: 0,
        templates: [%{depth: interpolation_depth, grammar: nil} | templates],
        part_count: context.part_count + 1,
        string_start: context.size - byte_size(rest)
    })
  end

  defp scan_token(<<quote, rest::binary>>, acc, %{state: :code} = context)
       when quote in [?", ?'] do
    context = %{
      context
      | keywords: ContextualKeywords.literal_key(context.keywords, context.body.depth)
    }

    mask(rest, <<acc::binary, quote>>, %{
      code_context(context, false)
      | state: :string,
        quote: quote,
        string_start: context.size - byte_size(rest)
    })
  end

  defp scan_token(<<"...", rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "...">>, code_context(context, true))
  end

  defp scan_token(<<?., digit, _rest::binary>> = source, acc, %{state: :code} = context)
       when digit in ?0..?9,
       do: mask_number(source, acc, context)

  defp scan_token(<<?., rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, ".">>, %{
      code_context(context, false)
      | body: BodyContext.property(context.body)
    })
  end

  defp scan_token(<<"?.", rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "?.">>, %{
      code_context(context, false)
      | body: BodyContext.property(context.body)
    })
  end

  defp scan_token(<<"??", rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "??">>, code_context(context, true))
  end

  defp scan_token(<<char, _rest::binary>> = source, acc, %{state: :code} = context)
       when char in ?0..?9,
       do: mask_number(source, acc, context)

  defp scan_token(
         <<?(, rest::binary>>,
         acc,
         %{state: :code, parens: parens} = context
       ) do
    fallback = if context.statement_header, do: :stmt, else: :expr
    {kind, body} = BodyContext.open_paren(context.body, fallback)

    keywords =
      ContextualKeywords.open_paren(
        context.keywords,
        kind,
        body.depth,
        context.body.last_word
      )

    context =
      if ContextualKeywords.parameters?(keywords),
        do: open_part(context),
        else: context

    mask(rest, <<acc::binary, "(">>, %{
      code_context(context, true)
      | parens: [kind | parens],
        paren_count: context.paren_count + 1,
        body: body,
        keywords: keywords,
        for_headers: ForHeader.open(context.for_headers, context.statement_header, body.depth)
    })
  end

  defp scan_token(<<?), rest::binary>>, acc, %{state: :code, parens: [kind | parens]} = context) do
    context =
      if ContextualKeywords.parameters?(context.keywords),
        do: close_part(context),
        else: context

    mask(rest, <<acc::binary, ")">>, %{
      code_context(context, kind == :stmt, kind == :stmt)
      | parens: parens,
        paren_count: context.paren_count - 1,
        body: BodyContext.close_paren(context.body, kind),
        keywords: ContextualKeywords.close_paren(context.keywords, context.body.depth - 1),
        for_headers: ForHeader.close(context.for_headers, context.body.depth)
    })
  end

  defp scan_token(<<?), rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, ")">>, code_context(context, false))
  end

  defp scan_token(
         <<?{, rest::binary>>,
         acc,
         %{state: :code, interpolation_depth: interpolation_depth, braces: braces} = context
       ) do
    fallback = if context.block_allowed? or not context.regex_allowed?, do: :stmt, else: :expr
    {kind, body} = BodyContext.open_brace(context.body, fallback)

    keywords =
      if ContextualKeywords.arrow_block?(context.keywords, context.body),
        do: ContextualKeywords.block_arrow(context.keywords, body.depth),
        else:
          ContextualKeywords.open_brace(
            context.keywords,
            body.depth,
            cond do
              BodyContext.class_header?(context.body) -> :class
              kind == :expr -> :object
              true -> nil
            end
          )

    mask(rest, <<acc::binary, "{">>, %{
      code_context(context, true, kind != :expr)
      | braces: [kind | braces],
        brace_count: context.brace_count + 1,
        body: body,
        keywords: keywords,
        interpolation_depth: if(interpolation_depth > 0, do: interpolation_depth + 1, else: 0)
    })
  end

  defp scan_token(
         <<?}, rest::binary>>,
         acc,
         %{state: :code, interpolation_depth: 1, templates: [frame | templates]} = context
       ) do
    context = Map.merge(context, frame.grammar)

    mask(rest, <<acc::binary, "}">>, %{
      code_context(context, false)
      | state: :string,
        quote: ?`,
        templates: [%{frame | grammar: nil} | templates],
        interpolation_depth: 0,
        string_start: nil
    })
  end

  defp scan_token(
         <<?}, rest::binary>>,
         acc,
         %{state: :code, interpolation_depth: interpolation_depth, braces: [kind | braces]} =
           context
       ) do
    body = BodyContext.close(context.body)
    statement? = kind == :stmt and not ForHeader.binding?(context.for_headers, body.depth)

    mask(rest, <<acc::binary, "}">>, %{
      code_context(context, statement?, statement?)
      | braces: braces,
        brace_count: context.brace_count - 1,
        body: body,
        keywords: ContextualKeywords.close_brace(context.keywords, body.depth),
        interpolation_depth: max(interpolation_depth - 1, 0)
    })
  end

  defp scan_token(<<?}, rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "}">>, code_context(context, true, true))
  end

  defp scan_token(<<?], rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "]">>, %{
      code_context(context, false)
      | body: BodyContext.close(context.body),
        keywords: ContextualKeywords.close_bracket(context.keywords, context.body.depth - 1)
    })
  end

  defp scan_token(<<?[, rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "[">>, %{
      code_context(context, true)
      | body: BodyContext.open(context.body),
        keywords: ContextualKeywords.open_bracket(context.keywords, context.body.depth)
    })
  end

  defp scan_token(<<"=>", rest::binary>>, acc, %{state: :code} = context) do
    mask(rest, <<acc::binary, "=>">>, %{
      code_context(context, true)
      | body: BodyContext.arrow(context.body),
        keywords:
          ContextualKeywords.arrow(
            context.keywords,
            context.body.depth,
            BodyContext.conditions(context.body)
          )
    })
  end

  defp scan_token(<<operator::binary-size(2), rest::binary>>, acc, %{state: :code} = context)
       when operator in ["++", "--"] do
    mask(rest, <<acc::binary, operator::binary>>, code_context(context, context.regex_allowed?))
  end

  defp scan_token(<<char, rest::binary>>, acc, %{state: :code} = context)
       when char in [?=, ?,, ?:, ?;, ?!, ?&, ?|, ??, ?~, ?^, ?%, ?*, ?+, ?-, ?<, ?>] do
    {statement_start?, body} = BodyContext.operator(context.body, char)

    mask(rest, <<acc::binary, char>>, %{
      code_context(context, true, statement_start?)
      | body: body,
        keywords:
          ContextualKeywords.operator(
            context.keywords,
            char,
            context.body.depth,
            BodyContext.conditions(body)
          ),
        for_headers: ForHeader.operator(context.for_headers, context.body.depth, char)
    })
  end

  defp scan_token(<<?\\, char::utf8, rest::binary>>, acc, %{state: :string} = context) do
    mask(rest, blank(<<"\\", char::utf8>>, acc), context)
  end

  defp scan_token(<<?\\, char, rest::binary>>, acc, %{state: :string} = context) do
    mask(rest, blank(<<"\\", char>>, acc), context)
  end

  defp scan_token(
         <<"${", rest::binary>>,
         acc,
         %{state: :string, quote: ?`, templates: [frame | templates]} = context
       ) do
    grammar =
      Map.take(context, [
        :body,
        :keywords,
        :parens,
        :paren_count,
        :braces,
        :brace_count,
        :for_headers,
        :statement_header,
        :floor,
        :floors,
        :part_count
      ])

    context = raise_floor(context, @template_words)

    mask(rest, <<acc::binary, "${">>, %{
      code_context(context, true)
      | state: :code,
        quote: nil,
        interpolation_depth: 1,
        templates: [%{frame | grammar: grammar} | templates],
        string_start: nil
    })
  end

  defp scan_token(
         <<?`, rest::binary>>,
         acc,
         %{state: :string, quote: ?`, templates: [frame | templates]} = context
       ) do
    context = close_string(context, context.size - byte_size(rest) - 1)

    mask(rest, <<acc::binary, "`">>, %{
      code_context(context, false)
      | state: :code,
        quote: nil,
        interpolation_depth: frame.depth,
        templates: templates,
        part_count: context.part_count - 1
    })
  end

  defp scan_token(<<quote, rest::binary>>, acc, %{state: :string, quote: quote} = context) do
    context = close_string(context, context.size - byte_size(rest) - 1)

    mask(rest, <<acc::binary, quote>>, %{code_context(context, false) | state: :code, quote: nil})
  end

  defp scan_token(<<char, rest::binary>>, acc, %{state: :string} = context)
       when char in 0x20..0x7E do
    size = 1 + plain_size(rest, 0)
    <<_run::binary-size(size - 1), rest::binary>> = rest
    mask(rest, fill(acc, @blank, size), context)
  end

  defp scan_token(<<char::utf8, rest::binary>>, acc, %{state: :string} = context) do
    mask(rest, blank(<<char::utf8>>, acc), context)
  end

  defp scan_token(<<char, rest::binary>>, acc, %{state: :string} = context) do
    mask(rest, blank(<<char>>, acc), context)
  end

  defp scan_token(<<char, rest::binary>> = source, acc, %{state: :code} = context)
       when char in ?a..?z or char in ?A..?Z or char in [?_, ?$] do
    case ascii_ident_size(rest, 1) do
      {:ok, size} ->
        <<raw::binary-size(size), tail::binary>> = source
        mask_identifier(raw, tail, size, false, acc, context)

      :fallback ->
        scan_unicode_identifier(source, acc, context)
    end
  end

  defp scan_token(<<_char::utf8, _rest::binary>> = source, acc, %{state: :code} = context) do
    scan_unicode_identifier(source, acc, context)
  end

  defp scan_token(<<char, rest::binary>>, acc, context) do
    mask(rest, <<acc::binary, char>>, context)
  end

  defp scan_unicode_identifier(<<char::utf8, rest::binary>> = source, acc, context) do
    case Identifier.span(source) do
      {:ok, size, escaped?} ->
        <<raw::binary-size(size), tail::binary>> = source
        mask_identifier(raw, tail, size, escaped?, acc, context)

      :none ->
        mask(rest, <<acc::binary, char::utf8>>, context)
    end
  end

  defp mask_identifier(raw, rest, size, escaped?, acc, context) do
    keyword? = not escaped? and not context.body.property?

    acc =
      if keyword? and raw in @specifier_keywords,
        do: <<acc::binary, raw::binary>>,
        else: fill(acc, @name, size)

    mask(rest, acc, word_context(context, raw, keyword?, rest))
  end

  defp ascii_ident_size(<<char, rest::binary>>, size)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?_, ?$],
       do: ascii_ident_size(rest, size + 1)

  defp ascii_ident_size(<<char, _rest::binary>>, _size) when char >= 0x80 or char == ?\\,
    do: :fallback

  defp ascii_ident_size(_rest, size), do: {:ok, size}

  defp ascii_space_size(<<char, rest::binary>>, size) when char in [?\s, ?\t, 0x0B, ?\f],
    do: ascii_space_size(rest, size + 1)

  defp ascii_space_size(_rest, size), do: size

  defp mask_number(source, acc, context) do
    length = number_length(source)
    raw = binary_part(source, 0, length)
    rest = binary_part(source, length, byte_size(source) - length)
    keywords = ContextualKeywords.literal_key(context.keywords, context.body.depth)
    mask(rest, <<acc::binary, raw::binary>>, %{code_context(context, false) | keywords: keywords})
  end

  defp number_length(<<?0, x, d, rest::binary>>)
       when x in [?x, ?X] and (d in ?0..?9 or d in ?a..?f or d in ?A..?F or d == ?_) do
    {rest, len} = scan_hex(rest, 3)
    scan_opt_bigint(rest, len)
  end

  defp number_length(<<?0, b, d, rest::binary>>) when b in [?b, ?B] and d in [?0, ?1, ?_] do
    {rest, len} = scan_bin(rest, 3)
    scan_opt_bigint(rest, len)
  end

  defp number_length(<<?0, o, d, rest::binary>>)
       when o in [?o, ?O] and (d in ?0..?7 or d == ?_) do
    {rest, len} = scan_oct(rest, 3)
    scan_opt_bigint(rest, len)
  end

  defp number_length(<<?., d, rest::binary>>) when d in ?0..?9 do
    {rest, len} = scan_dec(rest, 2)
    {rest, len} = scan_opt_exp(rest, len)
    scan_opt_bigint(rest, len)
  end

  defp number_length(<<d, rest::binary>>) when d in ?0..?9 do
    {rest, len} = scan_dec(rest, 1)
    {rest, len} = scan_opt_frac(rest, len)
    {rest, len} = scan_opt_exp(rest, len)
    scan_opt_bigint(rest, len)
  end

  defp scan_hex(<<d, rest::binary>>, len)
       when d in ?0..?9 or d in ?a..?f or d in ?A..?F or d == ?_,
       do: scan_hex(rest, len + 1)

  defp scan_hex(rest, len), do: {rest, len}

  defp scan_bin(<<d, rest::binary>>, len) when d in [?0, ?1, ?_], do: scan_bin(rest, len + 1)
  defp scan_bin(rest, len), do: {rest, len}

  defp scan_oct(<<d, rest::binary>>, len) when d in ?0..?7 or d == ?_,
    do: scan_oct(rest, len + 1)

  defp scan_oct(rest, len), do: {rest, len}

  defp scan_dec(<<d, rest::binary>>, len) when d in ?0..?9 or d == ?_,
    do: scan_dec(rest, len + 1)

  defp scan_dec(rest, len), do: {rest, len}

  defp scan_opt_frac(<<?., rest::binary>>, len), do: scan_dec(rest, len + 1)
  defp scan_opt_frac(rest, len), do: {rest, len}

  defp scan_opt_exp(<<e, sign, d, rest::binary>>, len)
       when e in [?e, ?E] and sign in [?+, ?-] and (d in ?0..?9 or d == ?_),
       do: scan_dec(rest, len + 3)

  defp scan_opt_exp(<<e, d, rest::binary>>, len)
       when e in [?e, ?E] and (d in ?0..?9 or d == ?_),
       do: scan_dec(rest, len + 2)

  defp scan_opt_exp(rest, len), do: {rest, len}

  defp scan_opt_bigint(<<?n, _rest::binary>>, len), do: len + 1
  defp scan_opt_bigint(_rest, len), do: len

  defp code_context(context, regex_allowed?, block_allowed? \\ false) do
    %{
      context
      | regex_allowed?: regex_allowed?,
        block_allowed?: block_allowed?,
        body: BodyContext.reset(context.body),
        statement_header: nil
    }
  end

  defp line_break_context(context) do
    %{
      context
      | body: BodyContext.line_break(context.body, not context.regex_allowed?),
        keywords: ContextualKeywords.line_break(context.keywords, context.body.depth)
    }
  end

  defp comment_context(context, text) do
    if :binary.match(text, @line_terminators) == :nomatch,
      do: context,
      else: line_break_context(context)
  end

  defp word_context(context, word, keyword?, rest) do
    # `for await (` keeps the for-statement header.
    statement_header =
      cond do
        keyword? and word in @statement_heads -> word
        keyword? and context.statement_header == "for" and word == "await" -> "for"
        true -> nil
      end

    {for_of?, for_headers} =
      ForHeader.word(
        context.for_headers,
        context.body.depth,
        word,
        keyword? and not context.regex_allowed?,
        context.body.last_word
      )

    body = BodyContext.word(context.body, word, context.block_allowed?)

    keywords =
      ContextualKeywords.word(
        context.keywords,
        word,
        context.body.depth,
        not keyword?,
        if(context.body.line_boundary?, do: nil, else: context.body.last_word),
        rest
      )

    %{
      context
      | regex_allowed?:
          keyword? and ContextualKeywords.keyword?(keywords, word) and
            (word in @regex_prefix_keywords or for_of?),
        block_allowed?: keyword? and word in @block_heads,
        body: body,
        keywords: keywords,
        statement_header: statement_header,
        for_headers: for_headers
    }
  end

  defp add_comment(context, at, size),
    do: %{context | comments: Spans.put(context.comments, at, size)}

  defp line_text_size(line) do
    case :binary.match(line, @line_terminators) do
      {index, _length} -> index
      :nomatch -> byte_size(line)
    end
  end

  defp split_line(rest) do
    case :binary.match(rest, @line_terminators) do
      {index, length} ->
        taken = index + length
        {binary_part(rest, 0, taken), binary_part(rest, taken, byte_size(rest) - taken)}

      :nomatch ->
        {rest, <<>>}
    end
  end

  defp split_block(rest) do
    case :binary.match(rest, "*/") do
      {index, _} ->
        taken = index + 2
        {binary_part(rest, 0, taken), binary_part(rest, taken, byte_size(rest) - taken)}

      :nomatch ->
        {rest, <<>>}
    end
  end

  # Returns the size of the regex text with its closing slash.
  #
  # `no_regex` is the text and the class state that an earlier attempt, which
  # found no end on this line, reached. An attempt that meets it outside a class
  # also finds no end. Inside a class, the two meet after the next `]`, so only
  # a slash before the next bracket can end this attempt.
  defp regex_size(rest, nil) do
    case regex_end(rest, 0, false) do
      {:ok, size} -> {:ok, size}
      :no -> {:no, {rest, false}}
    end
  end

  defp regex_size(rest, {reached, class}) do
    case regex_advance(reached, class, byte_size(reached) - byte_size(rest)) do
      {:ok, false} -> {:no, {rest, false}}
      {:ok, true} -> class_regex_size(rest)
      :no -> regex_size(rest, nil)
    end
  end

  defp class_regex_size(rest) do
    case regex_end(rest, 0, :first) do
      {:ok, size} -> {:ok, size}
      :no -> {:no, {rest, true}}
    end
  end

  defp regex_advance(_rest, class, 0), do: {:ok, class}

  defp regex_advance(rest, class, size) when size > 0 do
    case regex_unit(rest) do
      nil -> :no
      {unit, rest} -> regex_advance(rest, regex_class(unit, class), size - regex_unit_size(unit))
    end
  end

  defp regex_advance(_rest, _class, _size), do: :no

  defp regex_end(rest, size, class) do
    case regex_unit(rest) do
      nil -> :no
      {?/, _rest} when class != true -> {:ok, size + 1}
      {unit, _rest} when class == :first and unit in [?[, ?]] -> :no
      {unit, rest} -> regex_end(rest, size + regex_unit_size(unit), regex_class(unit, class))
    end
  end

  defp regex_class(?[, false), do: true
  defp regex_class(?], true), do: false
  defp regex_class(_unit, class), do: class

  defp regex_unit_size(:escape), do: 2
  defp regex_unit_size(_byte), do: 1

  defp regex_unit(<<byte, rest::binary>>)
       when byte < 0x80 and byte not in [?\n, ?\r, ?\\],
       do: {byte, rest}

  defp regex_unit(<<char::utf8, _rest::binary>>) when char in [?\n, ?\r, 0x2028, 0x2029], do: nil
  defp regex_unit(<<?\\, _char, rest::binary>>), do: {:escape, rest}
  defp regex_unit(<<?\\>>), do: nil
  defp regex_unit(<<byte, rest::binary>>), do: {byte, rest}
  defp regex_unit(<<>>), do: nil

  # Appends `size` bytes of a constant block without a binary of that size.
  defp fill(acc, block, size) when size > 64,
    do: fill(<<acc::binary, block::binary>>, block, size - 64)

  defp fill(acc, block, size), do: <<acc::binary, binary_part(block, 0, size)::binary>>

  defp blank(<<byte, rest::binary>>, acc) when byte < 0x80 and byte not in [?\n, ?\r] do
    size = 1 + blank_ascii_size(rest, 0)
    <<_run::binary-size(size - 1), rest::binary>> = rest
    blank(rest, fill(acc, @blank, size))
  end

  defp blank(<<0xE2, 0x80, byte, rest::binary>>, acc) when byte in [0xA8, 0xA9],
    do: blank(rest, <<acc::binary, "\n  ">>)

  defp blank(<<byte, rest::binary>>, acc) when byte in [?\n, ?\r],
    do: blank(rest, <<acc::binary, byte>>)

  defp blank(<<_byte, rest::binary>>, acc), do: blank(rest, <<acc::binary, ?\s>>)
  defp blank(<<>>, acc), do: acc

  defp blank_ascii_size(<<byte, rest::binary>>, size)
       when byte < 0x80 and byte not in [?\n, ?\r],
       do: blank_ascii_size(rest, size + 1)

  defp blank_ascii_size(_rest, size), do: size

  # The size of text that cannot end or interpolate a literal.
  defp plain_size(<<byte, rest::binary>>, size)
       when byte in 0x20..0x7E and byte not in [?", ?', ?`, ?\\, ?$],
       do: plain_size(rest, size + 1)

  defp plain_size(_rest, size), do: size

  defp close_string(context, stop) do
    if context.string_start do
      context = reserve_fact(context)
      strings = Spans.put(context.strings, context.string_start, stop)
      %{context | strings: strings, string_start: nil}
    else
      context
    end
  end
end

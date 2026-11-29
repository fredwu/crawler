defmodule Crawler.Parser.JsParser.Scanner do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.JsParser.BodyContext
  alias Crawler.Parser.JsParser.ContextualKeywords
  alias Crawler.Parser.JsParser.ExpressionBoundary
  alias Crawler.Parser.JsParser.ForHeader
  alias Crawler.Parser.JsParser.Identifier

  @regex_prefix_keywords ~w(
    await case delete do else export extends in instanceof new return throw typeof void yield
  )
  @statement_heads ~w(if while for with switch catch)
  @block_heads ~w(do else finally try)
  @specifier_keywords ~w(import export from)
  @number ~r/^(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|(?:[0-9][0-9_]*(?:\.[0-9_]*)?|\.[0-9][0-9_]*)(?:[eE][+-]?[0-9_]+)?)[n]?/
  @line_terminators ["\n", "\r", <<0x2028::utf8>>, <<0x2029::utf8>>]
  @white_space [?\s, ?\t, 0x0B, ?\f, 0xA0, 0x1680, 0x202F, 0x205F, 0x3000, 0xFEFF]

  # Comments and regex literals become spaces of the same length, with
  # newlines kept, so later matches use original byte indexes. Quoted contents
  # and non-specifier identifiers are masked too; completed literal ranges
  # identify specifiers. Unicode line terminators become an LF and two spaces
  # to keep original byte indexes. ECMAScript whitespace becomes equal-byte-length spaces.

  def scan_result(source, goal, budget) when is_binary(source) and goal in [:module, :script] do
    size = byte_size(source)
    # The growing mask, its final copy, and scalar decoder buffers can overlap.
    scratch =
      size * (Budget.cost(:binary, 2) + Budget.cost(:list_cell, 4) + 2) +
        Budget.cost(:context, 8)

    with {:ok, budget} <-
           Budget.charge(budget, size + Budget.cost(:binary) + Budget.cost(:token)),
         {:ok, budget} <- Budget.reserve(budget, scratch) do
      run(source, goal, budget, scratch)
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
      braces: [],
      block_allowed?: true,
      body: BodyContext.new(),
      keywords: ContextualKeywords.new(goal),
      templates: [],
      interpolation_depth: 0,
      statement_header: nil,
      for_headers: [],
      size: byte_size(source),
      string_start: nil,
      strings: [],
      comments: [],
      no_regex: nil
    })
  catch
    {:js_budget, error} -> error
  end

  defp mask(source, acc, context) do
    context = reserve_transition(source, context)
    scan_token(source, acc, statement_context(source, context))
  end

  defp reserve_transition(<<>>, context), do: context

  defp reserve_transition(<<char::utf8, _rest::binary>>, %{state: :code} = context)
       when char in @white_space or char in 0x2000..0x200A or char in [10, 13, 0x2028, 0x2029],
       do: context

  defp reserve_transition(_source, %{state: :code} = context) do
    # Hold grammar capacity through flattening, including saved template grammar.
    bytes = Budget.cost(:frame, 4)
    budget = take(Budget.reserve(context.budget, bytes))
    %{context | budget: budget, scratch: context.scratch + bytes}
  end

  defp reserve_transition(_source, context), do: context

  defp reserve_fact(context) do
    budget =
      take(
        Budget.charge(
          context.budget,
          Budget.cost(:token) + Budget.cost(:list_cell, 2),
          facts: 1
        )
      )

    %{context | budget: budget}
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
           ContextualKeywords.field_key?(context.keywords, depth)
         ) do
      {_statement?, body} = BodyContext.operator(context.body, ?;)
      keywords = ContextualKeywords.operator(context.keywords, ?;, depth, length(body.ternaries))
      %{code_context(context, true, true) | body: body, keywords: keywords}
    else
      context
    end
  end

  defp statement_context(_source, context), do: context

  defp scan_token(<<"#!", rest::binary>>, acc, %{state: :code, size: size} = context)
       when byte_size(rest) + 2 == size do
    {line, rest} = split_line(rest)

    mask(rest, blank("#!" <> line, acc), comment_context(context, line))
  end

  defp scan_token(<<>>, acc, context) do
    scan =
      {:binary.copy(acc), Enum.reverse(context.strings), Enum.reverse(context.comments)}

    {:ok, budget} = Budget.release(context.budget, context.scratch)
    {:ok, scan, budget}
  end

  defp scan_token(<<char, rest::binary>>, acc, %{state: :code} = context)
       when char in [?\r, ?\n] do
    mask(rest, <<acc::binary, char>>, line_break_context(context))
  end

  defp scan_token(<<char::utf8, rest::binary>>, acc, %{state: :code} = context)
       when char in @white_space or char in 0x2000..0x200A do
    mask(rest, <<acc::binary, spaces(byte_size(<<char::utf8>>))::binary>>, context)
  end

  defp scan_token(<<char::utf8, rest::binary>>, acc, %{state: :code} = context)
       when char in [0x2028, 0x2029] do
    mask(rest, <<acc::binary, "\n  ">>, line_break_context(context))
  end

  defp scan_token(<<"//", rest::binary>>, acc, %{state: :code} = context) do
    context = reserve_fact(context)
    {line, rest_after} = split_line(rest)
    at = context.size - byte_size(rest) - 2
    context = add_comment(context, {at, 2 + line_text_size(line)})
    mask(rest_after, blank("//" <> line, acc), comment_context(context, line))
  end

  defp scan_token(<<"/*", rest::binary>>, acc, %{state: :code} = context) do
    context = reserve_fact(context)
    {block, rest_after} = split_block(rest)
    at = context.size - byte_size(rest) - 2
    context = add_comment(context, {at, 2 + byte_size(block)})
    mask(rest_after, blank("/*" <> block, acc), comment_context(context, block))
  end

  defp scan_token(<<?/, rest::binary>>, acc, %{state: :code, regex_allowed?: true} = context) do
    case regex_size(rest, context.no_regex) do
      {:ok, size} ->
        <<_regex::binary-size(size), rest::binary>> = rest
        mask(rest, <<acc::binary, spaces(size + 1)::binary>>, code_context(context, false))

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

    mask(rest, <<acc::binary, "(">>, %{
      code_context(context, true)
      | parens: [kind | parens],
        body: body,
        keywords:
          ContextualKeywords.open_paren(
            context.keywords,
            kind,
            body.depth,
            context.body.last_word
          ),
        for_headers: ForHeader.open(context.for_headers, context.statement_header, body.depth)
    })
  end

  defp scan_token(<<?), rest::binary>>, acc, %{state: :code, parens: [kind | parens]} = context) do
    mask(rest, <<acc::binary, ")">>, %{
      code_context(context, kind == :stmt, kind == :stmt)
      | parens: parens,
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
            kind,
            body.depth,
            cond do
              match?([{"class", _, _} | _], context.body.headers) -> :class
              kind == :expr -> :object
              true -> nil
            end
          )

    mask(rest, <<acc::binary, "{">>, %{
      code_context(context, true, kind != :expr)
      | braces: [kind | braces],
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
            length(context.body.ternaries)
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
            length(body.ternaries)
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
      Map.take(context, [:body, :keywords, :parens, :braces, :for_headers, :statement_header])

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
        templates: templates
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
    mask(rest, <<acc::binary, spaces(size)::binary>>, context)
  end

  defp scan_token(<<char::utf8, rest::binary>>, acc, %{state: :string} = context) do
    mask(rest, blank(<<char::utf8>>, acc), context)
  end

  defp scan_token(<<char, rest::binary>>, acc, %{state: :string} = context) do
    mask(rest, blank(<<char>>, acc), context)
  end

  defp scan_token(<<char::utf8, rest::binary>> = source, acc, %{state: :code} = context) do
    case Identifier.take(source) do
      {:ok, raw, name, rest} ->
        keyword? = raw == name and not context.body.property?

        masked =
          if keyword? and name in @specifier_keywords,
            do: raw,
            else: :binary.copy("_", byte_size(raw))

        mask(rest, <<acc::binary, masked::binary>>, word_context(context, raw, keyword?, rest))

      :none ->
        mask(rest, <<acc::binary, char::utf8>>, context)
    end
  end

  defp scan_token(<<char, rest::binary>>, acc, context) do
    mask(rest, <<acc::binary, char>>, context)
  end

  defp mask_number(source, acc, context) do
    [{0, length}] = Regex.run(@number, source, return: :index)
    raw = binary_part(source, 0, length)
    rest = binary_part(source, length, byte_size(source) - length)
    keywords = ContextualKeywords.literal_key(context.keywords, context.body.depth)
    mask(rest, <<acc::binary, raw::binary>>, %{code_context(context, false) | keywords: keywords})
  end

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

  defp add_comment(context, span), do: %{context | comments: [span | context.comments]}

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

  defp regex_unit(<<char::utf8, _rest::binary>>) when char in [?\n, ?\r, 0x2028, 0x2029], do: nil
  defp regex_unit(<<?\\, _char, rest::binary>>), do: {:escape, rest}
  defp regex_unit(<<?\\>>), do: nil
  defp regex_unit(<<byte, rest::binary>>), do: {byte, rest}
  defp regex_unit(<<>>), do: nil

  defp spaces(n) when n > 0, do: :binary.copy(<<?\s>>, n)
  defp spaces(_n), do: <<>>

  defp blank(<<char::utf8, rest::binary>>, acc) when char in [0x2028, 0x2029],
    do: blank(rest, <<acc::binary, "\n  ">>)

  defp blank(<<byte, rest::binary>>, acc) when byte in [?\n, ?\r],
    do: blank(rest, <<acc::binary, byte>>)

  defp blank(<<_byte, rest::binary>>, acc), do: blank(rest, <<acc::binary, ?\s>>)
  defp blank(<<>>, acc), do: acc

  # The size of text that cannot end or interpolate a literal.
  defp plain_size(<<byte, rest::binary>>, size)
       when byte in 0x20..0x7E and byte not in [?", ?', ?`, ?\\, ?$],
       do: plain_size(rest, size + 1)

  defp plain_size(_rest, size), do: size

  defp close_string(context, stop) do
    if context.string_start do
      context = reserve_fact(context)
      %{context | strings: [{context.string_start, stop} | context.strings], string_start: nil}
    else
      context
    end
  end
end

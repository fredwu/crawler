defmodule Crawler.Parser.JsParser.ContextualKeywords do
  @moduledoc false

  alias Crawler.Parser.JsParser.BodyContext
  alias Crawler.Parser.JsParser.DepthStack
  alias Crawler.Parser.JsParser.Levels
  alias Crawler.Parser.JsParser.MethodHeader

  @white_space [0x09, 0x0B, 0x0C, 0x20, 0xA0, 0x1680, 0x202F, 0x205F, 0x3000, 0xFEFF]

  def new(goal \\ :module) when goal in [:script, :module] do
    root = scope(:root, 0, if(goal == :module, do: ["await"], else: []))

    %{
      scopes: DepthStack.push(DepthStack.new(), root, 0),
      levels: Levels.new(),
      lingering: 0,
      function: nil,
      method: nil,
      computed: DepthStack.new(),
      property_head: nil,
      pending_body: nil,
      parens: [],
      arrow: nil
    }
  end

  def keyword?(%{scopes: scopes}, word) when word in ["await", "yield"],
    do: word in DepthStack.entry(scopes).forced

  def keyword?(_context, _word), do: true

  def word(context, word, depth, property?, previous, rest) do
    next = next_token(rest)
    context = field_key(context, depth)

    method =
      MethodHeader.word(
        context.method,
        word,
        depth,
        context.property_head == depth,
        next,
        Levels.container(context.levels) == :class
      )

    function =
      if word == "function" and not property? and not MethodHeader.ready?(method, depth + 1),
        do: %{depth: depth, forced: if(previous == "async", do: ["await"], else: [])},
        else: context.function

    arrow =
      if next == :arrow and not property?,
        do: scope(:arrow, depth, if(previous == "async", do: ["await"], else: [])),
        else: nil

    %{
      context
      | function: function,
        method: method,
        arrow: arrow,
        property_head: nil
    }
  end

  def literal_key(context, depth) do
    context = field_key(context, depth)

    %{
      context
      | method: MethodHeader.key(context.method, depth, context.property_head == depth),
        property_head: nil
    }
  end

  def line_break(context, depth) do
    method = MethodHeader.line_break(context.method, depth)

    property_head =
      if context.method != nil and method == nil and container?(context),
        do: depth,
        else: context.property_head

    %{context | method: method, property_head: property_head}
  end

  def open_paren(context, kind, depth, previous) do
    context = %{context | levels: Levels.open(context.levels)}
    ready? = MethodHeader.ready?(context.method, depth)

    cond do
      ready? ->
        enter_function(context, depth, context.method.forced, ready?)

      match?({:function, _kind}, kind) ->
        forced = if context.function, do: context.function.forced, else: []
        enter_function(context, depth, forced, ready?)

      true ->
        candidate = scope(:arrow, depth, if(previous == "async", do: ["await"], else: []))
        %{context | parens: [candidate | context.parens]}
    end
  end

  defp enter_function(context, depth, forced, ready?) do
    member? = ready? and Levels.outer_container(context.levels) == :class
    frame = Map.put(scope(:function, depth, forced), :member?, member?)
    levels = if member?, do: Levels.end_outer_field(context.levels), else: context.levels

    %{
      context
      | scopes: DepthStack.push(context.scopes, frame, depth),
        levels: levels,
        function: nil,
        method: nil,
        parens: [{:function, frame, context.scopes} | context.parens]
    }
  end

  @doc "Whether the innermost open paren holds the parameters of a function."
  def parameters?(%{parens: [{:function, _frame, _scopes} | _parens]}), do: true
  def parameters?(_context), do: false

  def close_paren(%{parens: [{:function, frame, scopes} | parens]} = context, depth) do
    %{
      context
      | scopes: scopes,
        levels: Levels.close_parameters(context.levels),
        lingering: context.lingering + 1,
        parens: parens,
        pending_body: %{frame | depth: depth + 1}
    }
  end

  def close_paren(%{parens: [candidate | parens]} = context, depth) do
    %{close(context, depth) | parens: parens, arrow: %{candidate | depth: depth}}
  end

  def close_paren(context, depth), do: close(context, depth)

  def open_brace(context, depth, kind),
    do: enter_brace(%{context | levels: Levels.open(context.levels)}, depth, kind)

  defp enter_brace(%{pending_body: frame} = context, depth, _kind) when not is_nil(frame) do
    levels = if frame.member?, do: Levels.put_member(context.levels), else: context.levels
    scopes = DepthStack.push(context.scopes, %{frame | depth: depth}, depth)
    %{context | scopes: scopes, levels: levels, pending_body: nil}
  end

  defp enter_brace(context, _depth, nil) do
    if Levels.outer_container(context.levels) == :class and
         match?(%{phase: :static}, context.method) do
      levels = context.levels |> Levels.put_member() |> Levels.end_outer_field()
      %{context | levels: levels, method: nil}
    else
      context
    end
  end

  defp enter_brace(context, depth, kind),
    do: %{context | levels: Levels.put_container(context.levels, kind), property_head: depth}

  defp container?(context), do: Levels.container(context.levels) != nil

  def open_bracket(context, depth) do
    context = field_key(context, depth)
    header = MethodHeader.key(context.method, depth, context.property_head == depth)
    levels = Levels.open(context.levels)

    if MethodHeader.ready?(header, depth + 1) do
      computed = DepthStack.push(context.computed, header, depth)
      %{context | levels: levels, computed: computed, method: nil, property_head: nil}
    else
      %{context | levels: levels}
    end
  end

  def close_bracket(context, depth) do
    context = close(context, depth)

    if DepthStack.at?(context.computed, depth) do
      header = DepthStack.entry(context.computed)
      %{context | method: header, computed: DepthStack.pop(context.computed)}
    else
      context
    end
  end

  def close_brace(context, depth) do
    member? = Levels.member?(context.levels)
    context = close(context, depth)
    %{context | property_head: if(member?, do: depth, else: nil)}
  end

  def arrow(context, depth, conditions) do
    frame = Map.put(context.arrow || scope(:arrow, depth, []), :conditions, conditions)
    scopes = DepthStack.push(context.scopes, %{frame | depth: depth}, depth)
    %{context | scopes: scopes, pending_body: nil, arrow: nil}
  end

  def arrow_block?(
        %{pending_body: nil} = context,
        %{depth: depth, next: :expression_body}
      ),
      do: arrow?(context, depth)

  def arrow_block?(_context, _body), do: false

  defp arrow?(context, depth),
    do: match?(%{kind: :arrow, depth: ^depth}, DepthStack.entry(context.scopes))

  def block_arrow(context, depth) do
    frame = %{DepthStack.entry(context.scopes) | depth: depth, kind: :function}
    scopes = DepthStack.replace(context.scopes, frame, depth)
    %{context | levels: Levels.open(context.levels), scopes: scopes}
  end

  def operator(context, operator, depth, conditions) do
    context = end_arrow(context, operator, depth, conditions)

    function =
      case {context.function, operator} do
        {%{depth: ^depth} = header, ?*} -> MethodHeader.force_yield(header)
        {_header, op} when op in [?=, ?,, ?:, ?;] -> nil
        {header, _op} -> header
      end

    %{
      context
      | function: function,
        levels: field_operator(context.levels, operator),
        method:
          MethodHeader.operator(context.method, operator, depth, context.property_head == depth),
        arrow: nil,
        property_head: if(operator in [?;, ?,] and container?(context), do: depth, else: nil)
    }
  end

  defp field_operator(levels, ?;), do: Levels.put_field(levels, nil)

  defp field_operator(levels, ?=),
    do: if(Levels.field(levels), do: Levels.put_field(levels, :value), else: levels)

  defp field_operator(levels, _operator), do: levels

  def close(context, depth) do
    depth = max(depth, 0)

    %{
      context
      | scopes: DepthStack.close(context.scopes, depth),
        levels: Levels.close(context.levels),
        lingering: 0,
        computed: DepthStack.close(context.computed, depth),
        method: MethodHeader.close(context.method, depth),
        property_head: nil
    }
  end

  @doc "The heap words of the stacks, with `parens` open parens on level `depth`."
  def words(context, parens, depth) do
    16 * DepthStack.height(context.scopes) + 14 * DepthStack.height(context.computed) +
      20 * parens + Levels.words(depth, context.lingering)
  end

  def expression_owned?(context, depth),
    do: arrow?(context, depth) or Levels.field(context.levels) != nil

  def field_key?(context), do: Levels.field(context.levels) == :key

  def header_pending?(context, %{depth: depth} = body) do
    context.pending_body != nil or context.function != nil or
      match?(%{depth: ^depth, phase: phase} when phase in [:prefix, :static], context.method) or
      (BodyContext.header?(body) and not field_key?(context))
  end

  defp field_key(context, depth) do
    if context.property_head == depth and Levels.container(context.levels) == :class,
      do: %{context | levels: Levels.put_field(context.levels, :key)},
      else: context
  end

  defp end_arrow(context, operator, depth, conditions) do
    if arrow?(context, depth) and
         (operator in [?;, ?,] or
            (operator == ?: and DepthStack.entry(context.scopes).conditions > conditions)) do
      context = %{context | scopes: DepthStack.pop(context.scopes)}
      end_arrow(context, operator, depth, conditions)
    else
      context
    end
  end

  defp scope(kind, depth, forced), do: %{kind: kind, depth: depth, forced: forced}

  defp next_token(<<char::utf8, rest::binary>>)
       when char in @white_space or char in 0x2000..0x200A or char in [0x0A, 0x0D, 0x2028, 0x2029],
       do: next_token(rest)

  defp next_token(<<"/*", rest::binary>>) do
    case :binary.match(rest, "*/") do
      {at, 2} -> next_token(binary_part(rest, at + 2, byte_size(rest) - at - 2))
      :nomatch -> nil
    end
  end

  defp next_token(<<"//", rest::binary>>) do
    case :binary.match(rest, ["\n", "\r", <<0x2028::utf8>>, <<0x2029::utf8>>]) do
      {at, length} -> next_token(binary_part(rest, at + length, byte_size(rest) - at - length))
      :nomatch -> nil
    end
  end

  defp next_token(<<"=>", _rest::binary>>), do: :arrow
  defp next_token(<<char, _rest::binary>>), do: char
  defp next_token(<<>>), do: nil
end

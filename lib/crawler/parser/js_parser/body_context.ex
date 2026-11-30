defmodule Crawler.Parser.JsParser.BodyContext do
  @moduledoc false

  alias Crawler.Parser.JsParser.DepthStack

  # No entry of a stack is deeper than the current depth when it is added, and
  # none stays deeper than it when a level closes. So the deepest entries come
  # first.

  def new do
    %{
      headers: DepthStack.new(),
      next: nil,
      prefix?: false,
      property?: false,
      depth: 0,
      line_boundary?: false,
      last_word: nil,
      pending_label?: false,
      case_labels: DepthStack.new(),
      ternaries: DepthStack.new()
    }
  end

  def reset(context) do
    %{
      context
      | next: nil,
        prefix?: false,
        property?: false,
        line_boundary?: false,
        last_word: nil,
        pending_label?: false
    }
  end

  def line_break(context, expression_complete?) do
    boundary? = expression_complete? or context.last_word in ["return", "yield"]
    %{context | line_boundary?: context.line_boundary? or boundary?}
  end

  def word(context, word, statement_start?) do
    declaration? = statement_start? or context.prefix? or context.line_boundary?

    prefix? =
      not context.property? and
        (word == "export" or (word in ["async", "default"] and declaration?))

    %{
      reset(context)
      | headers: track_header(context, word, declaration?),
        prefix?: prefix?,
        last_word: if(context.property?, do: nil, else: word),
        pending_label?:
          not context.property? and word not in ["case", "default"] and
            (statement_start? or context.line_boundary?),
        case_labels: track_case_label(context, word, declaration?)
    }
  end

  defp track_header(context, word, declaration?) do
    if word in ["function", "class"] and not context.property? do
      kind = if declaration?, do: :stmt, else: :expression_body
      DepthStack.push(context.headers, header(word, kind), context.depth)
    else
      context.headers
    end
  end

  # The header does not keep a part of the source.
  defp header("function", kind), do: {"function", kind}
  defp header("class", kind), do: {"class", kind}

  defp track_case_label(context, word, declaration?) do
    if word in ["case", "default"] and declaration? and not context.property?,
      do: DepthStack.push(context.case_labels, nil, context.depth),
      else: context.case_labels
  end

  def property(context), do: %{reset(context) | property?: true}
  def arrow(context), do: %{reset(context) | next: :expression_body}

  def operator(context, operator) do
    {statement_start?, context} = statement_boundary(context, operator)

    headers =
      if operator in [?=, ?,, ?:, ?;],
        do: DepthStack.drop(context.headers, context.depth - 1),
        else: context.headers

    {statement_start?, %{reset(context) | headers: headers}}
  end

  defp statement_boundary(context, ??),
    do: {false, %{context | ternaries: DepthStack.push(context.ternaries, nil, context.depth)}}

  defp statement_boundary(%{depth: depth} = context, ?:) do
    cond do
      DepthStack.at?(context.ternaries, depth) ->
        {false, %{context | ternaries: DepthStack.pop(context.ternaries)}}

      DepthStack.at?(context.case_labels, depth) ->
        {true, %{context | case_labels: DepthStack.pop(context.case_labels)}}

      true ->
        {context.pending_label?, context}
    end
  end

  defp statement_boundary(context, operator), do: {operator == ?;, context}

  @doc "Whether the last open header is the one of a class."
  def class_header?(context), do: match?({"class", _kind}, DepthStack.entry(context.headers))

  @doc "Whether a header is open on the current level."
  def header?(context), do: DepthStack.at?(context.headers, context.depth)

  @doc "The number of the open conditions."
  def conditions(context), do: DepthStack.height(context.ternaries)

  def open_paren(context, fallback) do
    with true <- header?(context),
         {"function", kind} <- DepthStack.entry(context.headers) do
      {{:function, kind}, %{open(context) | headers: DepthStack.pop(context.headers)}}
    else
      _other -> {fallback, open(context)}
    end
  end

  def close_paren(context, {:function, kind}), do: %{close(context) | next: kind}
  def close_paren(context, _kind), do: close(context)

  def open_brace(%{next: kind} = context, _fallback) when not is_nil(kind) do
    {kind, open(context)}
  end

  def open_brace(context, fallback) do
    with true <- header?(context),
         {"class", kind} <- DepthStack.entry(context.headers) do
      {kind, %{open(context) | headers: DepthStack.pop(context.headers)}}
    else
      _other -> {if(context.line_boundary?, do: :stmt, else: fallback), open(context)}
    end
  end

  def open(context), do: %{reset(context) | depth: context.depth + 1}

  def close(context) do
    depth = max(context.depth - 1, 0)

    %{
      reset(context)
      | depth: depth,
        headers: DepthStack.drop(context.headers, depth),
        case_labels: DepthStack.drop(context.case_labels, depth),
        ternaries: DepthStack.drop(context.ternaries, depth)
    }
  end

  @doc "The heap words of the stacks. A header counts with its entry."
  def words(context) do
    cells =
      DepthStack.height(context.headers) + DepthStack.height(context.case_labels) +
        DepthStack.height(context.ternaries)

    DepthStack.cell_words() * cells + 3 * DepthStack.height(context.headers)
  end
end

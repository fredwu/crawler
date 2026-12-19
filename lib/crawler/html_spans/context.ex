defmodule Crawler.HTMLSpans.Context do
  @moduledoc false

  alias Crawler.HTMLSpans

  # A node with its name, a part of the source, its stack cell, and its depth cell.
  @node_words 22
  # Extra heap words charged when a tag name adds a new entry to the depth index map.
  @map_key_words 10
  @html_void ~w(area base br col embed hr img input link meta param source track wbr)
  @svg_integration ~w(foreignobject desc title)
  @math_text ~w(mi mo mn ms mtext)
  @html_scope ~w(applet caption html table td th marquee object select template)
  @table_elements ~w(caption colgroup table tbody td tfoot th thead tr)
  @foreign_breakout ~w(b big blockquote body br center code dd div dl dt em embed h1 h2 h3 h4 h5 h6 head hr i img li listing menu meta nobr ol p pre ruby s small span strong strike sub sup table tt u ul var)

  defstruct stack: [], depth: 0, html_depths: %{}, foreign_depths: %{}

  def new, do: %__MODULE__{}

  # Each node holds the answers for itself and its ancestors.
  def in_template?(%__MODULE__{stack: [{_, _, _, in_template?, _, _, _, _, _, _} | _]}),
    do: in_template?

  def in_template?(%__MODULE__{stack: []}), do: false
  def in_template?([%{in_template?: in_template?} | _rest]), do: in_template?
  def in_template?([]), do: false

  def in_shadow_root?(%__MODULE__{stack: [{_, _, _, _, in_shadow_root?, _, _, _, _, _} | _]}),
    do: in_shadow_root?

  def in_shadow_root?(%__MODULE__{stack: []}), do: false
  def in_shadow_root?([%{in_shadow_root?: in_shadow_root?} | _rest]), do: in_shadow_root?
  def in_shadow_root?([]), do: false

  def foreign?(%__MODULE__{stack: [{_, namespace, _, _, _, _, _, _, _, _} | _]}),
    do: namespace != :html

  def foreign?(%__MODULE__{stack: []}), do: false
  def foreign?([%{namespace: namespace} | _]), do: namespace != :html
  def foreign?([]), do: false

  @doc "Resolves a closing tag in one O(1)-amortized lookup, returning `{namespace, next_context}`."
  def close(name, %__MODULE__{} = ctx) do
    ctx = if name in ["br", "p"], do: leave_foreign_ctx(ctx), else: ctx

    case ctx.stack do
      [] ->
        {:html, ctx}

      [{_, top_ns, _, _, _, default_barrier, table_barrier, last_html, _, _} | _] ->
        close_top(ctx, name, top_ns, default_barrier, table_barrier, last_html)
    end
  end

  defp close_top(ctx, name, top_ns, default_barrier, table_barrier, last_html) do
    case foreign_match_depth(top_ns, name, last_html, ctx.foreign_depths) do
      depth when is_integer(depth) ->
        pop_to(ctx, depth)

      nil ->
        close_html(ctx, name, default_barrier, table_barrier)
    end
  end

  defp close_html(ctx, name, default_barrier, table_barrier) do
    case html_match_depth(name, default_barrier, table_barrier, ctx.html_depths) do
      depth when is_integer(depth) ->
        {_ns, next_ctx} = pop_to(ctx, depth)
        {:html, next_ctx}

      nil ->
        {:html, ctx}
    end
  end

  def namespace(%{closing?: true, name: name}, %__MODULE__{} = ctx) do
    {namespace, _next_ctx} = close(name, ctx)
    namespace
  end

  def namespace(tag, %__MODULE__{stack: stack}) do
    inherited = inherited_namespace_ctx(tag, stack)

    cond do
      tag.name == "svg" and svg_entry_ctx?(inherited, stack) -> :svg
      tag.name == "math" and inherited == :html -> :math
      inherited != :html and foreign_breakout?(tag) -> :html
      true -> inherited
    end
  end

  def namespace(%{closing?: true, name: name}, stack) do
    stack = closing_context(name, stack)

    case closing_parent(name, stack) do
      nil -> :html
      {parent, _rest} -> parent.namespace
    end
  end

  def namespace(tag, stack) do
    inherited = inherited_namespace(tag, List.first(stack))

    cond do
      tag.name == "svg" and svg_entry?(inherited, stack) -> :svg
      tag.name == "math" and inherited == :html -> :math
      inherited != :html and foreign_breakout?(tag) -> :html
      true -> inherited
    end
  end

  defp svg_entry_ctx?(:html, _stack), do: true

  defp svg_entry_ctx?(_inherited, [{"annotation-xml", :math, _, _, _, _, _, _, _, _} | _]),
    do: true

  defp svg_entry_ctx?(_inherited, _stack), do: false

  defp svg_entry?(:html, _stack), do: true
  defp svg_entry?(_inherited, [%{namespace: :math, name: "annotation-xml"} | _]), do: true
  defp svg_entry?(_inherited, _stack), do: false

  defp foreign_breakout?(%{name: "font"} = tag) do
    tag
    |> context_attributes()
    |> Enum.any?(&(&1.name in ~w(color face size)))
  end

  defp foreign_breakout?(tag), do: tag.name in @foreign_breakout

  def advance(%{closing?: true, name: name}, _namespace, %__MODULE__{} = ctx) do
    {_namespace, next_ctx} = close(name, ctx)
    next_ctx
  end

  def advance(tag, namespace, %__MODULE__{} = ctx) do
    ctx = if namespace == :html, do: leave_foreign_ctx(ctx), else: ctx

    if tag.content_span || (namespace != :html and tag.self_closing?) ||
         (namespace == :html and tag.name in @html_void) do
      ctx
    else
      push_ctx(tag, namespace, ctx)
    end
  end

  def advance(%{closing?: true, name: name}, _namespace, stack) do
    stack = closing_context(name, stack)

    case closing_parent(name, stack) do
      {_parent, rest} -> rest
      nil -> stack
    end
  end

  def advance(tag, namespace, stack) do
    stack = if namespace == :html, do: leave_foreign(stack), else: stack

    if tag.content_span || (namespace != :html and tag.self_closing?) ||
         (namespace == :html and tag.name in @html_void) do
      stack
    else
      [stack_node(tag, namespace, stack) | stack]
    end
  end

  @doc "The heap words, and the bytes beside the heap, that the live stack holds."
  def held(%__MODULE__{stack: [{_, _, _, _, _, _, _, _, words, bytes} | _]}), do: {words, bytes}
  def held(%__MODULE__{stack: []}), do: {0, 0}
  def held([%{held: held} | _rest]), do: held
  def held([]), do: {0, 0}

  defp push_ctx(tag, namespace, ctx) do
    depth = ctx.depth + 1
    in_template_parent? = in_template?(ctx)
    in_shadow_parent? = in_shadow_root?(ctx)
    shadow_root? = shadow_root?(tag, namespace, ctx)
    template? = tag.name == "template" and namespace == :html and not shadow_root?

    {prev_default, prev_table, prev_html, prev_words, prev_bytes} =
      case ctx.stack do
        [{_, _, _, _, _, d, t, h, w, b} | _] -> {d, t, h, w, b}
        [] -> {0, 0, 0, 0, 0}
      end

    default_barrier = if default_barrier?(namespace, tag.name), do: depth, else: prev_default
    table_barrier = if table_barrier?(namespace, tag.name), do: depth, else: prev_table
    last_html = if namespace == :html, do: depth, else: prev_html

    {html_depths, foreign_depths, new_key?} =
      if namespace == :html do
        {depths, new?} = push_depth(ctx.html_depths, tag.name, depth)
        {depths, ctx.foreign_depths, new?}
      else
        {depths, new?} = push_depth(ctx.foreign_depths, tag.name, depth)
        {ctx.html_depths, depths, new?}
      end

    {name_words, name_bytes} = HTMLSpans.copied_name(tag)
    extra = if new_key?, do: @map_key_words, else: 0
    held_words = prev_words + @node_words + extra + name_words
    held_bytes = prev_bytes + name_bytes

    node =
      {tag.name, namespace, html_children?(tag, namespace), template? or in_template_parent?,
       shadow_root? or in_shadow_parent?, default_barrier, table_barrier, last_html, held_words,
       held_bytes}

    %{
      ctx
      | stack: [node | ctx.stack],
        depth: depth,
        html_depths: html_depths,
        foreign_depths: foreign_depths
    }
  end

  defp push_depth(depths, name, depth) do
    case depths do
      %{^name => list} -> {Map.put(depths, name, [depth | list]), false}
      _ -> {Map.put(depths, name, [depth]), true}
    end
  end

  defp pop_depth(depths, name) do
    case Map.fetch!(depths, name) do
      [_only] -> Map.delete(depths, name)
      [_top | rest] -> Map.put(depths, name, rest)
    end
  end

  defp pop_to(
         %{stack: [{name, :html, _, _, _, _, _, _, _, _} | rest], depth: depth} = ctx,
         depth
       ) do
    {:html, %{ctx | stack: rest, depth: depth - 1, html_depths: pop_depth(ctx.html_depths, name)}}
  end

  defp pop_to(
         %{stack: [{name, ns, _, _, _, _, _, _, _, _} | rest], depth: depth} = ctx,
         depth
       ) do
    {ns,
     %{ctx | stack: rest, depth: depth - 1, foreign_depths: pop_depth(ctx.foreign_depths, name)}}
  end

  defp pop_to(
         %{stack: [{name, :html, _, _, _, _, _, _, _, _} | rest], depth: depth} = ctx,
         target
       ) do
    pop_to(
      %{ctx | stack: rest, depth: depth - 1, html_depths: pop_depth(ctx.html_depths, name)},
      target
    )
  end

  defp pop_to(
         %{stack: [{name, _ns, _, _, _, _, _, _, _, _} | rest], depth: depth} = ctx,
         target
       ) do
    pop_to(
      %{ctx | stack: rest, depth: depth - 1, foreign_depths: pop_depth(ctx.foreign_depths, name)},
      target
    )
  end

  defp foreign_match_depth(:html, _name, _last_html, _foreign_depths), do: nil

  defp foreign_match_depth(_top_ns, name, last_html, foreign_depths) do
    case foreign_depths do
      %{^name => [depth | _]} when depth > last_html -> depth
      _ -> nil
    end
  end

  defp html_match_depth(name, default_barrier, table_barrier, html_depths) do
    case html_depths do
      %{^name => [match_depth | _]} ->
        barrier = barrier_depth(name, default_barrier, table_barrier, html_depths)
        if barrier > match_depth, do: nil, else: match_depth

      _ ->
        nil
    end
  end

  defp barrier_depth("template", _default_barrier, _table_barrier, _html_depths), do: 0

  defp barrier_depth(name, _default_barrier, table_barrier, _html_depths)
       when name in @table_elements,
       do: table_barrier

  defp barrier_depth("p", default_barrier, _table_barrier, html_depths),
    do: max(default_barrier, latest_depth(html_depths, "button"))

  defp barrier_depth("li", default_barrier, _table_barrier, html_depths) do
    default_barrier
    |> max(latest_depth(html_depths, "ol"))
    |> max(latest_depth(html_depths, "ul"))
  end

  defp barrier_depth(_name, default_barrier, _table_barrier, _html_depths), do: default_barrier

  defp latest_depth(depths, name) do
    case depths do
      %{^name => [depth | _]} -> depth
      _ -> 0
    end
  end

  defp default_barrier?(:html, name), do: name in @html_scope
  defp default_barrier?(:math, name), do: name in @math_text or name == "annotation-xml"
  defp default_barrier?(:svg, name), do: name in @svg_integration

  defp table_barrier?(:html, name), do: name in ~w(html table template)
  defp table_barrier?(:math, name), do: name in @math_text or name == "annotation-xml"
  defp table_barrier?(:svg, name), do: name in @svg_integration

  defp inherited_namespace_ctx(_tag, []), do: :html

  defp inherited_namespace_ctx(tag, [{name, :math, _, _, _, _, _, _, _, _} | _])
       when name in @math_text do
    if tag.name in ~w(mglyph malignmark), do: :math, else: :html
  end

  defp inherited_namespace_ctx(_tag, [{_, _, true, _, _, _, _, _, _, _} | _]), do: :html
  defp inherited_namespace_ctx(_tag, [{_, namespace, _, _, _, _, _, _, _, _} | _]), do: namespace

  defp leave_foreign_ctx(%{stack: [{name, ns, false, _, _, _, _, _, _, _} | rest]} = ctx)
       when ns != :html do
    leave_foreign_ctx(%{
      ctx
      | stack: rest,
        depth: ctx.depth - 1,
        foreign_depths: pop_depth(ctx.foreign_depths, name)
    })
  end

  defp leave_foreign_ctx(ctx), do: ctx

  defp stack_node(tag, namespace, stack) do
    shadow_root? = shadow_root?(tag, namespace, stack)
    template? = tag.name == "template" and namespace == :html and not shadow_root?

    %{
      name: tag.name,
      namespace: namespace,
      html_children?: html_children?(tag, namespace),
      in_template?: template? or in_template?(stack),
      in_shadow_root?: shadow_root? or in_shadow_root?(stack),
      held: held(tag, held(stack))
    }
  end

  defp held(tag, {words, bytes}) do
    {name_words, name_bytes} = HTMLSpans.copied_name(tag)
    {words + @node_words + name_words, bytes + name_bytes}
  end

  defp shadow_root?(tag, :html, stack) do
    tag.name == "template" and shadow_mode?(tag) and not in_template?(stack)
  end

  defp shadow_root?(_tag, _namespace, _stack), do: false

  defp shadow_mode?(tag) do
    tag
    |> Map.get(:attributes, [])
    |> Enum.find_value(fn
      %{name: "shadowrootmode", decoded: value} when is_binary(value) -> value
      _attr -> nil
    end)
    |> case do
      value when is_binary(value) -> ascii_equal?(value, "open") or ascii_equal?(value, "closed")
      _value -> false
    end
  end

  defp closing_context(name, stack) when name in ["br", "p"], do: leave_foreign(stack)
  defp closing_context(_name, stack), do: stack

  defp closing_parent(name, stack) do
    foreign_parent(name, stack) || html_parent(name, stack)
  end

  defp foreign_parent(_name, [%{namespace: :html} | _]), do: nil
  defp foreign_parent(name, [%{name: name} = node | rest]), do: {node, rest}
  defp foreign_parent(name, [_node | rest]), do: foreign_parent(name, rest)
  defp foreign_parent(_name, []), do: nil

  defp html_parent(name, [%{namespace: :html, name: name} = node | rest]), do: {node, rest}

  defp html_parent("template", [_node | rest]), do: html_parent("template", rest)

  defp html_parent(name, [node | rest]) do
    if scope_barrier?(node, name), do: nil, else: html_parent(name, rest)
  end

  defp html_parent(_name, []), do: nil

  defp scope_barrier?(%{namespace: :html, name: name}, target) when target in @table_elements,
    do: name in ~w(html table template)

  defp scope_barrier?(%{namespace: :html, name: name}, target),
    do:
      name in @html_scope or (target == "p" and name == "button") or
        (target == "li" and name in ~w(ol ul))

  defp scope_barrier?(%{namespace: :math, name: name}, _target),
    do: name in @math_text or name == "annotation-xml"

  defp scope_barrier?(%{namespace: :svg, name: name}, _target),
    do: name in @svg_integration

  defp inherited_namespace(_tag, nil), do: :html

  defp inherited_namespace(tag, %{namespace: :math, name: name}) when name in @math_text do
    if tag.name in ~w(mglyph malignmark), do: :math, else: :html
  end

  defp inherited_namespace(_tag, %{html_children?: true}), do: :html
  defp inherited_namespace(_tag, parent), do: parent.namespace

  defp html_children?(%{name: name}, :svg), do: name in @svg_integration

  defp html_children?(%{name: name}, :math) when name in @math_text, do: true

  defp html_children?(%{name: "annotation-xml"} = tag, :math) do
    tag
    |> context_attributes()
    |> Enum.find_value("", fn attr -> if attr.name == "encoding", do: attr.decoded end)
    |> then(&(ascii_equal?(&1, "text/html") or ascii_equal?(&1, "application/xhtml+xml")))
  end

  defp html_children?(_tag, _namespace), do: false

  defp context_attributes(tag),
    do: Map.get(tag, :context_attributes, Map.get(tag, :attributes, []))

  defp ascii_equal?(value, expected) when byte_size(value) == byte_size(expected),
    do: ascii_bytes_equal?(value, expected)

  defp ascii_equal?(_value, _expected), do: false

  defp ascii_bytes_equal?(<<>>, <<>>), do: true

  defp ascii_bytes_equal?(<<byte, rest::binary>>, <<expected, tail::binary>>) do
    lower = if byte in ?A..?Z, do: byte + 32, else: byte
    lower == expected and ascii_bytes_equal?(rest, tail)
  end

  defp leave_foreign([%{namespace: namespace, html_children?: false} | rest])
       when namespace != :html,
       do: leave_foreign(rest)

  defp leave_foreign(stack), do: stack
end

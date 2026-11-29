defmodule Crawler.HTMLSpans.Context do
  @moduledoc false

  alias Crawler.HTMLSpans

  # A node with its name, a part of the source, and its cell.
  @node_words 22
  @html_void ~w(area base br col embed hr img input link meta param source track wbr)
  @svg_integration ~w(foreignobject desc title)
  @math_text ~w(mi mo mn ms mtext)
  @html_scope ~w(applet caption html table td th marquee object select template)
  @table_elements ~w(caption colgroup table tbody td tfoot th thead tr)
  @foreign_breakout ~w(b big blockquote body br center code dd div dl dt em embed h1 h2 h3 h4 h5 h6 head hr i img li listing menu meta nobr ol p pre ruby s small span strong strike sub sup table tt u ul var)

  # Each node holds the answers for itself and its ancestors.
  def in_template?([%{in_template?: in_template?} | _rest]), do: in_template?
  def in_template?([]), do: false

  def in_shadow_root?([%{in_shadow_root?: in_shadow_root?} | _rest]), do: in_shadow_root?
  def in_shadow_root?([]), do: false

  def foreign?([%{namespace: namespace} | _]), do: namespace != :html
  def foreign?([]), do: false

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

  defp svg_entry?(:html, _stack), do: true
  defp svg_entry?(_inherited, [%{namespace: :math, name: "annotation-xml"} | _]), do: true
  defp svg_entry?(_inherited, _stack), do: false

  defp foreign_breakout?(%{name: "font"} = tag) do
    tag
    |> context_attributes()
    |> Enum.any?(&(&1.name in ~w(color face size)))
  end

  defp foreign_breakout?(tag), do: tag.name in @foreign_breakout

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
  def held([%{held: held} | _rest]), do: held
  def held([]), do: {0, 0}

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

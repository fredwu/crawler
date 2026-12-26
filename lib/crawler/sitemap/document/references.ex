defmodule Crawler.Sitemap.Document.References do
  @moduledoc false

  # What an archive needs from a sitemap or feed that is a page: the tags that can carry
  # a reference, the text of their styles and scripts, and the stylesheet instructions,
  # as `Crawler.XMLSpans` gives them for other XML. A document that robots.txt names has
  # no archive, so its state has no references.
  #
  # The scope of an element has its name spaces, the bases around it, and the place of
  # the style or script that keeps its text. An element that declares nothing shares the
  # scope around it.

  alias Crawler.Analysis.Budget
  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans
  alias Crawler.Sitemap.Document.Entities
  alias Crawler.Sitemap.Document.State
  alias Crawler.Sitemap.Document.Tokens
  alias Crawler.XMLSpans

  @xml "http://www.w3.org/XML/1998/namespace"
  @root %{namespaces: %{"xml" => @xml, "" => nil}, base: nil, template?: false, text: nil}
  @texts ["style", "script"]

  # A base or a scope with its cells. A declaration makes a new map of name spaces, which
  # shares the parts of a large one.
  @base_words 12
  @scope_words 48
  @declaration_words 40
  # A piece of a text with its cells, and its place in the map of the texts.
  @text_words 40
  # A segment of a text with its cells, and with those that it becomes in the facts.
  @segment_words 40
  @instruction_words 70

  def new, do: %{tags: [], instructions: [], texts: %{}, bases: 0}
  def root, do: @root

  @doc "The scope of the content of a tag, with the charge that ends with it."
  def open(state, nil, _tag), do: {nil, 0, state}

  def open(state, scope, %{attributes: []} = tag) do
    if local(tag.name) in ["template" | @texts],
      do: read(state, scope, tag),
      else: {if(scope.text, do: %{scope | text: nil}, else: scope), 0, state}
  end

  def open(state, scope, tag), do: read(state, scope, tag)

  defp read(state, scope, tag) do
    attributes = Enum.uniq_by(tag.attributes, & &1.name)
    {namespaces, declared} = declare(attributes, scope.namespaces)
    {uri, name} = expand(tag.name, namespaces, namespaces[""])
    attributes = Enum.map(attributes, &expanded(&1, namespaces))
    {base, state} = base(attributes, scope.base, state)

    tag = %{
      name: HTMLSpans.intern(name),
      namespace: XMLSpans.vocabulary(uri),
      namespace_uri: uri,
      closing?: false,
      self_closing?: tag.self_closing?,
      span: tag.span,
      attributes: attributes,
      xml_base: base,
      in_template?: scope.template?
    }

    {kept?, state} = keep(state, tag)
    text? = kept? and not tag.self_closing? and name in @texts and tag.namespace in [:html, :svg]
    {start, size} = tag.span
    state = if text?, do: put_text(state, start, {start + size, start + size, []}), else: state

    scope = %{
      namespaces: namespaces,
      base: base,
      template?: scope.template? or (name == "template" and tag.namespace == :html),
      text: if(text?, do: start)
    }

    # The values of the declarations and of the base are at most as large as the tag.
    words = @scope_words + if(declared > 0, do: 2 * min(map_size(namespaces), 64), else: 0)
    charge = Budget.heap(words + @declaration_words * declared) + size
    {scope, charge, State.reserve(state, charge)}
  end

  # A declaration that XML does not allow has no effect.
  defp declare(attributes, namespaces) do
    for attribute <- attributes,
        prefix = prefix(attribute.name),
        prefix not in ["xml", "xmlns"],
        reduce: {namespaces, 0} do
      {all, count} ->
        uri = with "" <- Entities.decode(attribute.raw), do: nil

        if Map.get(all, prefix) == uri,
          do: {all, count},
          else: {Map.put(all, prefix, uri), count + 1}
    end
  end

  defp prefix("xmlns"), do: ""
  defp prefix("xmlns:" <> prefix), do: prefix
  defp prefix(_name), do: nil

  # A prefix without a declaration is a name space of its own.
  defp expand(qualified, namespaces, default) do
    case :binary.split(qualified, ":") do
      [local] -> {default, local}
      [prefix, local] -> {Map.get(namespaces, prefix) || prefix, local}
    end
  end

  defp local(qualified), do: qualified |> :binary.split(":") |> List.last()

  defp expanded(attribute, namespaces) do
    {uri, name} =
      if prefix(attribute.name),
        do: {"http://www.w3.org/2000/xmlns/", attribute.name},
        else: expand(attribute.name, namespaces, nil)

    Map.merge(attribute, %{name: name, namespace_uri: uri})
  end

  defp base(attributes, outer, state) do
    case Enum.find(attributes, &base?/1) do
      nil ->
        {outer, state}

      attribute ->
        number = state.references.bases
        value = Entities.decode(attribute.raw)
        state = put_in(state.references.bases, number + 1)
        {{number, value, outer}, State.keep(state, @base_words, byte_size(value))}
    end
  end

  defp base?(attribute), do: attribute.namespace_uri == @xml and attribute.name == "base"

  defp keep(state, tag) do
    with true <- not tag.in_template? and carries?(tag),
         before = state.budget,
         {attributes, state} = Enum.map_reduce(tag.attributes, state, &decode/2),
         tag = %{tag | attributes: attributes},
         {:ok, budget} = Budget.shrink(state.budget, Budget.growth(state.budget, before)),
         state = %{state | budget: budget},
         false <- inert_link?(tag) do
      state = State.keep(state, 0, 0, 1 + length(attributes))

      case XMLSpans.reference_tag_result(tag, state.budget) do
        {:ok, kept, budget} ->
          tags = [kept | state.references.tags]
          {true, %{state | budget: budget, references: %{state.references | tags: tags}}}

        {:error, reason} ->
          State.document_error(reason)
      end
    else
      _not_kept -> {false, state}
    end
  end

  # Outside the vocabularies that reference policy knows, only a style has references.
  defp carries?(%{namespace: :xml} = tag),
    do:
      Enum.any?(tag.attributes, &(base?(&1) or (&1.name == "style" and &1.namespace_uri == nil)))

  defp carries?(tag),
    do: HTMLSpans.reference_tag?(tag.name, tag.attributes) or Enum.any?(tag.attributes, &base?/1)

  # A sitemap can name each page in many languages. Such a link is an entry only.
  defp inert_link?(%{name: "link", namespace: :html} = tag) do
    not Enum.any?(tag.attributes, &(base?(&1) or &1.name == "style")) and
      HTMLReferences.link_choice(HTMLSpans.policy_attributes(tag)) == :skip
  end

  defp inert_link?(_tag), do: false

  # A value without quotes cannot take another value, so it has no place.
  defp decode(attribute, state) do
    {decoded, segments, state} = decode(attribute.raw, attribute.at || 0, :attribute, state)

    {Map.merge(attribute, %{
       value: attribute.raw,
       decoded: decoded,
       segments: segments,
       value_span: if(attribute.at, do: {attribute.at, byte_size(attribute.raw)})
     }), state}
  end

  # A text with a reference that XML does not know keeps it, as an entry does.
  defp decode(raw, at, context, state) do
    case XMLSpans.decode(raw, at, context, state.budget) do
      {:ok, text, segments, budget} ->
        {text, segments, %{state | budget: budget}}

      {:error, :invalid_xml} ->
        {segments, size} =
          Enum.map_reduce(Entities.pieces(raw), 0, fn {piece, from, source}, to ->
            {{to, byte_size(piece), at + from, source}, to + byte_size(piece)}
          end)

        count = length(segments)
        {Entities.decode(raw), segments, State.keep(state, @segment_words * count, size, count)}
    end
  catch
    {:xml_budget_error, reason} -> State.document_error(reason)
  end

  @doc "Keeps a text of the source for the style or script that it is directly in."
  def text(state, %{text: start}, raw, at, kind) when start != nil do
    {content, _finish, pieces} = Map.fetch!(state.references.texts, start)
    context = if kind == :xml_text, do: :text, else: :cdata
    {decoded, segments, state} = decode(raw, at, context, state)

    state
    |> State.keep(@text_words, 0)
    |> put_text(start, {content, at + byte_size(raw), [{decoded, segments, kind} | pieces]})
  end

  def text(state, _scope, _raw, _at, _kind), do: state

  defp put_text(state, start, text), do: put_in(state.references.texts[start], text)

  @doc "Keeps an `xml-stylesheet` instruction, which is `source`."
  def instruction(state, <<"<?xml-stylesheet", space, _::binary>> = source, offset, scope)
      when scope != nil and space in ~c" \t\r\n" do
    held = state.budget.scratch
    state = State.reserve_workspace(state, byte_size(source))
    <<_target::binary-size(16), body::binary>> = String.trim_trailing(source, "?>")

    attributes =
      for attribute <- Tokens.attributes(body, offset + 16, state),
          attribute.at != nil,
          attribute.name == "href" or State.downcase_ascii(attribute.name) == "type" do
        %{
          name: attribute.name,
          decoded: Entities.decode(attribute.raw),
          value_span: {attribute.at, byte_size(attribute.raw)}
        }
      end

    instruction = %{
      target: "xml-stylesheet",
      attributes: attributes,
      span: {offset, byte_size(source)},
      in_template?: scope.template?
    }

    state = update_in(state.references.instructions, &[instruction | &1])
    state |> State.keep(@instruction_words, byte_size(source), 1) |> State.release_to(held)
  end

  def instruction(state, _source, _offset, _scope), do: state

  @doc "The facts that `Crawler.XMLSpans.analyze_result/3` gives for other XML."
  def facts(%{references: references}) do
    contents = Map.new(references.texts, fn {start, text} -> {start, content(text)} end)

    %{
      tags: XMLSpans.with_contents(references.tags, contents, []),
      instructions: Enum.reverse(references.instructions)
    }
  end

  defp content({start, finish, pieces}) do
    {text, segments, _size} =
      pieces
      |> Enum.reverse()
      |> Enum.reduce({[], [], 0}, fn {piece, spans, kind}, {text, segments, size} ->
        spans =
          for {at, length, source_at, source_length} <- spans do
            %{
              span: {source_at, source_length},
              decoded_span: {size + at, length},
              kind: kind
            }
          end

        {[text, piece], [segments | spans], size + byte_size(piece)}
      end)

    {{start, finish - start}, IO.iodata_to_binary(text), List.flatten(segments)}
  end
end

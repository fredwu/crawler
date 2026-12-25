defmodule Crawler.ParseHelpers do
  @moduledoc false

  import ExUnit.Assertions

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.DocumentHeaders
  alias Crawler.Charset.Labels
  alias Crawler.HTMLSpans.Markup
  alias Crawler.ImportMap
  alias Crawler.ImportMap.JSON
  alias Crawler.Parser.CssParser
  alias Crawler.Parser.CssSheets
  alias Crawler.Parser.JsParser
  alias Crawler.Parser.JsParser.Calls
  alias Crawler.Parser.ScriptReferences
  alias Crawler.Parser.SourceMap
  alias Crawler.Parser.SpeculationRules
  alias Crawler.Parser.WebManifest
  alias Crawler.Robots
  alias Crawler.XMLSpans

  def css_scan(body, opts \\ []) do
    {:ok, facts, _budget} = CssParser.Scanner.analyze_result(body, opts, Budget.unlimited())
    facts
  end

  @css_kinds %{resources: :token, bindings: :binding, uses: :use, registrations: :registration}

  def css_list(facts, field),
    do: Enum.to_list(CssParser.Facts.stream(facts[field], @css_kinds[field]))

  @doc "The facts of each stylesheet region of an analysis."
  def css_facts(analysis) do
    for {id, %{kind: :css, facts: facts}} <- analysis.regions, into: %{}, do: {id, facts}
  end

  def css_comment_spans(body), do: spans(css_scan(body).comments)

  defp spans(spans), do: for(<<at::32, size::32 <- spans>>, do: {at, size})

  def css_sheet(analysis, id, base, order) do
    {:ok, sheet, _budget} =
      CssParser.Variables.sheet_result(analysis, id, base, order, Budget.unlimited())

    sheet
  end

  @doc "Resolves `body` as the single stylesheet of its style group, as a parse submits it."
  def resolve_stylesheet(opts, body) do
    opts = Map.new(opts)
    analysis = css_scan(body)

    sheet =
      analysis
      |> css_sheet(:stylesheet, opts[:referrer_url] || opts[:url], 0)
      |> Map.put(
        :imports,
        Enum.filter(css_list(analysis, :resources), &(Map.get(&1, :kind) == :import))
      )

    group = %{
      style_group: opts[:style_group] || opts[:document_url] || opts[:url],
      source_revision: :crypto.hash(:sha256, body),
      sheets: [sheet]
    }

    with {:ok, context} <- CssSheets.resolve_groups(opts, [group]),
         do: {:ok, Map.get(context.css_tokens, :stylesheet, [])}
  end

  def css_identifier(body) do
    {word, rest, _bytes, _budget} = CssParser.Identifier.take(body, Budget.unlimited())
    {word, rest}
  end

  def css_trivia(body, offset) do
    {tail, finish, comments, _budget} =
      CssParser.Value.trivia(body, offset, Budget.unlimited(), <<>>)

    {tail, finish, spans(comments)}
  end

  def document_styles(sheets, limits \\ []) do
    {:ok, context, _budget} =
      CssParser.DocumentStyles.from_sheets_result(sheets, limits, Budget.unlimited())

    context
  end

  def js_scan(source, goal \\ :module) do
    {:ok, scan, _budget} = JsParser.Scanner.scan_result(source, goal, Budget.unlimited())
    scan
  end

  def js_specifier_spans(body, goal \\ :module, scan \\ nil) do
    {:ok, spans, _budget} =
      JsParser.specifier_spans_result(
        body,
        goal,
        scan || js_scan(body, goal),
        Budget.unlimited()
      )

    spans
  end

  def js_spans(body, goal \\ :module) do
    body
    |> js_specifier_spans(goal)
    |> Enum.flat_map(fn {_kind, at, len, spec} ->
      if local_specifier?(spec), do: [{at, len, spec}], else: []
    end)
  end

  def js_specs(body, goal \\ :module) do
    body |> js_spans(goal) |> Enum.map(fn {_at, _len, spec} -> spec end) |> Enum.uniq()
  end

  @doc "Asserts that `./real.js` is the only module that `source` names."
  def assert_specs(source, goal \\ :script) do
    assert js_specs(source, goal) == ["./real.js"], source
    assert [{at, length, "./real.js"}] = js_spans(source, goal)
    assert binary_part(source, at, length) == "./real.js"
    {masked, _strings, _comments} = js_scan(source, goal)
    assert byte_size(masked) == byte_size(source)
  end

  def js_call_spans(source, goal, scan \\ nil) do
    {:ok, spans, _budget} =
      Calls.spans_result(source, goal, scan || js_scan(source, goal), Budget.unlimited())

    spans
  end

  def script_references(source, opts, scan \\ nil) do
    goal = if opts[:javascript_goal] == :script, do: :script, else: :module

    {:ok, refs, _budget} =
      ScriptReferences.reduce(
        source,
        opts,
        scan || js_scan(source, goal),
        Budget.unlimited(),
        [],
        fn ref, refs, budget -> {:ok, [ref | refs], budget} end
      )

    Enum.reverse(refs)
  end

  def source_map_javascript(body, opts, scan \\ nil) do
    goal = if opts[:javascript_goal] == :script, do: :script, else: :module

    {:ok, note, _budget} =
      SourceMap.javascript_result(body, opts, scan || js_scan(body, goal), Budget.unlimited())

    note
  end

  def source_map_css(body, opts, facts \\ nil) do
    {:ok, note, _budget} =
      SourceMap.css_result(body, opts, facts || css_scan(body), Budget.unlimited())

    note
  end

  def source_map_refs(body, opts, kind) do
    note =
      if kind == :css, do: source_map_css(body, opts), else: source_map_javascript(body, opts)

    case note do
      nil ->
        []

      note ->
        {:ok, sources, _budget} =
          SourceMap.reduce_data_source_refs(note, opts, Budget.unlimited(), [], fn ref,
                                                                                   acc,
                                                                                   budget ->
            {:ok, [ref | acc], budget}
          end)

        sources = Enum.reverse(sources)

        {:ok, ref, _budget} = SourceMap.annotation_ref_result(note, body, Budget.unlimited())
        if is_binary(ref.url), do: [ref | sources], else: sources
    end
  end

  def source_map_entries(body, opts) do
    case json_decode_located(body) do
      {:ok, decoded} ->
        {:ok, entries, _budget} =
          SourceMap.reduce_located(decoded, opts, Budget.unlimited(), [], fn entry, acc, budget ->
            {:ok, [entry | acc], budget}
          end)

        Enum.reverse(entries)

      :error ->
        []
    end
  end

  def source_map_header(opts) do
    case SourceMap.header_reference_result(opts, Budget.unlimited()) do
      {:ok, value, _budget} -> value
      {:error, _reason} -> nil
    end
  end

  def speculation_entries(body, opts) do
    case json_decode_located(body) do
      {:ok, decoded} ->
        {:ok, entries, _budget} =
          SpeculationRules.reduce_located(decoded, opts, Budget.unlimited(), [], fn entry,
                                                                                    acc,
                                                                                    budget ->
            {:ok, [entry | acc], budget}
          end)

        Enum.reverse(entries)

      :error ->
        []
    end
  end

  def manifest_entries(body, base) do
    case json_decode_located(body) do
      {:ok, decoded} ->
        {:ok, entries, _budget} =
          WebManifest.reduce_located(
            decoded,
            base,
            Budget.unlimited(),
            [],
            fn entry, acc, budget -> {:ok, [entry | acc], budget} end,
            true
          )

        Enum.reverse(entries)

      :error ->
        []
    end
  end

  def json_decode_located(input) do
    case json_decode_located_result(input) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> :error
    end
  end

  def json_decode_located_result(input) do
    case JSON.decode_located_result(input, Budget.unlimited()) do
      {:ok, decoded, _budget} -> {:ok, decoded}
      {:error, reason, _budget} -> {:error, reason}
    end
  end

  def json_decode(input) do
    case json_decode_located(input) do
      {:ok, decoded} -> {:ok, plain(decoded)}
      :error -> :error
    end
  end

  def import_map(text, base) do
    case json_decode_located(text) do
      {:ok, decoded} -> import_map_from_located(decoded, base)
      :error -> :error
    end
  end

  def import_map_from_located(decoded, base) do
    case ImportMap.from_located_result(decoded, base, Budget.unlimited()) do
      {:ok, map, _budget} -> map
      _error -> :error
    end
  end

  def import_map_merge_source(text, map, base) do
    case import_map(text, base || "") do
      %{imports: _imports, scopes: _scopes} = parsed -> import_map_merge(parsed, map)
      :error -> map
    end
  end

  def import_map_merge(new, old) do
    {:ok, map, _budget} = ImportMap.merge_result(new, old, Budget.unlimited())
    map
  end

  def import_map_resolve(specifier, map, base) do
    case ImportMap.resolve_result(specifier, map, base, Budget.unlimited()) do
      {:ok, url, _budget} -> {:ok, url}
      {:blocked, _budget} -> :blocked
      {:unmapped, _budget} -> :unmapped
    end
  end

  def xml_analyze(body, opts \\ []) do
    case XMLSpans.analyze_result(body, opts, Budget.unlimited()) do
      {:ok, analysis, _budget} -> {:ok, analysis}
      {:error, _reason} = error -> error
    end
  end

  def xml_resolve_bases(tags, base) do
    {:ok, bases, _budget} = XMLSpans.resolve_bases_result(tags, base, Budget.unlimited())
    Enum.map(tags, &Map.put(&1, :effective_base, XMLSpans.effective_base(&1, base, bases)))
  end

  def xml_decode_with_spans(value, offset \\ 0, context \\ :text) do
    case xml_decode_result(value, offset, context, Budget.unlimited()) do
      {:ok, decoded, segments, _budget} -> {:ok, decoded, segments}
      {:error, _reason} -> :error
    end
  end

  def xml_decode_result(value, offset, context, budget) do
    XMLSpans.decode(value, offset, context, budget)
  catch
    {:xml_budget_error, reason} -> {:error, reason}
  end

  def xml_decode(value) do
    case xml_decode_with_spans(value) do
      {:ok, decoded, _segments} -> {:ok, decoded}
      :error -> :error
    end
  end

  def html_base_tags(body) do
    body
    |> Crawler.HTMLSpans.tags()
    |> Enum.filter(fn tag ->
      tag.name == "base" and not tag.closing? and tag.namespace == :html and
        not tag.in_template? and not tag.in_shadow_root? and html_value(tag, "href") != nil
    end)
  end

  @doc "The tags of `body` as the budgeted reader gives them, or its error."
  def html_tags_result(body, opts, budget) do
    collect = fn tag, tags, budget -> {:cont, [tag | tags], budget} end

    with {:ok, tags, budget} <-
           Crawler.HTMLSpans.reduce_tags_result(body, opts, budget, [], collect),
         do: {:ok, Enum.reverse(tags), budget}
  end

  def html_attribute(tag, name), do: Enum.find(tag.attributes, &(&1.name == name))

  def html_value(tag, name) do
    case html_attribute(tag, name) do
      nil -> nil
      attribute -> attribute.decoded
    end
  end

  def markup_next(body, offset, foreign?) do
    {:ok, result, _budget} =
      Markup.next_result(body, offset, foreign?, :discard, Budget.unlimited())

    if result, do: {elem(result, 0), elem(result, 1), elem(result, 2)}
  end

  def header_elements(headers) do
    case DocumentHeaders.elements_result(headers, Budget.unlimited()) do
      {:ok, elements, _budget} -> elements
      {:error, _reason} -> []
    end
  end

  def http_charset(headers) do
    {:ok, label, _budget} = Labels.http_charset_result(headers, Budget.unlimited())
    label
  end

  def header_nofollow?(headers, user_agent) do
    nofollow?([], %{headers: headers, user_agent: user_agent})
  end

  def meta_nofollow?(body, user_agent) do
    nofollow?(Crawler.HTMLSpans.tags(body), %{headers: [], user_agent: user_agent})
  end

  defp nofollow?(tags, opts) do
    case Robots.Directives.nofollow_result(tags, opts, Budget.unlimited()) do
      {:ok, blocked, _budget} -> blocked
      {:error, _reason} -> false
    end
  end

  defp local_specifier?(spec) do
    scheme = String.downcase(spec)

    String.starts_with?(spec, ".") or String.starts_with?(spec, "/") or
      String.starts_with?(scheme, "http://") or String.starts_with?(scheme, "https://")
  end

  defp plain({:str, value, _start, _length}), do: value

  defp plain({:object, pairs}) do
    {:object, Enum.map(pairs, fn {key, value} -> {key, plain(value)} end)}
  end

  defp plain(values) when is_list(values), do: Enum.map(values, &plain/1)
  defp plain(value), do: value
end

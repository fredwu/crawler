defmodule Crawler.Analysis.Interpretation.Document do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Core
  alias Crawler.Analysis.CSS
  alias Crawler.Analysis.Interpretation.Snapshot
  alias Crawler.Analysis.Regions
  alias Crawler.Analysis.SourceRegion
  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans
  alias Crawler.MediaType
  alias Crawler.Robots.Directives
  alias Crawler.URL
  alias Crawler.XMLSpans

  # The bases of the stylesheets live only while one document is interpreted.
  @style_words 16

  def css_groups(analysis, opts, budget) do
    with {:ok, state} <-
           collect_css_groups(analysis.root, opts, analysis, %{groups: [], budget: budget}) do
      {:ok, Enum.reverse(state.groups), state.budget}
    end
  end

  def prepare_document(region, opts, analysis, budget, sheets?) do
    hold = SourceRegion.policy_scratch(region)

    with {:ok, budget} <- Budget.reserve(budget, hold),
         {:ok, prepared, budget} <-
           prepare_document_reserved(region, opts, analysis, budget, sheets?),
         {:ok, budget} <- Budget.release(budget, hold),
         do: {:ok, prepared, budget}
  end

  # Reduces the tags with their children and their base.
  def walk_document(%{region: region, base: base, bases: bases}, analysis, acc, fun)
      when map_size(bases) == 0 do
    Regions.walk(analysis, region, acc, fn tag, children, acc ->
      fun.(tag, children, base, acc)
    end)
  end

  def walk_document(%{region: region} = document, analysis, acc, fun) do
    Regions.walk(analysis, region, acc, fn tag, children, acc ->
      fun.(tag, children, XMLSpans.effective_base(tag, document.base, document.bases), acc)
    end)
  end

  def entry_options(opts, base),
    do: opts |> Map.put(:referrer_url, base) |> Map.put(:document_base, base)

  def srcdoc_options(opts, region) do
    opts
    |> Map.drop([
      :headers,
      :javascript_goal,
      :import_map,
      :worker_base,
      :fetch_kind,
      :credentials,
      :style_group,
      :robots_nofollow,
      :document_base,
      :page_open,
      :json_span,
      :document_styles,
      :document_style_id
    ])
    |> Map.put(:srcdoc, true)
    |> Map.put(:content_type, "text/html")
    |> Map.put(:html_tag, "a")
    |> Map.put(
      :style_group,
      {:srcdoc, opts[:document_url], opts[:document_base], :crypto.hash(:sha256, region.source)}
    )
  end

  def robots_options(region, opts, budget) do
    cond do
      opts[:respect_robots] == false ->
        {:ok, Map.put(opts, :robots_nofollow, false), budget}

      opts[:robots_nofollow] == true ->
        {:ok, Map.put(opts, :robots_nofollow, true), budget}

      true ->
        with {:ok, nofollow, budget} <- nofollow_result(region, opts, budget),
             do: {:ok, Map.put(opts, :robots_nofollow, nofollow), budget}
    end
  end

  def nofollow_result(region, opts, budget) do
    meta =
      if region.kind == :html or MediaType.xhtml?(opts[:content_type]),
        do: region |> SourceRegion.tags("meta") |> Stream.filter(&(&1.namespace == :html)),
        else: []

    Directives.nofollow_result(meta, opts, budget)
  end

  def document_css(sheets, opts, analysis, budget) do
    if HTMLReferences.enabled?(opts, "css") do
      with {:ok, snapshot, budget} <- CSS.snapshot_result(analysis, sheets, opts, budget),
           do: {:ok, Snapshot.with_snapshot(opts, snapshot), budget}
    else
      {:ok, opts, budget}
    end
  end

  def manifest_result(%{name: "link", namespace: :html} = tag, budget) do
    hold = Core.policy_scratch(tag)

    with {:ok, budget} <- Budget.reserve(budget, hold) do
      manifest =
        match?(
          %{fetch_kind: :manifest},
          HTMLReferences.link_choice(HTMLSpans.policy_attributes(tag))
        )

      with {:ok, budget} <- Budget.release(budget, hold), do: {:ok, manifest, budget}
    end
  end

  def manifest_result(_tag, budget), do: {:ok, false, budget}

  defp collect_css_groups(id, opts, analysis, state) do
    region = analysis.regions[id]

    case region.kind do
      kind when kind in [:html, :xml] ->
        collect_document_css_groups(region, opts, analysis, state)

      :css ->
        collect_root_css_group(id, opts, analysis, state)

      _kind ->
        {:ok, state}
    end
  end

  defp collect_document_css_groups(region, opts, analysis, state) do
    with {:ok, prepared, budget} <- prepare_document(region, opts, analysis, state.budget, true),
         {:ok, state} <-
           add_css_group(prepared.sheets, prepared.options, analysis, %{state | budget: budget}),
         {:ok, state} <- collect_nested_css_groups(prepared, analysis, state),
         {:ok, budget} <- Budget.release(state.budget, prepared.scratch) do
      {:ok, %{state | budget: budget}}
    end
  end

  defp collect_root_css_group(id, opts, analysis, state) do
    opts = Snapshot.root_css_options(opts)
    base = opts[:referrer_url] || opts[:url]

    with {:ok, sheets, budget} <-
           CSS.sheets_result(analysis, [{id, 0}], %{id => base}, state.budget),
         do: add_css_group(sheets, opts, analysis, %{state | budget: budget})
  end

  # Only a child with a region of its own can be a document.
  defp collect_nested_css_groups(prepared, analysis, state) do
    Enum.reduce_while(prepared.region.children, {:ok, state}, fn child, {:ok, state} ->
      %{metadata: %{tag: tag}} = analysis.regions[child]
      base = XMLSpans.effective_base(tag, prepared.base, prepared.bases)
      current = entry_options(prepared.options, base)
      collect_child_css_groups(child, current, analysis, state)
    end)
  end

  defp collect_child_css_groups(child, opts, analysis, state) do
    nested = analysis.regions[child]

    if nested.metadata[:name] == "srcdoc" do
      case collect_css_groups(child, srcdoc_options(opts, nested), analysis, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        error -> {:halt, error}
      end
    else
      {:cont, {:ok, state}}
    end
  end

  defp add_css_group([], _opts, _analysis, state), do: {:ok, state}

  defp add_css_group(sheets, opts, analysis, state) do
    with {:ok, budget} <- Budget.charge(state.budget, Budget.cost(:context)) do
      group = %{
        style_group: opts[:style_group],
        source_revision: analysis.revision,
        sheets: sheets
      }

      {:ok, %{state | groups: [group | state.groups], budget: budget}}
    end
  end

  defp prepare_document_reserved(region, opts, analysis, budget, sheets?) do
    base = opts[:referrer_url] || opts[:document_base] || opts[:url] || ""
    location = opts[:document_url] || opts[:referrer_url] || opts[:url]
    scratch = document_scratch(region, analysis)

    with {:ok, budget} <- Budget.reserve(budget, scratch),
         {:ok, base, budget} <- html_document_base(region, opts, base, budget),
         {:ok, bases, budget} <- element_bases(region, base, budget) do
      opts =
        opts
        |> Map.put(:document_base, base)
        |> Map.put(:document_url, location)
        |> Map.put(:referrer_url, base)
        |> Map.put_new(:style_group, location)

      document = %{options: opts, region: region, base: base, bases: bases, scratch: scratch}
      prepare_document_sheets(document, opts, analysis, budget, sheets?)
    end
  end

  defp prepare_document_sheets(document, _opts, _analysis, budget, false),
    do: {:ok, Map.put(document, :sheets, []), budget}

  defp prepare_document_sheets(document, opts, analysis, budget, true) do
    with {:ok, sheets, budget} <-
           CSS.sheets_result(
             analysis,
             Regions.numbered_children(analysis, document.region),
             style_bases(document, analysis),
             budget,
             &Snapshot.css_region_enabled?(&1, opts)
           ) do
      {:ok, Map.put(document, :sheets, sheets), budget}
    end
  end

  defp element_bases(%{kind: :xml} = region, base, budget),
    do: XMLSpans.resolve_bases_result(region.facts.tags, base, budget)

  defp element_bases(_region, _base, budget), do: {:ok, %{}, budget}

  defp style_bases(document, analysis) do
    for id <- document.region.children,
        %{kind: :css, metadata: %{tag: tag}} <- [analysis.regions[id]],
        into: %{},
        do: {id, XMLSpans.effective_base(tag, document.base, document.bases)}
  end

  defp document_scratch(region, analysis) do
    styles = Enum.count(region.children, &(analysis.regions[&1].kind == :css))
    Budget.cost(:context) + Budget.heap(@style_words, styles) + SourceRegion.read_scratch(region)
  end

  defp html_document_base(region, opts, base, budget) do
    tag =
      if region.kind == :html or MediaType.xhtml?(opts[:content_type]) do
        region
        |> SourceRegion.tags("base")
        |> Enum.find_value(&base_href/1)
      end

    case tag do
      {"href", href} -> resolve_base(href, base, budget)
      _none -> {:ok, base, budget}
    end
  end

  defp base_href(tag) do
    not tag.closing? and tag.namespace == :html and
      not tag.in_template? and not tag.in_shadow_root? and
      List.keyfind(HTMLSpans.policy_attributes(tag), "href", 0)
  end

  defp resolve_base(raw, base, budget) do
    case URL.resolve_result(raw, base, budget) do
      {:ok, url, budget} -> settle_resolved_base(raw, url, budget)
      {:skip, budget} -> {:ok, base, budget}
      error -> error
    end
  end

  defp settle_resolved_base(raw, url, budget) do
    hold = 512 * (byte_size(raw) + byte_size(url) + 1)

    with {:ok, budget} <- Budget.reserve(budget, hold) do
      result =
        if String.ends_with?(URI.parse(URL.sanitize(raw)).path || "", "/"),
          do: keep_directory(url),
          else: url

      with {:ok, budget} <-
             Budget.settle(budget, hold, byte_size(result) + Budget.cost(:binary)),
           do: {:ok, result, budget}
    end
  end

  defp keep_directory(url) do
    uri = URI.parse(url)
    path = uri.path || ""
    if String.ends_with?(path, "/"), do: url, else: URI.to_string(%{uri | path: path <> "/"})
  end
end

defmodule Crawler.Parser.Prepared do
  @moduledoc false

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.MediaType
  alias Crawler.Parser.Callbacks

  @enforce_keys [:source, :opts, :occurrences, :groups]
  defstruct [
    :source,
    :analysis,
    :opts,
    :occurrences,
    :collection,
    :css_collection,
    :css_revision,
    :groups,
    :callback_members,
    :source_revision,
    :analysis_revision,
    :context_key
  ]

  def prepare_collection(
        %Analysis{} = analysis,
        opts,
        css_context,
        %{groups: _groups} = css_collection
      ) do
    do_prepare_collection(analysis, source_options(analysis, opts), css_context, css_collection)
  end

  def prepare_collection(%Analysis{}, _opts, _css_context, _css_collection),
    do: {:error, :invalid_budget_continuation}

  def do_prepare_collection(analysis, opts, css_context, css_collection) do
    with :ok <- managed_snapshot(opts, css_context, css_collection),
         {:ok, collection} <-
           occurrence_collection(analysis, Map.merge(opts, css_context), css_collection),
         {:ok, collection} <- retain_css_revision(collection, css_context),
         {:ok, collection} <- retain_control_result(collection, analysis, opts),
         {:ok, groups, members, collection} <- Callbacks.prepare(analysis, opts, collection) do
      {:ok,
       %__MODULE__{
         source: original_source(analysis),
         analysis: analysis,
         analysis_revision: analysis.revision,
         source_revision: opts[:source_revision],
         opts: opts,
         context_key: preparation_key(opts),
         occurrences: collection.occurrences,
         collection: collection,
         css_collection: css_collection,
         css_revision: css_context[:css_revision],
         groups: groups,
         callback_members: members
       }}
    end
  end

  def emit(%__MODULE__{} = prepared, handler) do
    occurrences = if prepared.collection, do: prepared.collection.occurrences, else: []
    Callbacks.emit(prepared.groups, occurrences, prepared.opts, handler)
  end

  def emit_bound(%__MODULE__{collection: nil, groups: []}, _handler, _observer), do: []

  def emit_bound(%__MODULE__{callback_members: members} = prepared, handler, observer)
      when is_map(members) do
    Callbacks.emit_bound(
      prepared.groups,
      prepared.collection.occurrences,
      prepared.opts,
      members,
      handler,
      observer
    )
  end

  def emit_bound(%__MODULE__{}, _handler, _observer), do: {:error, :missing_callback_members}

  def opaque(source, opts, analysis \\ nil) do
    %__MODULE__{
      source: source,
      analysis: analysis,
      opts: opts,
      occurrences: [],
      groups: [],
      source_revision: opts[:source_revision],
      analysis_revision: if(analysis, do: analysis.revision),
      context_key: preparation_key(opts)
    }
  end

  def source_options(nil, opts), do: opts

  def source_options(analysis, opts) do
    kind = analysis.regions[analysis.root].kind

    cond do
      opts[:srcdoc] == true ->
        Map.put(opts, :style_group, {:srcdoc, opts[:url], analysis.revision})

      kind in [:html, :xml] ->
        put_document_group(opts)

      kind == :css ->
        Map.put_new(opts, :style_group, opts[:url] || opts[:referrer_url])

      true ->
        opts
    end
  end

  def preparation_key(opts) do
    {Analysis.context_key(opts),
     Map.take(opts, [
       :assets,
       :respect_robots,
       :user_agent,
       :robots_nofollow,
       :content_type,
       :headers
     ])}
  end

  def original_source(%Analysis{} = analysis), do: analysis.regions[analysis.root].source
  def original_source(source), do: source

  defp retain_css_revision(collection, %{css_revision: revision}) when not is_nil(revision) do
    with {:ok, budget} <- Budget.charge(collection.budget, Budget.cost(:context)),
         do: {:ok, %{collection | budget: budget}}
  end

  defp retain_css_revision(collection, _context), do: {:ok, collection}

  defp retain_control_result(collection, %{mode: :xml}, opts) do
    if MediaType.feed?(opts[:content_type]) or MediaType.xml?(opts[:content_type]) do
      with {:ok, budget} <- Budget.charge(collection.budget, 256),
           do: {:ok, Map.merge(collection, %{budget: budget, control_document: :pending})}
    else
      {:ok, collection}
    end
  end

  defp retain_control_result(collection, _analysis, _opts), do: {:ok, collection}

  defp occurrence_collection(analysis, context, nil),
    do: Analysis.occurrences_result(analysis, context)

  defp occurrence_collection(analysis, context, css_collection),
    do: Analysis.occurrences_result(analysis, context, css_collection)

  defp managed_snapshot(_opts, _context, nil), do: :ok
  defp managed_snapshot(_opts, _context, %{groups: []}), do: :ok

  defp managed_snapshot(_opts, context, _groups) do
    cond do
      not Map.has_key?(context, :css_tokens) -> {:error, :missing_managed_css_snapshot}
      context[:css_revision] == nil -> {:error, :missing_css_revision}
      true -> :ok
    end
  end

  defp put_document_group(opts) do
    case opts[:url] || opts[:referrer_url] do
      url when is_binary(url) and url != "" -> Map.put(opts, :style_group, url)
      _other -> opts
    end
  end
end

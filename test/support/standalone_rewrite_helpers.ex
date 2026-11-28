defmodule Crawler.StandaloneRewriteHelpers do
  @moduledoc false

  alias Crawler.Analysis
  alias Crawler.Parser
  alias Crawler.Parser.Prepared

  def replace_links(body, opts) do
    with {:ok, prepared} <- Parser.prepare_for_parse(body, opts) do
      replace_prepared(prepared, &Analysis.online_fallback/1)
    end
  end

  def bind_prepared(%Prepared{analysis: nil} = prepared, _target_handle), do: {:ok, prepared}

  def bind_prepared(%Prepared{collection: collection} = prepared, target_handle) do
    with {:ok, bound} <- Analysis.bind(collection, target_handle),
         do: {:ok, %{prepared | collection: bound, occurrences: bound.occurrences}}
  end

  def replace_prepared(prepared, resolver, options \\ [])

  def replace_prepared(%Prepared{analysis: nil, source: source}, _resolver, _options),
    do: {:ok, source}

  def replace_prepared(%Prepared{} = prepared, resolver, options),
    do: Analysis.render(prepared.analysis, prepared.collection, resolver, options)

  def replace_bound(source, opts, select_target, outcomes) do
    with {:ok, prepared} <- Parser.prepare_for_parse(source, opts),
         {:ok, bound} <- bind_prepared(prepared, select_target) do
      replace_prepared(bound, fn occurrence ->
        case Map.fetch(outcomes, occurrence.target) do
          {:ok, {:ok, path}} -> {:local, path}
          {:ok, {:error, _reason}} -> Analysis.online_fallback(occurrence)
          :error -> Analysis.online_fallback(occurrence)
        end
      end)
    end
  end
end

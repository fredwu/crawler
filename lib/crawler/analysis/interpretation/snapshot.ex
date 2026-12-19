defmodule Crawler.Analysis.Interpretation.Snapshot do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Limits
  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans

  def with_snapshot(opts, snapshot) do
    opts
    |> Map.put(:css_tokens, snapshot.tokens)
    |> Map.put(:css_references, snapshot.references)
    |> Map.put(:css_revision, snapshot.revision)
  end

  def root_css_options(opts) do
    Map.put_new(opts, :style_group, opts[:document_url] || opts[:referrer_url] || opts[:url])
  end

  def css_region_enabled?(region, opts) do
    (region.parent == nil or HTMLReferences.enabled?(opts, "css")) and
      css_attribute_enabled?(region, opts)
  end

  def snapshot_facts(context, budget) do
    count =
      Enum.reduce([:css_tokens, :css_references], 0, fn key, n ->
        Enum.reduce(Map.get(context, key, %{}), n, fn {_id, items}, n -> n + length(items) end)
      end)

    Budget.count(budget, :facts, count)
  end

  def validate_snapshot(context, analysis) do
    tokens = Map.get(context, :css_tokens, %{})
    references = Map.get(context, :css_references, %{})

    cond do
      not valid_snapshot_maps?(tokens, references, analysis) ->
        {:error, :invalid_css_snapshot}

      map_size(tokens) + map_size(references) > 0 and context[:css_revision] == nil ->
        {:error, :missing_css_revision}

      true ->
        count = Enum.reduce(Map.values(tokens) ++ Map.values(references), 0, &(length(&1) + &2))
        Limits.check(count, analysis.limits.max_facts, :css_tokens)
    end
  end

  defp css_attribute_enabled?(%{metadata: %{name: name, tag: tag}}, opts),
    do: name in HTMLReferences.tag_attributes(tag, HTMLSpans.policy_attributes(tag), opts)

  defp css_attribute_enabled?(_region, _opts), do: true

  defp valid_snapshot_maps?(tokens, references, analysis)
       when is_map(tokens) and is_map(references) do
    Enum.all?(tokens, &valid_token_region?(&1, analysis)) and
      Enum.all?(references, &valid_reference_region?(&1, analysis))
  end

  defp valid_snapshot_maps?(_tokens, _references, _analysis), do: false

  defp valid_token_region?({id, items}, analysis) do
    case analysis.regions[id] do
      %{kind: :css, source: source} ->
        is_list(items) and Enum.all?(items, &valid_token?(&1, byte_size(source)))

      _other ->
        false
    end
  end

  defp valid_reference_region?({id, items}, analysis) do
    match?(%{kind: :css}, analysis.regions[id]) and is_list(items) and
      Enum.all?(items, &valid_picture?(&1, analysis.limits.max_bytes))
  end

  defp valid_picture?(picture, max_bytes) do
    is_map(picture) and is_binary(picture[:base_url]) and
      valid_discovery_token?(picture[:token], max_bytes)
  end

  defp valid_discovery_token?(token, max_value_bytes) when is_map(token) do
    is_binary(token[:value]) and byte_size(token.value) <= max_value_bytes and
      String.valid?(token.value) and
      is_integer(token[:start]) and token.start >= 0 and is_integer(token[:length]) and
      token.length >= 0 and
      Map.get(token, :quote, "") in ["", "'", "\""]
  end

  defp valid_discovery_token?(_token, _max_value_bytes), do: false

  defp valid_token?(token, size) when is_map(token) do
    is_binary(token[:value]) and is_integer(token[:start]) and token.start >= 0 and
      is_integer(token[:length]) and token.length >= 0 and token.start + token.length <= size and
      is_binary(Map.get(token, :base, "")) and
      Map.get(token, :quote, "") in ["", "'", "\""]
  end

  defp valid_token?(_token, _size), do: false
end

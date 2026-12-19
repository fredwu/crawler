defmodule Crawler.Analysis.Interpretation.Emit do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Occurrence
  alias Crawler.URL
  alias Crawler.URL.Percent

  @context_key_map Map.new(
                     ~w(html_tag reference_tag javascript_goal credentials page_open fetch_kind
    document_base document_url import_map worker_base style_group css_revision url referrer_url)a,
                     &{&1, true}
                   )

  # A reference with its own non-HTTP scheme, such as an inline `data:` image,
  # never resolves to a crawlable URL. Find the scheme as URL parsing does:
  # leading C0 controls and spaces are trimmed, and tabs and newlines are
  # dropped. Only the scheme prefix is read, so large values cost no scratch.
  @scheme_limit 32

  # The struct, its identity, its span, its value, and its cells.
  @occurrence_words 47

  # References often have equal contexts. They share one copy of each recent one.
  @recent_contexts 8
  # A context and its key, with their key tuples, and their entry.
  @context_words 60

  def context_key(context) do
    for {key, value} <- context, value != nil and is_map_key(@context_key_map, key), into: %{} do
      {key, value}
    end
  end

  def child_context(opts, role, tag, goal, kind, credentials) do
    context = %{
      html_tag: role,
      reference_tag: tag,
      javascript_goal: goal,
      fetch_kind: kind,
      credentials: credentials
    }

    context =
      if role == "script" or tag == "script",
        do: Map.merge(context, Map.take(opts, [:import_map, :document_base, :document_url])),
        else: context

    if kind == :speculation_rules,
      do:
        Map.put(
          context,
          :document_base,
          opts[:document_base] || opts[:referrer_url] || opts[:url]
        ),
      else: context
  end

  def ref_context(ref) do
    ref
    |> Map.take([
      :html_tag,
      :reference_tag,
      :import_map,
      :document_base,
      :document_url,
      :worker_base,
      :credentials,
      :fetch_kind,
      :page_open
    ])
    |> Map.put(:javascript_goal, ref.goal)
    |> Map.put_new(:credentials, :include)
    |> Map.put_new(:page_open, true)
  end

  def source_map_options(opts, region, state) do
    regions =
      Map.merge(
        Map.new(region.facts.source_map_urls, &{&1, nil}),
        Map.new(region.children, fn id -> {state.analysis.regions[id].metadata.data_url, id} end)
      )

    opts
    |> Map.put(:source_map_notes, region.facts.source_map_notes)
    |> Map.put(:source_map_regions, regions)
  end

  def carry(context, _key, nil), do: context
  def carry(context, key, value), do: Map.put(context, key, value)

  def resolved(value, opts, budget) do
    if foreign_scheme?(value, <<>>) do
      {:skip, budget}
    else
      with {:ok, _hypothetical} <- Budget.count(budget, :occurrences),
           do:
             URL.resolve_result(
               value,
               opts[:referrer_url] || opts[:document_base] || opts[:url],
               budget
             )
    end
  end

  def emit_occurrence(
        region,
        span,
        value,
        url,
        context,
        encoding,
        element,
        opts,
        state,
        extras \\ %{}
      ) do
    words = occurrence_words(url, encoding, extras)

    with {:ok, budget} <- Budget.grow(state.budget, words, 0, occurrences: 1),
         {:ok, fragment, budget} <- fragment_result(value, budget),
         {:ok, shared, state} <- share_context(%{state | budget: budget}, context) do
      occurrence =
        occurrence(
          region,
          span,
          value,
          url,
          shared,
          encoding,
          element,
          opts,
          fragment,
          extras,
          state
        )

      {:ok,
       %{
         state
         | count: state.count + 1,
           occurrences: [occurrence | state.occurrences]
       }}
    end
  end

  def reduce_result({:ok, state}), do: {:cont, {:ok, state}}
  def reduce_result(error), do: {:halt, error}

  def projection_result({:ok, state, budget}), do: {:ok, %{state | budget: budget}}
  def projection_result(error), do: error

  defp foreign_scheme?(<<byte, rest::binary>>, <<>>) when byte <= 0x20,
    do: foreign_scheme?(rest, <<>>)

  defp foreign_scheme?(<<byte, rest::binary>>, scheme) when byte in [?\t, ?\n, ?\r],
    do: foreign_scheme?(rest, scheme)

  defp foreign_scheme?(<<?:, _rest::binary>>, scheme) when scheme != <<>>,
    do: scheme not in ["http", "https"]

  defp foreign_scheme?(<<byte, rest::binary>>, scheme)
       when byte_size(scheme) < @scheme_limit and
              (byte in ?a..?z or byte in ?A..?Z or
                 (scheme != <<>> and (byte in ?0..?9 or byte in [?+, ?-, ?.]))) do
    lower = if byte in ?A..?Z, do: byte + 32, else: byte
    foreign_scheme?(rest, <<scheme::binary, lower>>)
  end

  defp foreign_scheme?(_value, _scheme), do: false

  defp fragment_result(value, budget) do
    case :binary.match(value, "#") do
      :nomatch ->
        {:ok, nil, budget}

      _match ->
        encode_fragment(value, budget)
    end
  end

  defp encode_fragment(value, budget) do
    hold = 512 * (byte_size(value) + 1)

    with {:ok, budget} <- Budget.reserve(budget, hold) do
      [_base, fragment] = :binary.split(URL.sanitize(value), "#")
      fragment = Percent.encode(fragment, :fragment)

      with {:ok, budget} <-
             Budget.settle(budget, hold, Budget.binary_bytes(byte_size(fragment))),
           {:ok, budget} <- Budget.grow(budget, Budget.binary_words(byte_size(fragment))),
           do: {:ok, fragment, budget}
    end
  end

  defp occurrence(
         region,
         span,
         value,
         url,
         {context, context_digest},
         encoding,
         element,
         opts,
         fragment,
         extras,
         state
       ) do
    source_role = if region.kind == :json, do: opts[:fetch_kind], else: region.kind

    %Occurrence{
      id:
        {state.analysis.revision, state.analysis.mode,
         {region.id, span, url, source_role, context_digest}},
      region: region.id,
      source_role: source_role,
      span: span,
      value: value,
      url: url,
      fragment: fragment,
      context: context,
      encoding: encoding,
      element: element,
      namespace: region_namespace(region.metadata),
      source_base: opts[:referrer_url] || opts[:document_base] || opts[:url],
      document_base: opts[:document_base],
      srcdoc: opts[:srcdoc] == true,
      robots_nofollow: opts[:robots_nofollow] == true,
      source_revision: state.analysis.revision,
      source_mode: state.analysis.mode,
      integrity: extras[:integrity],
      metadata: Map.get(extras, :metadata, %{})
    }
  end

  defp region_namespace(%{tag: %{namespace: namespace}}), do: namespace
  defp region_namespace(_metadata), do: nil

  # The resolver charged the bytes of the URL, which pay one word of it.
  defp occurrence_words(url, encoding, extras) do
    @occurrence_words + Budget.binary_words(byte_size(url)) - 1 +
      if(is_tuple(encoding), do: 8, else: 0) +
      extra_metadata_words(extras) +
      integrity_words(extras)
  end

  defp extra_metadata_words(%{metadata: metadata}) when map_size(metadata) > 0, do: 8
  defp extra_metadata_words(_extras), do: 0

  defp integrity_words(%{integrity: nil}), do: 0
  defp integrity_words(%{integrity: list}) when is_list(list), do: 6 * length(list)
  defp integrity_words(%{integrity: _single}), do: 6
  defp integrity_words(_extras), do: 0

  # An identity has the digest of the context key, so a copy of the occurrences
  # does not copy the key for each of them.
  defp context_digest(context),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(context_key(context), [:deterministic]))

  defp share_context(%{contexts: contexts} = state, context) do
    case Enum.find(contexts, fn {recent, _key} -> recent === context end) do
      nil ->
        with {:ok, budget} <- Budget.grow(state.budget, @context_words) do
          shared = {context, context_digest(context)}
          contexts = [shared | Enum.take(contexts, @recent_contexts - 1)]
          {:ok, shared, %{state | contexts: contexts, budget: budget}}
        end

      shared ->
        {:ok, shared, state}
    end
  end
end

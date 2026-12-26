defmodule Crawler.Analysis do
  @moduledoc """
  Immutable source facts shared by discovery and rendering.

  `analyze/2` accepts decoded source bytes. Call `Crawler.Charset.decode/2` at
  the response boundary first. `analyze/3` accepts the explicit continuing
  allocation budget from `Crawler.Charset.decode_result/3`; converted root
  backing remains charged through later phases. Analysis does not acquire crawl
  authority or admit work.
  Interpretation uses a bounded pure document stylesheet context. Managed callers
  supply already-settled `css_tokens`, optional `css_references`, and `css_revision`
  to bypass local graph resolution. `max_total_bytes` bounds additional retained
  analysis values and overlapping scratch; the caller owns the root body backing.

  Managed callers keep `css_groups_result/2` and pass that collection to
  `occurrences_result/3`. Keep the returned occurrence collection through `bind/2`
  and rendering so the same allocation budget spans every phase. List convenience
  APIs remain available; rendering a supplied list charges a conservative structural
  adoption against the lexical budget. Caller options cannot replace this budget.

  Bind the collection with `bind/2`; its resolver returns the admitted target of
  each occurrence. A render resolver receives that occurrence and returns
  `{:local, path}`, `{:online, url}`, `:keep`, or `{:error, reason}`. Local
  results require a bound target handle. Discovery and export must retain the
  same occurrence collection.

  ## Limits

  The limit map has eleven keys. A crawl maps its options to this map; a
  standalone `analyze/2` call takes the keys from its options and otherwise uses
  the standalone defaults. The XML defaults follow the `:crawler` application
  configuration.

  | Analysis key | Crawl option | Crawl default | Standalone default |
  | --- | --- | ---: | ---: |
  | `:max_bytes` | `:max_body` | `10_485_760` | `10_485_760` |
  | `:max_total_bytes` | `:max_analysis_bytes` | `41_943_040` | `41_943_040` |
  | `:max_output_bytes` | `:max_analysis_bytes` | `41_943_040` | `41_943_040` |
  | `:max_regions` | `:max_analysis_regions` | `100_000` | `100_000` |
  | `:max_depth` | `:max_analysis_depth` | `16` | `16` |
  | `:max_facts` | `:max_analysis_facts` | `200_000` | `200_000` |
  | `:max_occurrences` | `:max_analysis_occurrences` | `100_000` | `100_000` |
  | `:max_edits` | `:max_analysis_edits` | `100_000` | `100_000` |
  | `:max_xml_depth` | `:max_xml_depth` | `256` | `256` |
  | `:max_xml_tokens` | `:max_xml_tokens` | `100_000` | `100_000` |
  | `:max_xml_attributes` | `:max_xml_attributes` | `1_024` | `1_024` |

  A limit failure returns `{:error, {:limit, key}}`, for example
  `{:error, {:limit, :analysis_bytes}}`. Invalid UTF-8 returns
  `{:error, :invalid_utf8}`.
  """

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Core
  alias Crawler.Analysis.Interpretation
  alias Crawler.Analysis.Lexical
  alias Crawler.Analysis.Limits
  alias Crawler.Analysis.Occurrence
  alias Crawler.Analysis.Render
  alias Crawler.MediaType

  @enforce_keys [:root, :regions, :revision, :mode, :limits, :stats]
  defstruct [
    :root,
    :regions,
    :revision,
    :mode,
    :limits,
    :stats,
    :budget,
    :lexical_key,
    :allocation,
    places: <<>>,
    source_options: %{}
  ]

  @doc """
  Analyzes decoded UTF-8 `source` bytes into immutable lexical facts.

  Accepts document metadata (`:content_type`, `:headers`, `:fetch_kind`,
  `:javascript_goal`) and optional analysis or XML limit overrides in `opts`.
  Returns `{:ok, analysis}` or `{:error, reason}`.
  """
  def analyze(source, opts \\ [])

  def analyze(source, opts) when is_binary(source) do
    opts = Map.new(opts)

    with {:ok, limits} <- Limits.new(opts),
         do: analyze_source(source, opts, limits, Budget.new(limits), false)
  end

  def analyze(_source, _opts), do: {:error, :invalid_source}

  @doc """
  Analyzes decoded UTF-8 `source` bytes on an existing allocation budget `seed`
  returned by `Crawler.Charset.decode_result/3`.

  Returns `{:ok, analysis}` or `{:error, reason}`.
  """
  def analyze(source, opts, seed) when is_binary(source) do
    opts = Map.new(opts)

    with {:ok, limits} <- Limits.new(opts),
         {:ok, budget} <- Core.validate_budget(Budget.new(limits), seed),
         do: analyze_source(source, opts, limits, budget, false)
  end

  def analyze(_source, _opts, _seed), do: {:error, :invalid_source}

  @doc false
  # Analyzes a page of a crawl, whose options are complete. A sitemap or a feed is read
  # with its own rules and limits, and its facts have the entries in `:document`.
  def analyze_page(source, opts, seed) do
    with {:ok, limits} <- Limits.new(opts),
         {:ok, budget} <- Core.validate_budget(Budget.new(limits), seed),
         do: analyze_source(source, opts, limits, budget, true)
  end

  @doc false
  # The entries of a sitemap or a feed that `analyze_page/3` read, or `nil`.
  def sitemap_document(%__MODULE__{} = analysis) do
    with %{document: document} <- analysis.regions[analysis.root].facts,
         do: document,
         else: (_facts -> nil)
  end

  defp analyze_source(source, opts, limits, seed, page?),
    do: Budget.sweeping(fn -> analyze_reserved(source, opts, limits, seed, page?) end)

  defp analyze_reserved(source, opts, limits, seed, page?) do
    with :ok <- Limits.check(byte_size(source), limits.max_bytes, :source_bytes),
         :ok <- valid_source(source, opts),
         {:ok, root, regions, places, stats, budget} <-
           Lexical.run(source, opts, limits, seed, page?),
         {:ok, revision, budget} <-
           revision(source, lexical_options(regions[root].kind, opts), budget),
         {:ok, key, budget} <- lexical_key_result(opts, budget),
         {:ok, budget} <- Budget.charge(budget, Budget.cost(:context)) do
      {budget, heap} = Budget.finish_work(budget)

      {:ok,
       %__MODULE__{
         root: root,
         regions: regions,
         places: places,
         revision: revision,
         budget: budget,
         mode: regions[root].kind,
         limits: limits,
         stats: stats,
         lexical_key: key,
         allocation: allocation(seed, budget, heap),
         source_options: source_options(opts)
       }}
    end
  end

  @doc false
  # Returns the canonical source-mode key on the continuing allocation budget.
  def lexical_key_result(opts, %Budget{} = budget) do
    opts = Map.new(opts)
    headers = opts[:headers] || []
    type = opts[:content_type]
    hold = 512 + 256 * if(is_binary(type), do: byte_size(type), else: 0)

    with true <- is_list(headers) || {:error, :invalid_headers},
         :ok <- Limits.check(length(headers), budget.caps.facts, :headers),
         {:ok, budget} <- Budget.reserve(budget, hold) do
      kind = Lexical.kind(opts)

      if match?({:javascript, goal} when goal not in [:module, :script], kind) do
        {:error, :invalid_script_goal}
      else
        mode = if kind == :css, do: {:css, :stylesheet}, else: kind
        type = if MediaType.javascript?(type), do: :javascript, else: MediaType.normalize(type)
        bytes = if is_binary(type), do: byte_size(type) + Budget.cost(:binary), else: 0

        with {:ok, budget} <- Budget.charge(budget, Budget.cost(:context) + bytes),
             {:ok, budget} <- adopt(budget, headers),
             {:ok, budget} <- Budget.release(budget, hold),
             do: {:ok, {mode, type, headers}, budget}
      end
    end
  end

  def lexical_key_result(_opts, _budget), do: {:error, :invalid_budget_continuation}

  @doc false
  # Adopts a trusted cached analysis into a consumer's continuing seed.
  #
  # Supply every normalized numeric Analysis and XML reader limit in `opts`. Any
  # stricter limit fails explicitly; the cached computational proof is not rerun.
  # The cache owner must establish the same physical decoded source and own its
  # backing throughout adoption. Its slot/receipt controls one transfer per
  # consumer. This function charges only the recorded lexical allocation, never
  # the caller-owned root body.
  def cached_result(%__MODULE__{} = analysis, opts, seed) do
    opts = Map.new(opts)

    with true <-
           Enum.all?(Map.keys(analysis.limits), &Map.has_key?(opts, &1)) ||
             {:error, :invalid_limits},
         {:ok, limits} <- Limits.new(opts),
         :ok <- cached_limits(analysis.limits, limits),
         {:ok, budget} <- Core.validate_budget(Budget.new(limits), seed),
         :ok <- cached_allocation(analysis),
         {:ok, budget} <-
           Core.validate_budget(
             %{analysis.allocation.seed | limit: budget.limit, caps: budget.caps},
             budget
           ),
         {:ok, key, budget} <- lexical_key_result(opts, budget),
         true <- key == analysis.lexical_key || {:error, :incompatible_source_options},
         {:ok, budget} <-
           Budget.charge(
             budget,
             analysis.allocation.retained + Budget.cost(:context),
             Map.to_list(analysis.allocation.counts)
           ) do
      {:ok,
       %{
         analysis
         | budget: budget,
           limits: limits,
           lexical_key: key,
           source_options: source_options(opts),
           allocation: allocation(seed, budget, analysis.allocation.heap)
       }}
    end
  end

  def cached_result(_analysis, _opts, _seed), do: {:error, :invalid_cached_analysis}

  defp allocation(seed, budget, heap) do
    %{
      seed: seed,
      retained: budget.retained - seed.retained,
      heap: heap,
      counts: Map.new(budget.counts, fn {key, count} -> {key, count - seed.counts[key]} end)
    }
  end

  defp cached_limits(old, current) do
    case Enum.find(old, fn {key, value} -> current[key] < value end) do
      nil -> :ok
      {key, _value} -> {:error, {:limit, {:cached_analysis, key}}}
    end
  end

  defp cached_allocation(%{
         allocation: %{seed: %Budget{} = seed, retained: retained, heap: heap, counts: counts},
         budget: %Budget{} = budget,
         limits: limits,
         lexical_key: key
       })
       when is_integer(retained) and retained >= 0 and is_map(counts) and not is_nil(key) do
    with {:ok, ^limits} <- Limits.new(limits),
         {:ok, _seed} <- Core.validate_budget(Budget.new(limits), seed),
         {:ok, _budget} <- Core.validate_budget(seed, budget) do
      valid =
        retained == budget.retained - seed.retained and is_integer(heap) and heap >= 0 and
          Map.keys(counts) == Map.keys(budget.counts) and
          Enum.all?(counts, fn {key, count} ->
            is_integer(count) and count >= 0 and count == budget.counts[key] - seed.counts[key]
          end)

      if valid, do: :ok, else: {:error, :invalid_cached_analysis}
    else
      _error -> {:error, :invalid_cached_analysis}
    end
  end

  defp cached_allocation(_analysis), do: {:error, :invalid_cached_analysis}

  @doc """
  Returns the interpreted reference occurrences list for `analysis` under
  `context`.

  See `occurrences_result/2` for the budgeted collection API used with `bind/2`
  and `render/4`.
  """
  def occurrences(%__MODULE__{} = analysis, context \\ %{}) do
    with {:ok, collection} <- occurrences_result(analysis, context),
         do: {:ok, collection.occurrences}
  end

  @doc """
  Interprets `analysis` under `context` and returns `{:ok, collection}` with its
  continuing allocation budget, or `{:error, reason}`.
  """
  def occurrences_result(%__MODULE__{} = analysis, context \\ %{}),
    do:
      occurrences_result(analysis, context, %{
        source_revision: analysis.revision,
        budget: analysis.budget
      })

  @doc """
  Interprets `analysis` under `context`, continuing the budget from
  `continuation` (such as the collection returned by `css_groups_result/2`).
  """
  def occurrences_result(%__MODULE__{} = analysis, context, continuation),
    do: Budget.sweeping(fn -> interpret(analysis, context, continuation) end)

  defp interpret(analysis, context, continuation) do
    with {:ok, budget} <- continuation_budget(analysis, continuation),
         {:ok, context} <- context_options(analysis, context),
         {:ok, budget} <- Budget.begin_work(budget, live_heap(analysis, continuation)),
         {:ok, refs, budget} <-
           Interpretation.run(analysis, Map.delete(context, :analysis_budget), budget) do
      {budget, heap} = Budget.finish_work(budget)

      {:ok, %{occurrences: refs, budget: budget, heap: heap, source_revision: analysis.revision}}
    end
  end

  @doc """
  Returns the stylesheet groups discovered in `analysis` under `context`.
  """
  def css_groups(%__MODULE__{} = analysis, context \\ %{}) do
    with {:ok, collection} <- css_groups_result(analysis, context), do: {:ok, collection.groups}
  end

  @doc """
  Extracts stylesheet groups from `analysis` under `context` and returns
  `{:ok, collection}` with its continuing allocation budget for
  `occurrences_result/3`.
  """
  def css_groups_result(%__MODULE__{} = analysis, context \\ %{}) do
    with {:ok, context} <- context_options(analysis, context),
         do: Budget.sweeping(fn -> css_groups_result(analysis, context, analysis.budget) end)
  end

  defp css_groups_result(analysis, context, budget) do
    with {:ok, budget} <- Budget.begin_work(budget, analysis.allocation.heap),
         {:ok, groups, budget} <- Interpretation.css_groups(analysis, context, budget) do
      {budget, heap} = Budget.finish_work(budget)
      {:ok, %{groups: groups, budget: budget, heap: heap, source_revision: analysis.revision}}
    end
  end

  @doc false
  # The words of live heap data that work on a collection begins with.
  def live_heap(_analysis, %{heap: heap}), do: heap
  def live_heap(%__MODULE__{} = analysis, collection), do: Core.live_heap(analysis, collection)

  @doc """
  Binds each occurrence in `collection` to the target handle returned by
  `resolver.(occurrence)`.

  Returns `{:ok, bound_collection}` preserving the continuing allocation budget,
  or `{:error, reason}`.
  """
  def bind(%{occurrences: refs, budget: budget} = collection, resolver)
      when is_function(resolver, 1) do
    resolver = Budget.unswept(resolver)

    Budget.sweeping(fn ->
      with {:ok, budget} <- Budget.begin_work(budget, Map.get(collection, :heap, 0)),
           do: bind(collection, refs, budget, resolver)
    end)
  end

  # The struct with its target, and its cells.
  @bound_words 28

  defp bind(collection, refs, budget, resolver) do
    refs
    |> Enum.reduce_while({:ok, [], budget}, fn ref, {:ok, bound, budget} ->
      with {:ok, budget} <- Budget.grow(budget, @bound_words) do
        {:cont, {:ok, [Occurrence.bind(ref, resolver.(ref)) | bound], budget}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, bound, budget} ->
        {budget, heap} = Budget.finish_work(budget)
        bound = %{collection | occurrences: Enum.reverse(bound), budget: budget}
        {:ok, Map.put(bound, :heap, heap)}

      error ->
        error
    end
  end

  @doc false
  def continuation_budget(%__MODULE__{} = analysis, continuation),
    do: Core.continuation_budget(analysis, continuation)

  def continuation_budget(_analysis, _continuation), do: {:error, :invalid_budget_continuation}

  @doc false
  defdelegate adopt(budget, term), to: Core

  defp revision(source, options, budget) do
    bytes = :erlang.external_size(options)

    with {:ok, budget} <- Budget.reserve(budget, bytes),
         {:ok, budget} <- Budget.charge(budget, Budget.cost(:context) + Budget.cost(:binary) + 32) do
      revision =
        :crypto.hash_init(:sha256)
        |> :crypto.hash_update(<<byte_size(source)::64>>)
        |> :crypto.hash_update(source)
        |> :crypto.hash_update(:erlang.term_to_binary(options))
        |> :crypto.hash_final()

      with {:ok, budget} <- Budget.release(budget, bytes), do: {:ok, revision, budget}
    end
  end

  defp context_options(analysis, context) do
    context = Map.new(context)
    source_options = Map.take(context, Map.keys(analysis.source_options) -- [:javascript_goal])

    if Enum.all?(source_options, fn
         {:fetch_kind, value} when analysis.mode == :json ->
           value in [:manifest, :speculation_rules, :source_map]

         {:content_type, value} ->
           compatible_type?(value, analysis.source_options[:content_type])

         {:headers, value} ->
           (value || []) == analysis.source_options[:headers]

         {key, value} ->
           value == analysis.source_options[key]
       end) do
      {:ok, Map.merge(analysis.source_options, context)}
    else
      {:error, :incompatible_source_options}
    end
  end

  @doc false
  def context_key(context), do: Interpretation.context_key(Map.new(context))

  @doc """
  Renders `analysis` by applying `resolver.(occurrence)` to each occurrence in
  `occurrences`.

  `resolver` returns `{:local, path}`, `{:online, url}`, `:keep`, or
  `{:error, reason}`. Returns `{:ok, rendered}` or `{:error, reason}`.
  """
  def render(analysis, occurrences, resolver, opts \\ []) do
    case render_with_stats(analysis, occurrences, resolver, opts) do
      {:ok, source, _stats} -> {:ok, source}
      error -> error
    end
  end

  @doc """
  Renders `analysis` like `render/4` and returns `{:ok, rendered, stats}` with
  render and budget statistics, or `{:error, reason}`.
  """
  def render_with_stats(%__MODULE__{} = analysis, occurrences, resolver, opts \\ []) do
    resolver = Budget.unswept(resolver)
    Budget.sweeping(fn -> Render.run(analysis, occurrences, resolver, opts) end)
  end

  @doc """
  Default render resolver that rewrites `occurrence` to `{:online, occurrence.url}`.
  """
  def online_fallback(occurrence), do: {:online, occurrence.url}

  defp source_options(opts) do
    %{
      content_type: opts[:content_type],
      headers: opts[:headers] || [],
      fetch_kind: opts[:fetch_kind],
      javascript_goal: opts[:javascript_goal]
    }
  end

  defp lexical_options(:json, opts), do: Map.delete(source_options(opts), :fetch_kind)
  defp lexical_options(_mode, opts), do: source_options(opts)

  defp compatible_type?(left, right) do
    MediaType.normalize(left) == MediaType.normalize(right) or
      (MediaType.javascript?(left) and MediaType.javascript?(right))
  end

  defp valid_source(source, opts) do
    cond do
      not String.valid?(source) -> {:error, :invalid_utf8}
      opts[:headers] != nil and not is_list(opts[:headers]) -> {:error, :invalid_headers}
      true -> :ok
    end
  end
end

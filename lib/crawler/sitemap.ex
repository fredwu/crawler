defmodule Crawler.Sitemap do
  @moduledoc false

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Charset
  alias Crawler.Deadline
  alias Crawler.Execution
  alias Crawler.Fetcher.Requester
  alias Crawler.Fetcher.Retrier
  alias Crawler.Fetcher.Retryable
  alias Crawler.HTMLReferences
  alias Crawler.HTTP.Body
  alias Crawler.Limits
  alias Crawler.MediaType
  alias Crawler.Parser.Prepared
  alias Crawler.QueueHandler
  alias Crawler.Site
  alias Crawler.Sitemap.Document
  alias Crawler.Store
  alias Crawler.URL

  @catalogs [:urlset, :sitemapindex, :rss, :atom, :rdf]

  def follow(opts, origin, rules) when is_map(rules) do
    opts = document_opts(opts)

    rules
    |> Map.get(:sitemaps, [])
    |> Enum.reduce_while(:ok, fn url, :ok ->
      result =
        with :ok <- check_deadline(opts),
             {:ok, absolute} <- URL.resolve(url, origin <> "/") do
          enqueue_control(opts, absolute, 0)
        else
          :skip -> :ok
          error -> error
        end

      continue(result)
    end)
  end

  def follow(_opts, _origin, _rules), do: :ok

  def execute(opts, prepared) do
    opts = document_opts(opts)
    retrier = opts[:retrier] || Retrier

    with :ok <- check_deadline(opts),
         {:ok, response} <-
           Retryable.unwrap(retrier.perform(fn -> request(opts, prepared) end, opts)),
         {:ok, _analysis, available} <-
           Store.reserve_resource_up_to(opts, :analysis, opts.max_analysis_bytes),
         {:ok, body} <- inflate(response.body, opts),
         :ok <- Store.account_control_bytes(account_opts(opts, response), byte_size(body)),
         {:ok, document} <- parse(body, final_url(response, opts.url), opts, available) do
      admit_entries(opts, document.entries)
    else
      {:warn, reason} -> {:error, reason}
      error -> error
    end
  end

  # The document parses within the analysis credit reserved for it. When the
  # Store could not pay the whole `:max_analysis_bytes`, running out of the
  # reserved share is a retained-budget limit, not the analysis limit.
  defp parse(body, url, opts, available) do
    case Document.parse(body, url, %{opts | max_analysis_bytes: available}) do
      {:error, {:limit, :max_analysis_bytes}} when available < opts.max_analysis_bytes ->
        {:error, {:limit, :max_retained_bytes}}

      result ->
        result
    end
  end

  def ingest(opts, body) when is_map(opts) and is_binary(body) do
    opts = opts |> Crawler.Options.assign_defaults() |> document_opts()

    cond do
      not control_type?(opts) -> false
      byte_size(body) > opts.max_body -> {:error, {:limit, :max_body}}
      true -> Execution.run(opts, &ingest_binary(&1, body))
    end
  end

  def ingest(_opts, _body), do: false

  def ingest_prepared(%Prepared{} = prepared, credit) do
    if control_type?(prepared.opts) and match?(%Analysis{mode: :xml}, prepared.analysis) do
      ingest_collection(prepared, credit)
    else
      {:ok, prepared, credit, false}
    end
  end

  defp ingest_collection(%{collection: %{control_document: result}} = prepared, credit)
       when is_boolean(result),
       do: {:ok, prepared, credit, result}

  defp ingest_collection(
         %{collection: %{budget: budget, control_document: :pending}} = prepared,
         %{} = credit
       ) do
    opts = document_opts(prepared.opts)
    available = Budget.available(budget)

    with :ok <- check_deadline(opts),
         {:ok, receipt, capacity} <- Store.reserve_resource_up_to(opts, :analysis, available) do
      try do
        with {:ok, seed} <- Budget.charge(budget, available - capacity),
             {:ok, advanced, result} <- ingest_document(prepared, opts, seed, receipt),
             {:ok, updated} <- Budget.refund(advanced, advanced.retained - seed.retained) do
          collection =
            Map.merge(prepared.collection, %{budget: updated, control_document: result})

          credit = %{credit | unavailable: credit.unavailable + available - capacity}
          {:ok, %{prepared | collection: collection}, credit, result}
        end
      after
        Store.release_resource(receipt)
      end
    end
  end

  defp ingest_collection(_prepared, _credit), do: {:error, :unfunded_control_document}

  defp ingest_document(prepared, opts, seed, receipt) do
    with {:ok, document, collection} <-
           Document.from_analysis(prepared.analysis, %{prepared.collection | budget: seed}, opts),
         :ok <- Store.commit_resource(receipt, collection.budget.retained - seed.retained),
         result = document.kind in @catalogs,
         :ok <- ingest_entries(opts, document, result) do
      {:ok, collection.budget, result}
    end
  end

  defp ingest_binary(opts, input) do
    capacity =
      if match?(<<31, 139, _::binary>>, input),
        do: 2 * opts.max_body + 65_536,
        else: :binary.referenced_byte_size(input) + 128

    with :ok <- check_deadline(opts),
         {:ok, body_receipt, funded} <- reserve_source(opts, input, capacity),
         {:ok, body} <- inflate_funded(input, opts, capacity, funded),
         retained = if(:erts_debug.same(input, body), do: input, else: {input, body}),
         {:ok, bytes} <- Crawler.Store.Retained.bytes(retained, funded),
         :ok <- Store.commit_resource(body_receipt, bytes),
         {:ok, receipt, available} <-
           Store.reserve_resource_up_to(opts, :analysis, opts.max_analysis_bytes),
         {:ok, seed} <-
           Budget.charge(Budget.new(Limits.analysis(opts)), opts.max_analysis_bytes - available),
         {:ok, decoded, budget} <- Charset.decode_result(body, opts, seed),
         {:ok, analysis} <-
           Analysis.analyze(decoded, Map.merge(opts, Limits.analysis(opts)), budget),
         {:ok, document, collection} <-
           Document.from_analysis(
             analysis,
             %{source_revision: analysis.revision, budget: analysis.budget},
             opts
           ),
         :ok <- Store.commit_resource(receipt, collection.budget.retained - seed.retained),
         result = document.kind in @catalogs,
         :ok <-
           ingest_entries(Map.put(opts, :source_entity_bytes, byte_size(body)), document, result) do
      result
    end
  end

  defp ingest_entries(opts, document, true) do
    with :ok <- Store.account_control_document(opts),
         :ok <-
           Store.account_control_bytes(
             opts,
             opts[:source_entity_bytes] || document.stats.decoded_bytes
           ),
         do: admit_entries(opts, document.entries)
  end

  defp ingest_entries(_opts, _document, false), do: :ok

  defp control_type?(opts),
    do: MediaType.feed?(opts[:content_type]) or MediaType.xml?(opts[:content_type])

  defp request(opts, prepared) do
    with :ok <- check_deadline(opts) do
      response =
        if opts[:scheduler_kind] == :sitemap,
          do: Crawler.Fetcher.control_request(opts),
          else: Requester.send(prepared, Map.put(opts, :control_accounting, true))

      case response do
        {:ok, %{status: status, body: body} = response}
        when status in 200..299 and is_binary(body) ->
          {:ok, response}

        {:ok, %{status: status} = response} when status in [408, 429] or status >= 500 ->
          {:error, Retryable.new({:http_status, status}, response)}

        {:ok, %{status: status}} ->
          {:warn, {:http_status, status}}

        {:error, {kind, _detail} = reason}
        when kind in [:limit, :deadline, :encoding, :redirect_rejected] ->
          {:warn, warn_reason(reason)}

        {:error, :stale} ->
          {:warn, :stale}

        {:error, {:transport, error}} ->
          if Retryable.transient?(error),
            do: {:error, Retryable.new(error, error)},
            else: {:error, error}

        error ->
          error
      end
    else
      {:error, reason} -> {:warn, reason}
    end
  end

  defp warn_reason({:encoding, _name}), do: :unsupported_encoding
  defp warn_reason({:redirect_rejected, _url}), do: :redirect_rejected
  defp warn_reason(reason), do: reason

  defp admit_entries(opts, entries) do
    {references, controls} = Enum.split_with(entries, &(&1.role != :control))

    with :ok <- admit_all(references, opts), do: admit_all(controls, opts)
  end

  defp admit_all(entries, opts) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      result = with :ok <- check_deadline(opts), do: admit_entry(opts, entry)
      continue(result)
    end)
  end

  defp admit_entry(opts, %{role: :control, url: url}) do
    enqueue_control(opts, url, (opts[:control_depth] || 0) + 1)
  end

  defp admit_entry(opts, %{role: :page, url: url}) do
    if page_in_scope?(opts, url) do
      opts |> page_opts() |> then(&Crawler.crawl_reference(url, &1)) |> admission_result()
    else
      :ok
    end
  end

  defp admit_entry(opts, %{role: :image, url: url}) do
    if HTMLReferences.enabled?(opts, "images") do
      opts |> image_opts() |> then(&Crawler.crawl_reference(url, &1)) |> admission_result()
    else
      :ok
    end
  end

  defp enqueue_control(opts, url, depth) do
    control_opts =
      opts
      |> shared_opts()
      |> Map.merge(%{
        url: url,
        cookie_site: document_site(opts),
        cookie_navigation: false,
        sitemap_fetch: true,
        count_page: false,
        control_depth: depth
      })

    QueueHandler.enqueue_control(url, control_opts) |> admission_result()
  end

  defp admission_result({:error, _reason} = error), do: error
  defp admission_result({:ok, _opts}), do: :ok
  defp admission_result(:ok), do: :ok

  defp continue(:ok), do: {:cont, :ok}
  defp continue({:error, _reason} = error), do: {:halt, error}

  defp page_in_scope?(opts, url) do
    case opts[:site] do
      site when is_binary(site) -> Site.same_site?(site, url)
      _ -> true
    end
  end

  defp page_opts(opts) do
    opts
    |> shared_opts()
    |> Map.put(:html_tag, "a")
    |> Map.put(:cookie_site, document_site(opts))
  end

  defp image_opts(opts) do
    opts
    |> shared_opts()
    |> Map.put(:html_tag, "img")
    |> Map.put(:reference_tag, "img")
    |> Map.put(:cookie_site, document_site(opts))
  end

  defp document_site(opts), do: opts[:cookie_site] || opts[:url]

  defp shared_opts(opts) do
    opts
    |> Map.drop([
      :alias_candidate,
      :alias_created,
      :alias_url,
      :before_publish,
      :content_type,
      :control_depth,
      :control_sequence,
      :deadline,
      :headers,
      :cookie_navigation,
      :credentials,
      :page_open,
      :reference_tag,
      :referrer_url,
      :robots_fetch,
      :robots_nofollow,
      :count_page,
      :fetch_kind,
      :sitemap_fetch,
      :source_entity_bytes,
      :url
    ])
    |> Map.put(:depth, 1)
    |> Map.put(:force, false)
  end

  defp document_opts(opts) do
    case opts[:deadline] || opts[:crawler_deadline] do
      nil -> opts
      deadline -> Map.put(opts, :deadline, deadline)
    end
  end

  defp check_deadline(opts) do
    case opts[:deadline] do
      nil -> :ok
      deadline -> Deadline.check(deadline)
    end
  end

  defp account_opts(opts, response) do
    case Req.Response.get_private(response, :crawler_control_sequence) do
      sequence when is_integer(sequence) and sequence >= 0 ->
        Map.put(opts, :control_sequence, sequence)

      _ ->
        Map.delete(opts, :control_sequence)
    end
  end

  defp final_url(response, fallback) do
    case Req.Response.get_private(response, :crawler_url) do
      url when is_binary(url) and url != "" -> url
      _ -> fallback
    end
  end

  # A gzip body's inflated size is unknown until it inflates, so its worst case
  # is reserved up to what the Store can pay now. A plain body needs exactly
  # its own bytes.
  defp reserve_source(opts, <<31, 139, _::binary>>, capacity),
    do: Store.reserve_resource_up_to(opts, :source, capacity)

  defp reserve_source(opts, _input, capacity) do
    with {:ok, receipt} <- Store.reserve_resource(opts, :source, capacity),
         do: {:ok, receipt, capacity}
  end

  # A gzip body inflates within the source credit reserved for it. When the
  # Store paid less than the worst case, a body that outgrows that share is a
  # retained-budget limit, not the body limit.
  defp inflate_funded(input, opts, capacity, funded) when funded < capacity do
    max_body = min(opts.max_body, funded - :binary.referenced_byte_size(input) - 65_536)

    case max_body > 0 && inflate(input, %{opts | max_body: max_body}) do
      {:error, {:limit, :max_body}} when byte_size(input) <= opts.max_body ->
        {:error, {:limit, :max_retained_bytes}}

      false ->
        {:error, {:limit, :max_retained_bytes}}

      result ->
        result
    end
  end

  defp inflate_funded(input, opts, _capacity, _funded), do: inflate(input, opts)

  defp inflate(body, opts) when byte_size(body) > opts.max_body,
    do: {:error, {:limit, :max_body}}

  defp inflate(<<31, 139, _rest::binary>> = body, opts) do
    with :ok <- check_deadline(opts), do: Body.gunzip(body, opts.max_body, opts[:deadline])
  end

  defp inflate(body, opts) do
    with :ok <- check_deadline(opts), do: {:ok, body}
  end
end

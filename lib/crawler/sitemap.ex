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
  alias Crawler.Store.Retained
  alias Crawler.URL

  # The body's structure beside its bytes.
  @source_overhead 16_384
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
         {:ok, body, source_receipt} <- inflate_response(response.body, opts) do
      try do
        with :ok <- Store.account_control_bytes(account_opts(opts, response), byte_size(body)),
             {:ok, document, analysis_receipt} <-
               parse(body, final_url(response, opts.url), opts) do
          try do
            admit_entries(opts, document.entries)
          after
            Store.release_resource(analysis_receipt)
          end
        end
      after
        release_optional(source_receipt)
      end
    else
      {:warn, reason} -> {:error, reason}
      error -> error
    end
  end

  # The document parses in a share of the analysis budget that usually suffices,
  # and again in the whole budget when the share was too small.
  defp parse(body, url, opts) do
    whole = opts.max_analysis_bytes
    share = Budget.estimate(whole, byte_size(body))

    case parse_share(body, url, opts, share) do
      {:error, {:limit, :max_analysis_bytes}} when share < whole ->
        parse_share(body, url, opts, whole)

      result ->
        result
    end
  end

  # When the Store could not pay the whole share, running out of what it paid is
  # a retained-budget limit, not the analysis limit. A parsed document keeps its
  # committed share until its entries are admitted.
  defp parse_share(body, url, opts, share) do
    with {:ok, receipt, paid} <- Store.reserve_resource_up_to(opts, :analysis, share) do
      case Document.parse(body, url, %{opts | max_analysis_bytes: paid}) do
        {:ok, document} ->
          case Store.commit_resource(receipt, document.stats.analysis_bytes) do
            :ok ->
              {:ok, document, receipt}

            error ->
              Store.release_resource(receipt)
              error
          end

        error ->
          Store.release_resource(receipt)

          if error == {:error, {:limit, :max_analysis_bytes}} and paid < share,
            do: {:error, {:limit, :max_retained_bytes}},
            else: error
      end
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

    with :ok <- check_deadline(opts),
         {:ok, document, continued, shortfall, receipt} <- read_document(prepared, opts, budget) do
      try do
        result = document.kind in @catalogs

        with :ok <- ingest_entries(opts, document, result),
             {:ok, updated} <-
               Budget.refund(continued, continued.retained - budget.retained - shortfall) do
          collection =
            Map.merge(prepared.collection, %{budget: updated, control_document: result})

          credit = %{credit | unavailable: credit.unavailable + shortfall}
          {:ok, %{prepared | collection: collection}, credit, result}
        end
      after
        Store.release_resource(receipt)
      end
    end
  end

  defp ingest_collection(_prepared, _credit), do: {:error, :unfunded_control_document}

  # Reads the prepared analysis as a control document, in a share of the budget
  # that usually suffices. The receipt holds what the document takes.
  defp read_document(prepared, opts, budget) do
    bytes = byte_size(prepared.source)

    Budget.with_estimate(budget, bytes, fn budget, _attempt, restore ->
      available = Budget.available(budget)

      with {:ok, receipt, capacity} <- Store.reserve_resource_up_to(opts, :analysis, available) do
        with {:ok, seed} <- Budget.charge(budget, available - capacity),
             {:ok, document, collection} <-
               Document.from_analysis(
                 prepared.analysis,
                 %{prepared.collection | budget: seed},
                 opts
               ),
             :ok <- Store.commit_resource(receipt, collection.budget.retained - seed.retained) do
          {:ok, document, restore.(collection.budget), available - capacity, receipt}
        else
          error ->
            Store.release_resource(receipt)
            error
        end
      end
    end)
  end

  defp ingest_binary(opts, input) do
    with :ok <- check_deadline(opts),
         {:ok, body, source_receipt} <- inflate_input(input, opts) do
      try do
        with {:ok, document, analysis_receipt} <- analyze_binary(opts, body) do
          try do
            result = document.kind in @catalogs

            with :ok <-
                   ingest_entries(
                     Map.put(opts, :source_entity_bytes, byte_size(body)),
                     document,
                     result
                   ) do
              result
            end
          after
            Store.release_resource(analysis_receipt)
          end
        end
      after
        release_optional(source_receipt)
      end
    end
  end

  defp analyze_binary(opts, body) do
    limits = Limits.analysis(opts)

    Budget.with_estimate(Budget.new(limits), byte_size(body), fn budget, _attempt, _restore ->
      available = Budget.available(budget)

      with {:ok, receipt, capacity} <- Store.reserve_resource_up_to(opts, :analysis, available) do
        with {:ok, seed} <- Budget.charge(budget, available - capacity),
             {:ok, decoded, budget} <- Charset.decode_result(body, opts, seed),
             {:ok, analysis} <- Analysis.analyze(decoded, Map.merge(opts, limits), budget),
             {:ok, document, collection} <-
               Document.from_analysis(
                 analysis,
                 %{source_revision: analysis.revision, budget: analysis.budget},
                 opts
               ),
             :ok <- Store.commit_resource(receipt, collection.budget.retained - seed.retained) do
          {:ok, document, receipt}
        else
          error ->
            Store.release_resource(receipt)
            error
        end
      end
    end)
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

  # The response receipt pays for a fetched body, so only its inflated copy is
  # funded here.
  defp inflate_response(body, opts), do: inflate(body, opts, 0)

  # A submitted body has no receipt yet, so its copy is funded here too.
  defp inflate_input(input, opts), do: inflate(input, opts, :binary.referenced_byte_size(input))

  defp inflate(body, opts, _unpaid) when byte_size(body) > opts.max_body,
    do: {:error, {:limit, :max_body}}

  defp inflate(<<31, 139, _rest::binary>> = body, opts, unpaid) do
    with {:ok, receipt} <- reserve_source(opts, unpaid) do
      credit = %{input: unpaid, funded: unpaid, fund: &extend_source(opts, receipt, &1)}

      with {:ok, inflated} <- Body.gunzip(body, opts.max_body, opts[:deadline], credit),
           {:ok, bytes} <- Retained.bytes(inflated, opts.max_retained_bytes),
           :ok <- Store.commit_resource(receipt, unpaid + bytes) do
        {:ok, inflated, receipt}
      else
        error ->
          Store.release_resource(receipt)
          error
      end
    end
  end

  defp inflate(body, _opts, 0), do: {:ok, body, nil}

  defp inflate(body, opts, unpaid) do
    with {:ok, receipt} <- reserve_source(opts, unpaid) do
      case Store.commit_resource(receipt, unpaid) do
        :ok ->
          {:ok, body, receipt}

        error ->
          Store.release_resource(receipt)
          error
      end
    end
  end

  defp release_optional(nil), do: :ok
  defp release_optional(receipt), do: Store.release_resource(receipt)

  defp reserve_source(opts, bytes),
    do: Store.reserve_resource(opts, :source, bytes + @source_overhead)

  # Output that the execution or the Store cannot pay for is a retained-budget
  # limit, not the body limit.
  defp extend_source(opts, receipt, capacity) do
    case Store.extend_resource(opts, receipt, capacity) do
      {:error, {:limit, :arena_capacity}} -> {:error, {:limit, :max_retained_bytes}}
      reply -> reply
    end
  end
end

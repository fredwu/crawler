defmodule Crawler.Fetcher do
  @moduledoc """
  Fetches pages and performs crawl fetch-stage tasks on them.
  """

  require Logger

  alias Crawler.Cookies
  alias Crawler.Diagnostics
  alias Crawler.Export.Client
  alias Crawler.Export.Producer
  alias Crawler.Fetcher.HeaderPreparer
  alias Crawler.Fetcher.Pipeline
  alias Crawler.Fetcher.Policer
  alias Crawler.Fetcher.Recorder
  alias Crawler.Fetcher.Requester
  alias Crawler.Fetcher.Retryable
  alias Crawler.Fetcher.StagedSource
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.Parser.CssSheets
  alias Crawler.Robots
  alias Crawler.Store
  alias Crawler.Store.Page
  alias Crawler.URL

  # The body credit that a fetch reserves first; the body grows it as it arrives.
  @initial_body 65_536

  @doc """
  Fetches a URL by:

  - checking the depth, URI scheme, and `:url_filter` policy
  - honouring `robots.txt` when `:respect_robots` is enabled
  - recording the URL and its depth in `Crawler.Store`
  - fetching the URL and recording response headers and aliases
  - retrying transient failures through `:retrier` (`Crawler.Fetcher.Retrier`
    by default), which receives `Crawler.Fetcher.Retryable` evidence

  A direct call acquires one generation when none is supplied and preserves
  the caller's scope, including `nil`. A supplied stale generation is rejected.
  """
  def fetch(%{scheduler_claim: _} = opts),
    do: Crawler.Execution.run(opts, &fetch_owned/1)

  def fetch(opts), do: Crawler.Execution.run_job(opts, &fetch_owned/1, :fetch)

  defp fetch_owned(%{scheduler_claim: _} = opts) do
    with {:ok, opts} <- Policer.admitted(opts),
         :ok <- permit_robots(opts),
         {:ok, opts} <- Recorder.admitted(opts) do
      result = fetch_resumed(opts)
      Process.put(:crawler_fetched, true)
      with :ok <- dispatch_deferred(opts, result), do: result
    end
  end

  # A job that gave way has made the retries that it had made before. What a retrier
  # makes of that it gave way again is not its result.
  defp fetch_resumed(opts) do
    {resumed, opts} = Map.pop(opts, :credit_resumed, %{retries: 0})
    retry = Map.put(opts, :retries_made, resumed.retries)

    retry =
      if is_integer(retry[:retries]),
        do: %{retry | retries: max(retry.retries - resumed.retries, 0)},
        else: retry

    result = Retryable.unwrap(opts.retrier.perform(fn -> fetch_url(opts) end, retry))
    if Crawler.Execution.gave_way?(), do: {:error, :representation_deferred}, else: result
  end

  # The queued depth is the depth before Recorder counts this attempt. A picture
  # deferred from a failed import stays a child of the stylesheet that imported it.
  defp dispatch_deferred(%{discovery_mode: :fetch}, _result), do: :ok
  defp dispatch_deferred(_opts, %Page{}), do: :ok
  defp dispatch_deferred(_opts, {:warn, :stale}), do: :ok
  defp dispatch_deferred(_opts, {:error, :stale}), do: :ok
  defp dispatch_deferred(_opts, {:error, {:already_registered, _}}), do: :ok
  defp dispatch_deferred(_opts, {:error, {kind, _}}) when kind in [:limit, :deadline], do: :ok
  defp dispatch_deferred(_opts, {:error, :representation_deferred}), do: :ok

  defp dispatch_deferred(opts, _result) do
    case CssSheets.settle(opts) do
      urls when is_list(urls) -> Enum.each(urls, &CssSheets.dispatch_picture(&1, opts))
      {:error, _} = error -> error
    end
  end

  defp permit_robots(opts) do
    case Robots.permitted_result(opts) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        msg = "Blocked by robots.txt for #{Diagnostics.url(opts[:url])}"
        Logger.debug(msg)
        {:warn, msg}

      {:error, _} = error ->
        error
    end
  end

  defp fetch_url(opts) do
    with :ok <- Store.note_attempt(opts) do
      result = if stale?(opts), do: {:warn, :stale}, else: request(opts)
      outcome = result |> Retryable.unwrap() |> Crawler.Execution.request_outcome()
      Store.note_request_result(opts, outcome)
      result
    end
  end

  defp stale?(%{generation: generation} = opts) when not is_nil(generation) do
    not Store.current?(opts[:scope], generation, opts[:queue])
  end

  defp stale?(_opts), do: false

  defp request(opts) do
    case make_request(opts) do
      {:ok, %Req.Response{status: status, body: body} = response} when status in [200, 203] ->
        fetch_url_200(body || <<>>, response, opts)

      {:ok, %Req.Response{status: status_code} = response}
      when status_code in [408, 429] or status_code >= 500 ->
        fetch_url_retryable(response, opts)

      {:ok, %Req.Response{status: status_code}} ->
        fetch_url_non_200(status_code, opts)

      {:error, {:encoding, encoding}} ->
        fetch_url_warn("unsupported content-encoding: #{encoding}", opts)

      {:error, {:redirect_rejected, next}} ->
        fetch_url_rejected(next, opts)

      {:error, {:transport, %Req.TransportError{reason: reason} = error}} ->
        failed = fetch_url_failed(transport_reason(reason), opts)

        if Retryable.transient?(error),
          do: {:error, Retryable.new(elem(failed, 1), error)},
          else: failed

      {:error, {:transport, %Req.TooManyRedirectsError{} = exception}} ->
        fetch_url_failed(Exception.message(exception), opts)

      {:error, {:transport, %{__exception__: true} = exception}} ->
        fetch_url_failed(exception.__struct__, opts)

      {:error, _} = error ->
        error
    end
  end

  @doc false
  def control_request(%{scheduler_mode: :interpret} = opts) do
    with {:ok, response} <- make_request(opts) do
      {:ok, %{response | private: Map.delete(response.private, :crawler_control_sequence)}}
    end
  end

  def control_request(opts) do
    with :ok <- Store.note_response(opts, nil), do: make_request(opts)
  end

  defp make_request(%{scheduler_mode: :interpret} = opts) do
    opts = Pipeline.restartable(opts, :start)

    case Store.response_source(opts) do
      {:staged, staged} -> StagedSource.read(opts, staged)
      result -> result
    end
  end

  defp make_request(%{prepared_request: prepared, scheduler_claim: _} = opts) do
    funded = min(opts.max_body, @initial_body)

    opts = Pipeline.restartable(opts, :start)

    with {:ok, receipt} <-
           Store.reserve_resource(opts, :response, funded + 16_384, Process.whereis(Store)) do
      try do
        make_reserved_request(opts, prepared, receipt, funded)
      catch
        kind, reason ->
          Store.release_resources(opts, Pipeline.reservation(receipt))
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end
  end

  defp make_reserved_request(opts, prepared, receipt, funded) do
    result =
      send_request(
        prepared,
        Map.merge(Map.take(opts, [:scope, :generation, :queue, :execution_lease]), %{
          deadline: opts.crawler_deadline,
          credit_restart: opts.credit_restart,
          control_accounting: opts[:scheduler_kind] == :sitemap,
          body_receipt: receipt,
          body_funded: funded
        })
      )

    case result do
      {:ok, %Req.Response{status: status} = response} when status in 200..299 ->
        capacity = Req.Response.get_private(response, :crawler_body_funded, funded) + 16_384

        source = %{
          response
          | private:
              Map.take(response.private, [
                :crawler_url,
                :crawler_reuse,
                :crawler_control_sequence
              ])
        }

        source =
          source
          |> Req.Response.put_private(:crawler_source_revision, make_ref())
          |> Req.Response.put_private(:crawler_response_receipt, receipt)
          |> Crawler.Store.SourceWitness.physical(opts)

        with {:ok, bytes} <- Crawler.Store.Retained.bytes(source, opts.max_body + 16_384),
             {:ok, copy_bytes} <-
               Crawler.Store.Retained.bytes(%{source | body: nil}, opts.max_body + 16_384),
             :ok <- fit_receipt(Pipeline.restartable(opts, :transport), receipt, capacity, bytes),
             :ok <-
               Store.publish_source(
                 opts,
                 receipt,
                 source,
                 {bytes, copy_bytes + min(byte_size(source.body || <<>>), 64)}
               ) do
          {:ok, source}
        else
          error ->
            Store.note_response(opts, nil, Pipeline.reservation(receipt))
            error
        end

      {:status, status, reuse, headers} ->
        with :ok <- Store.note_response(opts, reuse, Pipeline.reservation(receipt)),
             do: {:ok, Req.Response.new(status: status, headers: headers)}

      error ->
        Store.note_response(opts, nil, Pipeline.reservation(receipt))
        error
    end
  end

  # The body funded its own bytes; a response structure beyond the reserved
  # overhead is funded before the Store keeps it.
  defp fit_receipt(_opts, _receipt, capacity, bytes) when bytes <= capacity, do: :ok

  defp fit_receipt(opts, receipt, _capacity, bytes),
    do: Store.extend_resource(opts, receipt, bytes)

  defp send_request(prepared, context) do
    case Requester.send(prepared, context) do
      {:ok, %Req.Response{status: status} = response}
      when status not in [200, 203] and
             not (status in 200..299 and is_map_key(context, :control_accounting) and
                      :erlang.map_get(:control_accounting, context)) ->
        {:status, status, PreparedRequest.reuse_disposition(response),
         Retryable.evidence_headers(response)}

      result ->
        result
    end
  end

  defp fetch_url_200(body, response, opts) do
    opts = HeaderPreparer.prepare(Req.get_headers_list(response), opts)
    opts = Map.put(opts, :source_entity_bytes, byte_size(body))
    source_revision = Req.Response.get_private(response, :crawler_source_revision)
    opts = Map.put(opts, :source_revision, source_revision)

    opts =
      Map.put(opts, :body_resource, Req.Response.get_private(response, :crawler_response_receipt))

    opts = Pipeline.restartable(opts, :response)
    final = final_url(response, opts[:url])

    with {:ok, bound, workspace} <- Pipeline.key_bound(opts),
         {:ok, opts} <- Pipeline.retain_page_metadata(nil, final, opts, [workspace]),
         decoded? = Req.Response.get_private(response, :crawler_source_decoded, false),
         {:ok, body, opts, pipeline} <- Pipeline.decode_page(body, opts, bound, decoded?),
         opts = Map.delete(opts, :credit_restart),
         :ok <- Client.witness_source(opts, body, pipeline.decoder_seed),
         :ok <- note_picture_type(opts),
         {:ok, opts} <- record_referrer_url(final, opts),
         {:ok, _} <- Recorder.maybe_store_page(body, opts),
         {:ok, opts} <- remember_alias(opts.referrer_url, body, opts),
         pipeline = %{pipeline | restart: Pipeline.restart_stored(opts)},
         {:ok, prepared, credit} <- Pipeline.prepare_page(body, opts, pipeline) do
      opts = prepared.opts

      case stage_direct(prepared, credit, opts) do
        :ok ->
          Logger.debug(fn -> "Fetched #{Diagnostics.url(opts[:url])}" end)

          Crawler.Execution.funded_page(%Page{
            url: opts[:url],
            body: body,
            opts: opts,
            source_revision: source_revision,
            target_handle: opts[:target_handle],
            credit: credit,
            analysis: prepared.analysis,
            interpretation: prepared
          })

        {:error, :stale} ->
          {:warn, :stale}

        {:error, _} = error ->
          drop_owned_alias(opts)
          error
      end
    else
      {:error, :stale} -> {:warn, :stale}
      other -> other
    end
  end

  defp fetch_url_retryable(response, opts) do
    msg = "Failed to fetch #{Diagnostics.url(opts[:url])}, status code: #{response.status}"

    Logger.debug(msg)

    {:error, Retryable.new(msg, response)}
  end

  defp fetch_url_non_200(status_code, opts) do
    msg = "Failed to fetch #{Diagnostics.url(opts[:url])}, status code: #{status_code}"

    Logger.debug(msg)

    {:warn, msg}
  end

  defp fetch_url_warn(reason, opts) do
    msg = "Failed to fetch #{Diagnostics.url(opts[:url])}, #{reason}"

    Logger.debug(msg)

    {:warn, msg}
  end

  defp fetch_url_failed(reason, opts) do
    msg = "Failed to fetch #{Diagnostics.url(opts[:url])}, reason: #{format_reason(reason)}"

    Logger.debug(msg)

    {:error, msg}
  end

  defp fetch_url_rejected(next, opts) do
    msg = "Redirect rejected for #{Diagnostics.url(opts[:url])} to #{Diagnostics.url(next)}"

    Logger.debug(msg)

    {:warn, msg}
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  defp transport_reason(reason) when is_atom(reason), do: reason
  defp transport_reason(_reason), do: :transport_error

  defp record_referrer_url(final, opts) do
    opts =
      opts
      |> Map.put(:referrer_url, final)
      |> land_worker_entry(final)
      |> Cookies.assign_landed_site(final)

    {:ok, opts}
  end

  # The worker entry is the response that was loaded, after a redirect.
  defp land_worker_entry(%{worker_base: base, url: url} = opts, final)
       when is_binary(base) and base == url and is_binary(final) do
    %{opts | worker_base: final}
  end

  defp land_worker_entry(opts, _final), do: opts

  defp remember_alias(final, body, %{url: url} = opts) when final != url do
    case Store.register_alias({final, opts[:scope]}, opts[:generation], opts[:queue]) do
      {:ok, :skip} ->
        with {:ok, ref} <- Store.retain_alias({final, opts[:scope]}, body, opts) do
          {:ok, if(ref, do: Map.put(opts, :alias_candidate, ref), else: opts)}
        end

      {:ok, status} ->
        opts = Map.merge(opts, %{alias_url: final, alias_created: status == :created})
        store_alias(body, opts)

      {:error, _} = error ->
        error
    end
  end

  defp remember_alias(_final, _body, opts), do: {:ok, opts}

  # Record the type before the body is stored. A document link can then stop
  # waiting as soon as a picture is known not to be SVG.
  defp note_picture_type(%{html_tag: tag} = opts) when is_binary(tag) and tag != "a" do
    case opts[:content_type] do
      type when is_binary(type) ->
        Store.note_picture_type({opts[:url], opts[:scope]}, type, opts[:generation], opts[:queue])

      _ ->
        :ok
    end
  end

  defp note_picture_type(_opts), do: :ok

  defp store_alias(body, opts) do
    case Recorder.maybe_store_page(body, %{opts | url: opts[:alias_url]}) do
      {:ok, _} ->
        {:ok, opts}

      {:error, _} = error ->
        drop_owned_alias(opts)
        error
    end
  end

  defp drop_owned_alias(%{alias_candidate: ref}), do: Store.discard_retained_alias(ref)

  defp drop_owned_alias(%{alias_url: url, alias_created: created?} = opts)
       when is_binary(url) do
    Store.rollback_alias({url, opts[:scope]}, opts[:generation], opts[:queue], created?)
  end

  defp drop_owned_alias(_opts), do: :ok

  defp final_url(response, fallback) do
    case Req.Response.get_private(response, :crawler_url) do
      url when is_binary(url) and url != "" -> URL.normalize(url)
      _ -> fallback
    end
  end

  defp stage_direct(prepared, credit, %{discovery_mode: :fetch, save_to: root})
       when is_binary(root),
       do: Producer.direct(prepared, credit)

  defp stage_direct(_prepared, _credit, _opts), do: :ok
end

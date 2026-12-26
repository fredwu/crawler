defmodule Crawler.HTTP do
  import Kernel, except: [send: 2]

  @moduledoc """
  Project-owned HTTP boundary used by `Crawler.Fetcher`.

  The effective initial request is prepared once. Redirects keep its transport
  settings and rebuild only hop credentials and cookies. Caller headers,
  authentication, parameters, bodies, and the caller `Cookie` header stay only
  while the scheme, host, and effective port match the credential origin.
  Leaving that origin permanently removes caller credentials for the chain,
  including on an HTTPS downgrade, and is refused with a caller body.

  Req's built-in retry step is removed from every prepared request. Retries
  belong to the fetch layer (`:retries` and `:retrier`).

  HTTP operations return `{:ok, response}` or `{:error, reason}`, where
  `reason` is one of:

    * `:stale` - the execution authority was revoked
    * `{:deadline, kind}` - an attempt or run deadline passed
    * `{:limit, key}` - a body, decoding, or accounting limit was reached
    * `{:encoding, name}` - the content-coding is not supported or is corrupt
    * `{:redirect_rejected, url}` - a redirect target was refused
    * `{:request_preparation, reason}` - an option or a step made a request that is not sent
    * `{:ssrf_blocked, target}` - a host or resolved address was blocked by the network policy
    * `{:unpinned_transport, kind}` - an unpinned transport option was rejected
    * `{:transport, exception}` - the adapter or a request step failed. A
      `Req.TransportError` has the reason `:nxdomain` for a name that does not exist,
      `:dns_failure` or `:dns_timeout` for a failed lookup, and `:pool_exhausted`,
      `:pool_timeout`, or `:pool_not_available` when there is no connection to use
    * `{:rejected, reason}` - crawl state refused the response
  """

  alias Crawler.HTTP.BodyLimitExceeded
  alias Crawler.HTTP.BodyTooLarge
  alias Crawler.HTTP.Cleanup
  alias Crawler.HTTP.Control
  alias Crawler.HTTP.CookieTrace
  alias Crawler.HTTP.DeadlineExceeded
  alias Crawler.HTTP.Execution
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.Prepare
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.HTTP.Transport
  alias Crawler.HTTP.UnsupportedEncoding

  @options [
    :crawler_scope,
    :crawler_max_body,
    :crawler_user_cookie,
    :crawler_generation,
    :crawler_queue,
    :crawler_execution_lease,
    :crawler_cookie_site,
    :crawler_cookie_navigation,
    :crawler_cookie_credentials,
    :crawler_deadline,
    :crawler_allow_private_hosts,
    :crawler_allow_unpinned_transport,
    :crawler_dns_resolver,
    :crawler_connect_timeout
  ]

  @doc false
  def options, do: @options

  @doc false
  def prepare(request, credential_site, %PreparedRequest.Context{} = context),
    do: Prepare.run(request, credential_site, context)

  @doc false
  def resolve_url(url), do: Prepare.resolve_url(url)

  @doc false
  def send(%PreparedRequest{} = prepared, execution_context) do
    {result, _transported?} = send_traced(prepared, execution_context)
    result
  end

  @doc false
  # `{result, transported?}`. `transported?` is true for a failure that the last
  # hop's adapter returned, or that its redirect response caused. A failure that
  # a request or response step made says nothing about the origin.
  def send_traced(%PreparedRequest{} = prepared, execution_context) do
    cleanup = {__MODULE__, make_ref()}
    context = prepared.context

    {request, live} = Execution.bind(prepared.request, Map.new(execution_context), context.port)

    request =
      request
      |> Req.Request.put_private(:crawler_allow_redirect, context.allow_redirect)
      |> Req.Request.put_private(:crawler_execution_context, live)
      |> Req.Request.put_private(:crawler_cleanup, cleanup)
      |> Req.Request.put_private(:crawler_cookie_limits, context.cookie_limits)
      |> CookieTrace.start(context.cookie_proof, context.opaque?)

    try do
      case Execution.check(request) do
        :ok ->
          {request, outcome} = result = Req.Request.run_request(request)
          {finish(result), Transport.made?(request, outcome)}

        {:error, reason} ->
          {{:error, reason}, false}
      end
    after
      try do
        Cleanup.release(cleanup)
      after
        Control.abandon(cleanup)
      end
    end
  end

  defp finish({request, %Req.Response{} = response}) do
    with :ok <- Execution.check(request),
         {:ok, request} <- CookieTrace.validate(request),
         :ok <- Execution.check(request) do
      {:ok,
       Req.Response.put_private(response, :crawler_reuse, CookieTrace.reuse_disposition(request))}
    end
  end

  defp finish({request, outcome}) do
    with :ok <- Execution.check(request), do: {:error, reason(outcome)}
  end

  defp reason(%Failure{reason: reason}), do: reason
  defp reason(%DeadlineExceeded{kind: kind}), do: {:deadline, kind}
  defp reason(%BodyLimitExceeded{key: key}), do: {:limit, key}
  defp reason(%BodyTooLarge{}), do: {:limit, :max_body}
  defp reason(%UnsupportedEncoding{encoding: encoding}), do: {:encoding, encoding}
  defp reason(error), do: {:transport, error}
end

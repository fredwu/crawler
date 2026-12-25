defmodule Crawler.DirectRequest do
  @moduledoc false

  # Drives the HTTP boundary outside a crawl.

  alias Crawler.Cookies
  alias Crawler.Fetcher.Requester
  alias Crawler.HTTP
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.Limits

  @execution_fields [:scope, :generation, :queue, :execution_lease, :deadline, :crawler_deadline]

  @doc "Prepares and sends the request of crawl options."
  def make(opts) do
    with {:ok, prepared} <- Requester.prepare(opts),
         do: Requester.send(prepared, opts |> Map.new() |> Map.take(@execution_fields))
  end

  @doc "Sends a request of raw Req options."
  def get(url, headers, options, allow_redirect \\ fn _url -> true end) do
    case prepare(url, headers, options, allow_redirect) do
      {:ok, prepared} ->
        Requester.send(prepared)

      {:error, {:request_preparation, :unsupported_follow_redirects}} ->
        raise ArgumentError, ":follow_redirects is not supported; use :redirect instead"

      error ->
        error
    end
  end

  defp prepare(url, headers, options, allow_redirect) do
    {effective_url, options} = Keyword.pop(options, :url, url)
    {cookie_options, options} = Keyword.split(options, Map.keys(Cookies.limits()))

    cookie_limits =
      cookie_options
      |> Map.new()
      |> Limits.cookies()
      |> Limits.validate!(Cookies.limits())
      |> Limits.cookies()

    with {:ok, target} <- HTTP.resolve_url(effective_url) do
      {headers_options, options} = Keyword.pop(options, :headers, [])
      {crawler_options, options} = Keyword.split(options, HTTP.options())
      {plugins, options} = Keyword.split(options, [:plugins])

      request =
        Req.new(plugins)
        |> Req.Request.register_options(HTTP.options())
        |> Req.merge(headers: headers)
        |> Req.merge(options)
        |> Req.merge(headers: headers_options)
        |> Map.put(:url, URI.parse(target))
        |> Req.Request.merge_options(crawler_options)

      context = %PreparedRequest.Context{
        allow_redirect: fn url, _execution_context -> allow_redirect.(url) end,
        policy: {:direct, allow_redirect},
        cookie_partition: crawler_options[:crawler_scope],
        cookie_limits: cookie_limits,
        opaque?: true,
        port: Crawler.Fetcher.HTTPPort
      }

      HTTP.prepare(request, crawler_options[:crawler_cookie_site] || url, context)
    end
  rescue
    _exception -> {:error, {:request_preparation, :invalid_options}}
  end
end

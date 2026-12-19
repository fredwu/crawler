defmodule Crawler.Fetcher.Requester do
  import Kernel, except: [send: 2]

  @moduledoc """
  Makes HTTP requests.
  """

  alias Crawler.Cookies
  alias Crawler.Execution
  alias Crawler.Fetcher.HTTPPort
  alias Crawler.Fetcher.UrlFilter
  alias Crawler.HTTP
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.Limits
  alias Crawler.Robots
  alias Crawler.Site

  @fetch_opts [
    redirect: true,
    max_redirects: 5,
    decode_body: false
  ]
  @execution_fields [:scope, :generation, :queue, :execution_lease, :deadline, :crawler_deadline]

  @doc """
  Makes HTTP requests via `Crawler.HTTP`.

  Header names are case-insensitive. Default headers are overridden by
  modifier headers, modifier options, and `:req_options` headers, in that order.
  Use `:redirect` to control redirects; `:follow_redirects` is not supported.
  Caller `Authorization`, other custom headers, and the caller `Cookie` stay
  only while the scheme, host, and effective port match the seed origin. The
  caller `Cookie` also needs a credential mode that allows the request. Another
  origin receives the safe headers and its own jar cookies. Jar cookies use the
  page that caused the request. A redirect keeps that page and applies the same
  credential mode on every hop. Req retry options are ignored; use `:retries`
  and `:retrier`.

  ## Examples

      iex> adapter = fn request ->
      iex>   {request, Req.Response.new(status: 200, body: "ok")}
      iex> end
      iex> {:ok, response} = Requester.make(
      iex>   url: "http://example.com",
      iex>   user_agent: "Crawler",
      iex>   timeout: 100,
      iex>   modifier: Crawler.Fetcher.Modifier,
      iex>   req_options: [adapter: adapter]
      iex> )
      iex> response.status
      200
  """
  def make(opts) do
    case prepare(opts) do
      {:ok, prepared} -> send(prepared, opts |> Map.new() |> Map.take(@execution_fields))
      {:error, {:request_preparation, :unsupported_follow_redirects}} -> unsupported_redirect!()
      error -> error
    end
  end

  @doc false
  def prepare(opts) do
    opts = Map.new(opts)
    cookie_limits = cookie_limits(opts)
    opts = Map.merge(opts, cookie_limits)
    modifier = opts[:modifier] || Crawler.Fetcher.Modifier
    modifier_opts = modifier.opts(opts)

    url =
      Keyword.get(opts[:req_options] || [], :url, Keyword.get(modifier_opts, :url, opts[:url]))

    with {:ok, url} <- HTTP.resolve_url(url) do
      uri = URI.parse(url)
      plugins = Keyword.take(Keyword.merge(modifier_opts, opts[:req_options] || []), [:plugins])

      # Req makes Basic credentials of the userinfo of a URL that it merges, also of
      # one that its default options have. The page's own replaces that URL.
      request =
        Req.new([url: %{uri | userinfo: nil}] ++ plugins)
        |> Req.Request.register_options(HTTP.options())
        |> Req.merge(@fetch_opts)
        |> Req.merge(timeout_opts(opts[:timeout]))
        |> Req.merge(headers: user_agent(opts))
        |> Req.merge(headers: modifier.headers(opts))
        |> Req.merge(Keyword.drop(modifier_opts, [:plugins, :url]))
        |> Req.merge(Keyword.drop(opts[:req_options] || [], [:plugins, :url]))
        |> Map.put(:url, uri)
        |> Req.Request.merge_options(
          crawler_scope: opts[:scope],
          crawler_max_body: opts[:max_body],
          crawler_generation: opts[:generation],
          crawler_queue: opts[:queue],
          crawler_execution_lease: opts[:execution_lease],
          crawler_cookie_site: opts[:cookie_site] || opts[:url],
          crawler_cookie_navigation: Cookies.request_navigation?(opts),
          crawler_cookie_credentials: Cookies.credential_mode(opts),
          crawler_deadline: opts[:deadline] || opts[:crawler_deadline],
          crawler_allow_private_hosts:
            Map.get(
              opts,
              :allow_private_hosts,
              Application.get_env(:crawler, :allow_private_hosts, false)
            ),
          crawler_allow_unpinned_transport:
            Map.get(
              opts,
              :allow_unpinned_transport,
              Application.get_env(:crawler, :allow_unpinned_transport, false)
            ),
          crawler_dns_resolver: opts[:dns_resolver]
        )

      HTTP.prepare(request, opts[:site] || opts[:url], context(opts, cookie_limits))
    end
  rescue
    _exception -> {:error, {:request_preparation, :invalid_options}}
  end

  defp context(opts, cookie_limits) do
    %PreparedRequest.Context{
      allow_redirect: redirect_rule(opts),
      policy: policy(opts),
      cookie_partition: opts[:scope],
      cookie_limits: cookie_limits,
      opaque?: (opts[:url_filter] || UrlFilter) != UrlFilter,
      port: HTTPPort
    }
  end

  @doc """
  Sends a prepared request.

  The send carries the execution lease from `execution_context`, else the
  caller's current lease, else the lease frozen at preparation. Store calls
  made during the send, including redirect robots checks, use that lease.
  """
  def send(%PreparedRequest{} = prepared, execution_context \\ %{}),
    do: with_lease(prepared, execution_context, &HTTP.send/2)

  @doc false
  # Like `send/2`, with whether the adapter made the failure, as the HTTP boundary
  # tells it.
  def send_traced(%PreparedRequest{} = prepared, execution_context),
    do: with_lease(prepared, execution_context, &HTTP.send_traced/2)

  defp with_lease(prepared, execution_context, send) do
    context = Map.new(execution_context)

    lease =
      Map.get(
        context,
        :execution_lease,
        Execution.current_lease() || prepared.request.options[:crawler_execution_lease]
      )

    Execution.with_lease(lease, fn ->
      send.(prepared, Map.put(context, :execution_lease, lease))
    end)
  end

  defp redirect_rule(opts) do
    fn url, execution_context ->
      allow_redirect?(url, Map.merge(opts, Map.take(execution_context, @execution_fields)))
    end
  end

  @doc false
  # A function keeps all that it captures. A request that waits keeps the options of
  # its redirect rule instead, so that its job can keep only what differs.
  def detach(%PreparedRequest{context: %{allow_redirect: rule} = context} = prepared)
      when is_function(rule, 2) do
    case {Function.info(rule, :module), Function.info(rule, :env)} do
      {{:module, __MODULE__}, {:env, [%{} = opts]}} ->
        %{prepared | context: %{context | allow_redirect: opts}}

      _ ->
        prepared
    end
  end

  def detach(prepared), do: prepared

  @doc false
  # Gives a detached request its redirect rule back.
  def attach(%PreparedRequest{context: %{allow_redirect: %{} = opts} = context} = prepared),
    do: %{prepared | context: %{context | allow_redirect: redirect_rule(opts)}}

  def attach(prepared), do: prepared

  @spec unsupported_redirect!() :: no_return()
  defp unsupported_redirect! do
    raise ArgumentError, ":follow_redirects is not supported; use :redirect instead"
  end

  defp user_agent(%{user_agent: agent}) when is_binary(agent), do: [{"user-agent", agent}]
  defp user_agent(_opts), do: []

  defp policy(opts) do
    filter = opts[:url_filter] || UrlFilter

    {
      filter,
      Site.origin(opts[:site]),
      opts[:reference_tag] in [nil, "a", "area", "meta"],
      opts[:respect_robots] == true,
      opts[:robots_fetch] == true,
      opts[:sitemap_fetch] == true,
      opts[:user_agent],
      Map.get(
        opts,
        :allow_private_hosts,
        Application.get_env(:crawler, :allow_private_hosts, false)
      ),
      Map.get(
        opts,
        :allow_unpinned_transport,
        Application.get_env(:crawler, :allow_unpinned_transport, false)
      ),
      if(filter != UrlFilter, do: make_ref())
    }
  end

  defp cookie_limits(opts) do
    opts
    |> Limits.cookies()
    |> Limits.validate!(Cookies.limits())
    |> Limits.cookies()
  end

  defp timeout_opts(timeout) when is_integer(timeout) or timeout == :infinity do
    [receive_timeout: timeout]
  end

  defp timeout_opts(_timeout), do: []

  # The next URL is part of this fetch. robots.txt itself may redirect to
  # another host's rules file. Every other hop has to be allowed for the
  # destination, including a sitemap file. Callers that never set
  # `:respect_robots` keep the previous URL-filter check.
  defp allow_redirect?(url, opts) do
    opts = opts |> Enum.into(%{}) |> Map.put(:url, url)

    cond do
      opts[:robots_fetch] == true ->
        Site.http_url?(url)

      opts[:sitemap_fetch] == true ->
        Site.http_url?(url) and robots_redirect(opts)

      true ->
        filter = opts[:url_filter] || UrlFilter
        match?({:ok, true}, filter.filter(url, opts)) and robots_redirect(opts)
    end
  end

  defp robots_redirect(%{respect_robots: true} = opts) do
    case Robots.permitted_result(opts) do
      {:ok, allowed?} -> allowed?
      {:error, {kind, _}} = error when kind in [:limit, :deadline] -> error
      {:error, :stale} = error -> error
      _ -> false
    end
  end

  defp robots_redirect(_opts), do: true
end

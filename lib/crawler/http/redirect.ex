defmodule Crawler.HTTP.Redirect do
  @moduledoc false

  # Redirect review and the caller-credential policy for each hop.

  alias Crawler.Diagnostics
  alias Crawler.HTTP.CookieTrace
  alias Crawler.HTTP.Execution
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.NetworkPolicy
  alias Crawler.HTTP.Transport
  alias Crawler.Site
  alias Crawler.URL

  require Logger

  @safe_headers ["user-agent", "accept", "accept-language", "accept-encoding"]
  @statuses [301, 302, 303, 307, 308]

  @doc "Keeps caller credentials only while the request stays on the credential origin."
  def credentials(request, credential_site, url) do
    if Site.same_origin?(credential_site, url), do: request, else: drop_credentials(request)
  end

  @doc "Response step before Req's redirect step: reviews the next hop."
  def guard({request, %Req.Response{status: status} = response} = result)
      when status in @statuses do
    if request.options[:redirect] != false and hops_remaining?(request) do
      case first_location(response) do
        nil -> {request, Req.Response.delete_header(response, "location")}
        location -> review(request, response, location)
      end
    else
      result
    end
  end

  def guard(result), do: result

  @doc "Replaces Req's redirect step so its log line redacts the location."
  def follow({request, response}) do
    level = Req.Request.get_option(request, :redirect_log_level, false)

    following? =
      request.options[:redirect] != false and response.status in @statuses and
        hops_remaining?(request)

    location = if following?, do: first_location(response)

    if location && level != false,
      do: Logger.log(level, ["redirecting to ", Diagnostics.url(location)])

    request =
      request
      |> Req.Request.put_private(:crawler_redirect_log_level, level)
      |> Req.Request.put_option(:redirect_log_level, false)

    exhausted? = not hops_remaining?(request)
    {request, outcome} = request |> hold_userinfo(response, location) |> Req.Steps.redirect()
    {request |> restore_logging() |> exhausted(outcome, exhausted?), outcome}
  end

  # The origin's own redirects exhausted the hops.
  defp exhausted(request, %Req.TooManyRedirectsError{} = error, true),
    do: Transport.mark(request, error)

  defp exhausted(request, _outcome, _exhausted?), do: request

  def restore_logging(request) do
    case Map.fetch(request.private, :crawler_redirect_log_level) do
      {:ok, level} -> Req.Request.put_option(request, :redirect_log_level, level)
      :error -> request
    end
  end

  # Req warns about a location with userinfo and removes it. The userinfo is part
  # of the page's identity, so the next hop gets it back. It is never sent.
  defp hold_userinfo(request, response, location) do
    case URI.parse(location || "") do
      %URI{userinfo: nil} ->
        {request, response}

      uri ->
        location = URI.to_string(%{uri | userinfo: nil})

        {Req.Request.put_private(request, :crawler_redirect_userinfo, uri.userinfo),
         Req.Response.put_header(response, "location", location)}
    end
  end

  def restore_userinfo(request) do
    case Map.pop(request.private, :crawler_redirect_userinfo) do
      {nil, _private} ->
        request

      {userinfo, private} ->
        %{request | private: private, url: %{request.url | userinfo: userinfo}}
    end
  end

  defp hops_remaining?(request) do
    Req.Request.get_private(request, :req_redirect_count, 0) <
      Req.Request.get_option(request, :max_redirects, 10)
  end

  defp first_location(response) do
    case Req.Response.get_header(response, "location") do
      [location | _] when is_binary(location) -> if URL.sanitize(location) != "", do: location
      _ -> nil
    end
  end

  defp review(request, response, location) do
    allow = Req.Request.get_private(request, :crawler_allow_redirect)
    context = Execution.context(request)

    allow_private? =
      Map.get(
        request.options,
        :crawler_allow_private_hosts,
        Application.get_env(:crawler, :allow_private_hosts, false)
      )

    with :ok <- Execution.check(request),
         {:ok, next} <- URL.resolve(location, URI.to_string(request.url)),
         :ok <- NetworkPolicy.check_url(next, allow_private?),
         true <- redirect_allowed?(allow, next, context),
         :ok <- Execution.check(request) do
      request =
        if Site.same_origin?(request.url, next) do
          request
        else
          request |> drop_credentials() |> Req.Request.merge_options(crawler_user_cookie: nil)
        end

      case CookieTrace.put(request, next, CookieTrace.proof(request), context.port) do
        {:ok, request, observation} ->
          request = request |> CookieTrace.mark_dependency() |> CookieTrace.observe(observation)
          {request, Req.Response.put_header(response, "location", next)}

        {:error, {:ssrf_blocked, _} = reason} ->
          Req.Request.halt(request, Failure.new(reason))

        {:error, :stale} ->
          Req.Request.halt(request, Failure.new(:stale))
      end
    else
      {:error, {kind, _detail} = reason} when kind in [:limit, :deadline] ->
        Req.Request.halt(request, Failure.new(reason))

      {:error, {:ssrf_blocked, _} = reason} ->
        Req.Request.halt(request, Failure.new(reason))

      {:error, :stale} ->
        Req.Request.halt(request, Failure.new(:stale))

      _ ->
        Req.Request.halt(request, Failure.new({:redirect_rejected, location}))
    end
  end

  defp redirect_allowed?({module, opts}, next, context) when is_atom(module),
    do: module.allow_redirect?(next, opts, context)

  defp redirect_allowed?(allow, next, context) when is_function(allow, 2),
    do: allow.(next, context)

  defp redirect_allowed?(_allow, _next, _context), do: false

  defp drop_credentials(request) do
    request = Req.Request.delete_option(request, :auth)

    request.headers
    |> Req.Fields.get_list()
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.reduce(request, fn name, request ->
      if String.downcase(to_string(name)) in @safe_headers,
        do: request,
        else: Req.Request.delete_header(request, name)
    end)
  end
end

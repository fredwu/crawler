defmodule Crawler.HTTP.Redirect do
  @moduledoc false

  # Redirect review and the caller-credential policy for each hop.

  alias Crawler.Diagnostics
  alias Crawler.HTTP.CallerData
  alias Crawler.HTTP.CookieTrace
  alias Crawler.HTTP.Execution
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.NetworkPolicy
  alias Crawler.HTTP.Transport
  alias Crawler.Site
  alias Crawler.URL

  require Logger

  @statuses [301, 302, 303, 307, 308]

  @doc "Response step before Req's redirect step: reviews the next hop."
  def guard({request, %Req.Response{} = response} = result) do
    if redirects?(request, response) do
      case first_location(response) do
        nil -> {request, Req.Response.delete_header(response, "location")}
        location -> review(request, response, location)
      end
    else
      result
    end
  end

  def guard(result), do: result

  @doc "Whether `response` names a next hop, so nothing reads its body."
  def next_hop?(request, response),
    do: redirects?(request, response) and first_location(response) != nil

  defp redirects?(request, response) do
    response.status in @statuses and request.options[:redirect] != false and
      hops_remaining?(request)
  end

  @doc """
  Replaces Req's redirect step. It follows the location that `guard/1` approved, also
  if a step changed the response since, and its log line redacts the location.
  """
  def follow({request, response}) do
    exhausted? = not hops_remaining?(request)
    {location, private} = Map.pop(request.private, :crawler_approved_location)
    request = %{request | private: private}

    if location || exhausted?,
      do: follow(request, response, location, exhausted?),
      else: {request, response}
  end

  defp follow(request, response, location, exhausted?) do
    level = Req.Request.get_option(request, :redirect_log_level, false)

    if location && level != false,
      do: Logger.log(level, ["redirecting to ", Diagnostics.url(location)])

    request =
      request
      |> Req.Request.put_private(:crawler_redirect_log_level, level)
      |> Req.Request.put_option(:redirect_log_level, false)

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
        {request, put_location(response, location)}

      uri ->
        {Req.Request.put_private(request, :crawler_redirect_userinfo, uri.userinfo),
         put_location(response, URI.to_string(%{uri | userinfo: nil}))}
    end
  end

  defp put_location(response, nil), do: response
  defp put_location(response, url), do: Req.Response.put_header(response, "location", url)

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

    with :ok <- Execution.check(request),
         {:ok, next} <- URL.resolve(location, URI.to_string(request.url)),
         :ok <- NetworkPolicy.check_url(next, NetworkPolicy.allow_private?(request)),
         true <- redirect_allowed?(allow, next, context),
         :ok <- Execution.check(request) do
      request =
        if Site.same_origin?(request.url, next) do
          request
        else
          request
          |> CallerData.drop_credentials()
          |> Req.Request.merge_options(crawler_user_cookie: nil)
          |> Req.Request.put_private(:crawler_left_origin, true)
        end

      case CookieTrace.put(request, next, CookieTrace.proof(request), context.port) do
        {:ok, request, observation} ->
          request = request |> CookieTrace.mark_dependency() |> CookieTrace.observe(observation)
          request = Req.Request.put_private(request, :crawler_approved_location, next)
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

  @doc """
  Refuses a redirected request that would take a caller's body to another origin. Req
  has decided by now what the next hop keeps of the last one.
  """
  def check_body(request) do
    if Req.Request.get_private(request, :crawler_left_origin, false) and
         CallerData.body?(request),
       do: {:error, {:redirect_rejected, URI.to_string(request.url)}},
       else: :ok
  end
end

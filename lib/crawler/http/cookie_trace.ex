defmodule Crawler.HTTP.CookieTrace do
  @moduledoc false

  # Jar cookies for each hop and the cookie-proof trace that decides response reuse.

  alias Crawler.Cookies
  alias Crawler.HTTP.Execution
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.PreparedRequest.ReuseDisposition

  def start(request, proof, opaque?) do
    Req.Request.put_private(request, :crawler_cookie_trace, %{
      proof: proof || :unbound,
      reason: nil,
      dependent?: false,
      opaque?: opaque?
    })
  end

  @doc "Sets the `Cookie` header for `url` from the caller cookie and the jar."
  def put(request, url, expected_proof, port) do
    context = cookie_context(request)
    scope = request.options[:crawler_scope]
    user = if Cookies.caller_cookie?(url, context), do: request.options[:crawler_user_cookie]

    snapshot =
      if is_nil(scope),
        do: {:ok, nil, nil},
        else:
          port.cookie_snapshot(
            scope,
            url,
            request.options[:crawler_generation],
            context,
            expected_proof
          )

    with {:ok, jar, observation} <- snapshot do
      request =
        case Cookies.merge_header(user, jar) do
          nil -> Req.Request.delete_header(request, "cookie")
          header -> Req.Request.put_header(request, "cookie", header)
        end

      {:ok, request, observation}
    end
  end

  @doc "Response step: stores `Set-Cookie` headers in the jar."
  def capture({request, %Req.Response{} = response}, cookie_limits) do
    request = Req.Request.put_private(request, :crawler_cookie_limits, cookie_limits)
    scope = request.options[:crawler_scope]
    headers = Req.Response.get_header(response, "set-cookie")

    if scope && headers != [] do
      case Execution.context(request).port.save_cookies(
             scope,
             URI.to_string(request.url),
             headers,
             request.options[:crawler_generation],
             cookie_context(request),
             proof(request)
           ) do
        {:ok, observation} -> {observe(request, observation), response}
        {:error, reason} -> Req.Request.halt(request, Failure.new(reason))
      end
    else
      {request, response}
    end
  end

  def capture(result, _cookie_limits), do: result

  # Only a redirect hop that consulted the jar makes the response depend on
  # it, so an unobserved jar needs no proof check.
  def validate(request) do
    if trace(request).dependent? do
      case Execution.context(request).port.validate_cookie_proof(
             request.options[:crawler_scope],
             request.options[:crawler_generation],
             cookie_context(request),
             proof(request)
           ) do
        {:ok, observation} -> {:ok, observe(request, observation)}
        {:error, :stale} -> {:error, :stale}
      end
    else
      {:ok, request}
    end
  end

  def proof(request), do: trace(request).proof

  def observe(request, nil), do: request
  def observe(request, {_proof, nil}), do: request

  def observe(request, {_proof, reason}) do
    trace = trace(request)

    Req.Request.put_private(request, :crawler_cookie_trace, %{
      trace
      | reason: trace.reason || reason
    })
  end

  def mark_dependency(request) do
    if jar?(request) do
      trace = trace(request)
      Req.Request.put_private(request, :crawler_cookie_trace, %{trace | dependent?: true})
    else
      request
    end
  end

  def reuse_disposition(request) do
    trace = trace(request)
    dependency = if trace.dependent?, do: {:redirect_jar, trace.proof}, else: :initial
    reason = if trace.opaque?, do: :opaque_behavior, else: if(trace.dependent?, do: trace.reason)

    %ReuseDisposition{
      dependency: dependency,
      disposition: if(reason, do: :private, else: :candidate),
      reason: reason
    }
  end

  def caller_cookie(request) do
    case Req.Request.get_header(request, "cookie") do
      [] -> nil
      values -> Enum.join(values, "; ")
    end
  end

  defp trace(request) do
    Req.Request.get_private(request, :crawler_cookie_trace, %{
      proof: :unbound,
      reason: :cookie_proof_unproven,
      dependent?: false,
      opaque?: true
    })
  end

  defp jar?(request) do
    not is_nil(request.options[:crawler_scope]) and
      Req.Request.get_option(request, :crawler_cookie_credentials, :include) != :omit
  end

  defp cookie_context(request) do
    Map.merge(Req.Request.get_private(request, :crawler_cookie_limits), %{
      queue: request.options[:crawler_queue],
      site: request.options[:crawler_cookie_site] || URI.to_string(request.url),
      navigation: Req.Request.get_option(request, :crawler_cookie_navigation, true),
      credentials: Req.Request.get_option(request, :crawler_cookie_credentials, :include)
    })
  end
end

defmodule Crawler.HTTP.Prepare do
  @moduledoc false

  # Runs the request steps once and freezes the effective initial request.

  alias Crawler.HTTP.Body
  alias Crawler.HTTP.CallerData
  alias Crawler.HTTP.CookieTrace
  alias Crawler.HTTP.Exchange
  alias Crawler.HTTP.Execution
  alias Crawler.HTTP.InvalidURL
  alias Crawler.HTTP.NetworkPolicy
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.HTTP.Redirect
  alias Crawler.HTTP.Transport
  alias Crawler.Site
  alias Crawler.URL

  @request_steps ~w(put_user_agent compressed encode_body put_base_url auth put_params put_path_params put_range cache compress_body checksum put_aws_sigv4)a
  @response_steps ~w(handle_http_errors redirect http_digest decompress_body verify_checksum decode_body)a
  @network_policy [
    crawler_allow_private_hosts: :allow_private_hosts,
    crawler_allow_unpinned_transport: :allow_unpinned_transport
  ]
  @req_retry_options [:retry, :retry_delay, :retry_log_level, :max_retries]

  def run(request, credential_site, context) do
    if Map.has_key?(request.options, :follow_redirects) do
      {:error, {:request_preparation, :unsupported_follow_redirects}}
    else
      request = request |> without_req_retry() |> put_network_policy()
      opaque? = opaque?(request)

      request =
        request
        |> Req.Request.merge_options(decode_body: false)
        |> Req.Request.put_new_option(:redirect_log_level, false)
        |> Req.Request.put_private(:crawler_into, request.into)
        |> Map.put(:into, &Exchange.stream/2)
        |> Req.Request.put_new_header("accept-encoding", "gzip, deflate")

      request =
        if Site.same_origin?(credential_site, request.url),
          do: request,
          else: CallerData.drop(request)

      payload? = CallerData.payload?(request)
      parameters? = CallerData.parameters?(request)

      with {:ok, request} <- prepare_steps(request),
           request = request |> without_req_retry() |> put_plug(),
           {:ok, url} <- resolve_url(URI.to_string(request.url)),
           :ok <- NetworkPolicy.check_transport(request, NetworkPolicy.allow_unpinned?(request)),
           :ok <- NetworkPolicy.check_url(url, NetworkPolicy.allow_private?(request)),
           {:ok, request} <- confine(request, credential_site, url, payload?) do
        opaque? = opaque? or opaque?(request)

        request =
          request
          |> freeze_steps(url)
          |> Req.Request.put_private(:crawler_cookie_limits, context.cookie_limits)

        request =
          if request.options[:crawler_cookie_site],
            do: request,
            else: Req.Request.put_option(request, :crawler_cookie_site, url)

        request =
          Req.Request.merge_options(request,
            crawler_user_cookie: CookieTrace.caller_cookie(request)
          )

        with {:ok, request, observation} <- CookieTrace.put(request, url, :unbound, context.port) do
          parameters? = parameters? or CallerData.parameters?(request)
          hops = Redirect.start(pipeline(request), credential_site, url, parameters?)

          {:ok,
           %PreparedRequest{
             request: hops,
             equivalence: equivalence(request, context, opaque?),
             context: %{
               context
               | cookie_proof: if(observation, do: elem(observation, 0)),
                 opaque?: context.opaque? or opaque?
             }
           }}
        end
      end
    end
  end

  # The steps can have moved the request, or added data to it.
  defp confine(request, credential_site, url, payload?) do
    cond do
      Site.same_origin?(credential_site, url) -> {:ok, request}
      payload? or CallerData.payload?(request) -> {:error, CallerData.off_origin()}
      true -> {:ok, CallerData.drop_credentials(request)}
    end
  end

  def resolve_url(url) do
    case URL.resolve(url, nil) do
      {:ok, target} -> {:ok, target}
      :skip -> {:error, %InvalidURL{url: url}}
    end
  end

  defp equivalence(request, context, opaque?) do
    %PreparedRequest.Equivalence{
      value: {
        request.method,
        request.url,
        request.headers,
        request.body,
        request.adapter,
        equivalence_options(request.options),
        request.private,
        request.response_steps,
        request.error_steps,
        {:cookie_jar_partition, :execution_run},
        context.policy
      },
      private: if(opaque?, do: make_ref())
    }
  end

  defp freeze_steps(request, url) do
    request =
      if request.into == (&Exchange.stream/2) do
        request
      else
        Req.Request.put_private(request, :crawler_into, request.into)
      end

    %{
      request
      | url: URI.parse(url),
        request_steps: [],
        into: &Exchange.stream/2
    }
  end

  defp prepare_steps(%{request_steps: []} = request), do: {:ok, request}

  defp prepare_steps(%{request_steps: [{_name, step} | rest]} = request) do
    with :ok <- Execution.check_deadline(request) do
      case run_step(step, request) do
        %Req.Request{halted: false} = next ->
          prepare_steps(%{next | request_steps: rest})

        %Req.Request{} ->
          {:error, {:request_preparation, :halted}}

        {_request, %Req.Response{}} = result ->
          Body.release(result)
          {:error, {:request_preparation, :short_circuited}}

        {_request, %{__exception__: true} = error} ->
          {:error, error}

        _ ->
          {:error, {:request_preparation, :invalid_step_result}}
      end
    end
  rescue
    _exception -> {:error, {:request_preparation, :step_failed}}
  end

  defp run_step(step, request) when is_function(step, 1), do: step.(request)

  defp run_step({module, function, arguments}, request),
    do: apply(module, function, [request | arguments])

  defp equivalence_options(options) do
    options =
      options
      |> Map.drop([
        :crawler_deadline,
        :crawler_scope,
        :crawler_generation,
        :crawler_queue,
        :crawler_execution_lease,
        :user_agent,
        :base_url,
        :params,
        :path_params,
        :path_params_style,
        :range,
        :form,
        :form_multipart,
        :json,
        :compress_body,
        :aws_sigv4
      ])
      |> Map.update(:crawler_cookie_site, nil, &Crawler.Site.origin/1)

    case options[:auth] do
      {:digest, _userinfo} -> options
      _ -> Map.delete(options, :auth)
    end
  end

  defp opaque?(request) do
    deferred_behavior?(request) or
      Enum.any?(request.request_steps, fn {name, step} ->
        not builtin?(step, name, @request_steps)
      end) or
      Enum.any?(request.response_steps, fn {name, step} ->
        not builtin?(step, name, @response_steps)
      end) or
      request.error_steps != []
  end

  defp deferred_behavior?(request) do
    not Transport.builtin?(request.adapter) or
      not is_nil(request.options[:finch_request]) or
      request.into not in [nil, &Exchange.stream/2, &Body.stream/2] or
      not (is_nil(request.body) or is_binary(request.body) or is_list(request.body))
  end

  defp builtin?(step, name, names) when name in @request_steps or name in @response_steps do
    name in names and step == Function.capture(Req.Steps, step_function(name), 1)
  end

  defp builtin?(_step, _name, _names), do: false
  defp step_function(:http_digest), do: :handle_http_digest
  defp step_function(name), do: name

  defp pipeline(request) do
    cookie_limits = Req.Request.get_private(request, :crawler_cookie_limits)

    response_steps =
      request.response_steps
      |> Keyword.drop([:decompress_body, :decode_body])
      |> Keyword.replace(:redirect, &Redirect.follow/1)
      |> Enum.flat_map(fn
        {name, _step} = step when name in [:redirect, :http_digest] ->
          [{:crawler_exchange, &exchange_last/1}, step]

        step ->
          [step]
      end)

    request =
      request
      |> Map.put(:response_steps, response_steps)
      |> Req.Request.prepend_response_steps(
        crawler_body: &Exchange.finish_body/1,
        crawler_cookies: fn result -> CookieTrace.capture(result, cookie_limits) end,
        crawler_redirect: &Redirect.guard/1
      )
      |> Req.Request.append_response_steps(crawler_final_url: &capture_final_url/1)

    exchange(request)
  end

  # The steps of the caller can change the request that a redirect or a digest answer
  # sends, and its adapter too. So the last step of that request is this one.
  defp exchange_last({request, response}) do
    steps = Keyword.delete(request.request_steps, :crawler_exchange)
    {%{request | request_steps: steps ++ [crawler_exchange: &exchange/1]}, response}
  end

  defp exchange(%{adapter: Exchange} = request), do: request
  defp exchange(request), do: %{Transport.install(request) | adapter: Exchange}

  defp capture_final_url({request, %Req.Response{} = response}) do
    {request, Req.Response.put_private(response, :crawler_url, URI.to_string(request.url))}
  end

  # Req reads `:plug` only in `Req.merge/2`, where a later merge can replace the
  # adapter or the plug without the other. The plug that is left decides.
  defp put_plug(request) do
    case Map.fetch(request.options, :plug) do
      {:ok, plug} when plug not in [nil, false] -> %{request | adapter: Req.Plug}
      {:ok, _none} when request.adapter == Req.Plug -> %{request | adapter: Req.Finch}
      _ -> request
    end
  end

  # The only place that reads the application environment for them. Each hop uses the
  # options of the request.
  defp put_network_policy(request) do
    defaults =
      Map.new(@network_policy, fn {option, setting} ->
        {option, Application.get_env(:crawler, setting, false)}
      end)

    %{request | options: Map.merge(defaults, request.options)}
  end

  # Retry options from any source (Req defaults, a modifier, or `:req_options`)
  # never add a second retry layer below the fetch retrier.
  defp without_req_retry(request) do
    %{
      request
      | options: Map.drop(request.options, @req_retry_options),
        response_steps: Keyword.delete(request.response_steps, :retry),
        error_steps: Keyword.delete(request.error_steps, :retry)
    }
  end
end

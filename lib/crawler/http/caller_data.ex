defmodule Crawler.HTTP.CallerData do
  @moduledoc false

  # What a caller's options put in a request. It stays on the seed origin.
  #
  # Request steps merge parameters into the URL and encode bodies, so nothing can
  # tell that data from the page's own afterwards. `drop/1` takes it out before them.

  @safe_headers ["user-agent", "accept", "accept-language", "accept-encoding"]
  @payload_options [:params, :path_params, :form, :form_multipart, :json]
  @credential_options [:auth, :aws_sigv4]
  @identity_options [:cert, :certfile, :certs_keys, :key, :keyfile, :password]

  @doc "Why a step cannot take a request with a payload to another origin."
  def off_origin, do: {:request_preparation, :caller_data_off_origin}

  @doc "Removes all of it from a request whose steps did not run yet."
  def drop(request) do
    request
    |> Req.Request.drop_options(@payload_options)
    |> Map.put(:body, nil)
    |> drop_credentials()
  end

  @doc "Removes what authenticates the caller: headers, options, and a client certificate."
  def drop_credentials(request) do
    request
    |> Req.Request.drop_options(@credential_options)
    |> drop_identity()
    |> drop_headers()
  end

  @doc "Whether the request has caller data that is part of its URL or body."
  def payload?(request), do: body?(request) or given?(request, @payload_options)

  @doc "Whether the caller has parameters, which a URL keeps after a relative redirect."
  def parameters?(request), do: given?(request, [:params, :path_params])

  defp given?(request, options),
    do: Enum.any?(options, &(request.options[&1] not in [nil, false, [], %{}]))

  defp body?(%{body: body}) when is_binary(body) or is_list(body), do: IO.iodata_length(body) > 0
  defp body?(%{body: body}), do: not is_nil(body)

  # Req takes the options of a pool in `:connect_options`, or nested in `:finch`.
  defp drop_identity(request) do
    Enum.reduce([:connect_options, :finch], request, fn key, request ->
      case request.options do
        %{^key => options} -> Req.Request.put_option(request, key, without_identity(options))
        _ -> request
      end
    end)
  end

  defp without_identity(options) when is_list(options) do
    Enum.map(options, fn
      {:transport_opts, transport} when is_list(transport) ->
        {:transport_opts,
         Enum.reject(transport, &(is_tuple(&1) and elem(&1, 0) in @identity_options))}

      {key, nested} when key in [:conn_opts, :connect_options] ->
        {key, without_identity(nested)}

      option ->
        option
    end)
  end

  defp without_identity(options), do: options

  defp drop_headers(request) do
    request.headers
    |> Req.Fields.get_list()
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.reject(&(String.downcase(to_string(&1)) in @safe_headers))
    |> Enum.reduce(request, &Req.Request.delete_header(&2, &1))
  end
end

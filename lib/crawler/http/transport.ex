defmodule Crawler.HTTP.Transport do
  @moduledoc false

  alias Crawler.HTTP.FinchAdapter
  alias Crawler.URL.Percent

  @finch [Req.Finch, &Req.Finch.run/1, {Req.Finch, :run, []}]
  @plug [Req.Plug, &Req.Plug.run/1, {Req.Plug, :run, []}]

  def install(request) do
    if request.adapter == __MODULE__ do
      request
    else
      request
      |> Req.Request.put_private(:crawler_transport_adapter, request.adapter)
      |> Map.put(:adapter, __MODULE__)
    end
  end

  @doc """
  Whether the request's adapter delivers the body in chunks as it arrives. Only
  the Finch adapter without a caller's stream function does; any other adapter
  may deliver the whole body at once.
  """
  def streams?(request) do
    adapter = Req.Request.get_private(request, :crawler_transport_adapter)
    adapter in @finch and not is_function(request.options[:finch_request], 4)
  end

  def builtin?(adapter), do: adapter in @finch or adapter in @plug

  def run(request) do
    uri = request.url
    wire_uri = %{uri | path: encode(uri.path, :path), query: encode(uri.query, :query)}
    adapter = Req.Request.get_private(request, :crawler_transport_adapter)
    {returned, response} = dispatch(adapter, %{request | url: wire_uri}, uri)
    returned = returned |> restore_uri(wire_uri, uri) |> install() |> mark(response)
    {returned, response}
  end

  @doc "Whether `outcome` is what the adapter of `request`'s last hop made of it."
  def made?(request, outcome) do
    case Req.Request.get_private(request, :crawler_adapter_made) do
      :response -> true
      made -> not is_nil(made) and made === outcome
    end
  end

  @doc """
  Records the outcome that the hop's adapter made, or `nil` once a step takes over.
  Only a failure is kept: a response holds its body.
  """
  def mark(request, %Req.Response{}), do: mark(request, :response)
  def mark(request, made), do: Req.Request.put_private(request, :crawler_adapter_made, made)

  defp dispatch(adapter, request, uri) do
    if adapter in @finch, do: finch(request, uri), else: call(adapter, request)
  end

  # Req warns about an adapter that is a function. A caller can still pass one.
  defp call(adapter, request) when is_atom(adapter), do: adapter.run(request)
  defp call(adapter, request) when is_function(adapter, 1), do: adapter.(request)

  defp call({module, function, arguments}, request),
    do: apply(module, function, [request | arguments])

  defp finch(request, logical_uri) do
    uri = request.url
    transport_uri = finch_uri(uri)
    outgoing = browser_pool(%{request | url: transport_uri})
    transported = wrap_callbacks(outgoing, logical_uri)
    {returned, response} = FinchAdapter.run(transported)

    returned =
      returned
      |> Map.put(:url, uri)
      |> Map.put(:headers, request.headers)
      |> restore_callbacks(request)
      |> restore_pool_options(request)

    {returned, response}
  end

  # Mint rejects a request target that is not RFC 3986, including a literal
  # `|` or a bare `%`. A browser still sends those bytes. Skip that check
  # only for those targets, and only when the caller did not choose a Finch pool.
  defp browser_pool(request) do
    cond do
      not relaxed_target?(request.url) ->
        request

      chosen_pool?(request.options) ->
        request

      true ->
        request |> Req.Request.put_option(:finch, relaxed_pool(request)) |> drop_pool_options()
    end
  end

  # A `:finch` list without a name holds options, and names no pool.
  defp chosen_pool?(%{finch: finch} = options) when is_list(finch),
    do: Keyword.has_key?(finch, :name) or Map.has_key?(options, :connect_options)

  defp chosen_pool?(options), do: Map.has_key?(options, :finch)

  defp drop_pool_options(request) do
    Req.Request.drop_options(request, [:connect_options, :pool_max_idle_time])
  end

  # A missing path is nil on the URI and `/` on the request line.
  defp relaxed_target?(%URI{} = uri) do
    uri = %{uri | path: uri.path || "/"}

    case Finch.Request.request_path(uri) do
      "" -> false
      target -> not mint_target?(target)
    end
  end

  defp mint_target?(<<>>), do: true

  defp mint_target?(<<"%", high, low, rest::binary>>) do
    hex?(high) and hex?(low) and mint_target?(rest)
  end

  defp mint_target?(<<byte, rest::binary>>) do
    URI.char_unescaped?(byte) and mint_target?(rest)
  end

  defp hex?(byte) when byte in ?0..?9 or byte in ?a..?f or byte in ?A..?F, do: true
  defp hex?(_byte), do: false

  defp relaxed_pool(request) do
    options =
      if FinchAdapter.ipv6?(request),
        do: Map.put(request.options, :inet6, true),
        else: request.options

    options
    |> Req.Finch.pool_options()
    |> FinchAdapter.merge_pool_options(Map.get(options, :finch, []))
    |> Keyword.update(
      :conn_opts,
      [skip_target_validation: true],
      &Keyword.put(&1, :skip_target_validation, true)
    )
  end

  defp finch_uri(%URI{query: ""} = uri) do
    # Finch drops a bare query marker. Put it in the transport path while
    # keeping the URI seen by callbacks and redirect steps unchanged.
    %{uri | path: (uri.path || "/") <> "?", query: nil}
  end

  defp finch_uri(uri), do: uri

  defp wrap_callbacks(request, uri) do
    request =
      case Req.Request.get_option(request, :finch_request) do
        callback when is_function(callback, 4) ->
          wrapped = fn request, finch, name, options ->
            callback.(%{request | url: uri}, finch, name, options)
          end

          Req.Request.put_option(request, :finch_request, wrapped)

        _ ->
          request
      end

    case request.into do
      callback when is_function(callback, 2) ->
        %{
          request
          | into: fn event, {request, response} ->
              callback.(event, {%{request | url: uri}, response})
            end
        }

      _ ->
        request
    end
  end

  defp restore_uri(%{url: transport_uri} = request, transport_uri, uri), do: %{request | url: uri}
  defp restore_uri(request, _transport_uri, _uri), do: request

  defp restore_callbacks(returned, original) do
    returned = %{returned | into: original.into}

    case Req.Request.get_option(original, :finch_request) do
      nil -> Req.Request.delete_option(returned, :finch_request)
      callback -> Req.Request.put_option(returned, :finch_request, callback)
    end
  end

  # Req follows a redirect with the request this hop returns. A pool chosen
  # for this target must not stay there, or the next host keeps it.
  defp restore_pool_options(returned, original) do
    Enum.reduce([:finch, :connect_options, :pool_max_idle_time, :inet6], returned, fn key,
                                                                                      request ->
      case Map.fetch(original.options, key) do
        {:ok, value} -> Req.Request.put_option(request, key, value)
        :error -> Req.Request.delete_option(request, key)
      end
    end)
  end

  defp encode(nil, _context), do: nil
  defp encode(text, context), do: Percent.encode(text, context)
end

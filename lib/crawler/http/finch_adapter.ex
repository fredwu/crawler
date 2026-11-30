defmodule Crawler.HTTP.FinchAdapter do
  @moduledoc false

  # Runs a request with the options of `Req.Finch`. `Req.Finch` itself drops the
  # fields of an interim response, sees no deadline before the body, and warns
  # about each `:finch_request`, which is its only way to a different stream.

  alias Crawler.HTTP.Stream

  @build_options [:pool_tag, :unix_socket]
  @request_options [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy]

  def run(request) do
    request = put_ipv6(request)
    {name, build_options, request_options} = pool(request)

    options =
      request.options
      |> Map.take([:receive_timeout, :pool_timeout, :request_timeout])
      |> Enum.to_list()
      |> Keyword.merge(request_options)

    stream(request).(request, build(request, build_options), name, options)
  end

  def ipv6?(request), do: !request.options[:inet6] and (request.url.host || "") =~ ":"

  # A parsed URI has no brackets around an IPv6 host.
  defp put_ipv6(request) do
    if ipv6?(request) do
      request
      |> Req.Request.put_option(:inet6, true)
      |> Req.Request.put_new_header("host", "[#{request.url.host}]")
    else
      request
    end
  end

  defp stream(request) do
    case request.options[:finch_request] do
      stream when is_function(stream, 4) -> stream
      _none -> &Stream.stream/4
    end
  end

  defp build(request, options) do
    options =
      case request.options[:unix_socket] do
        nil -> options
        socket -> Keyword.put_new(options, :unix_socket, socket)
      end

    finch_request =
      Finch.build(
        request.method,
        request.url,
        Req.Fields.get_list(request.headers),
        body(request.body),
        options
      )

    Enum.reduce(request.options[:finch_private] || [], finch_request, fn {key, value}, finch ->
      Finch.Request.put_private(finch, key, value)
    end)
  end

  defp body(body) when is_nil(body) or is_binary(body) or is_list(body), do: body
  defp body(enumerable), do: {:stream, enumerable}

  defp pool(request) do
    {name, options} = finch_options(request.options)
    {build_options, options} = Keyword.split(options, @build_options)
    {request_options, pool_options} = Keyword.split(options, @request_options)

    {pool_name(name, pool_options, request.options), build_options, request_options}
  end

  defp finch_options(%{finch: finch, connect_options: _}) when finch not in [nil, false],
    do: raise(ArgumentError, "cannot set both :finch and :connect_options")

  defp finch_options(%{finch: options}) when is_list(options), do: Keyword.pop(options, :name)
  defp finch_options(options), do: {options[:finch], []}

  defp pool_name(name, [], options) when name in [nil, false] do
    if Enum.any?([:connect_options, :inet6, :pool_max_idle_time], &Map.has_key?(options, &1)),
      do: options |> Req.Finch.pool_options() |> start_pool(),
      else: Req.Finch
  end

  defp pool_name(name, pool_options, options) when name in [nil, false],
    do: options |> Req.Finch.pool_options() |> Keyword.merge(pool_options) |> start_pool()

  defp pool_name(name, [], _options), do: name

  defp pool_name(name, _pool_options, _options) do
    raise ArgumentError,
          "cannot set Finch pool options together with :name in :finch, " <>
            "configure the pool when starting #{inspect(name)} instead"
  end

  defp start_pool(options) do
    hash =
      options
      |> :erlang.term_to_binary()
      |> :erlang.md5()
      |> Base.url_encode64(padding: false)

    name = Module.concat(__MODULE__, "Pool_" <> hash)
    child = {Finch, name: name, pools: %{default: options}}

    case DynamicSupervisor.start_child(Req.FinchSupervisor, child) do
      {:ok, _pid} -> name
      {:error, {:already_started, _pid}} -> name
    end
  end
end

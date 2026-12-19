defmodule Crawler.HTTP.Stream do
  @moduledoc false

  alias Crawler.HTTP.Body
  alias Crawler.HTTP.BodyLimitExceeded

  @max_header_count 1_024
  @max_header_bytes 262_144

  def stream(req, finch_request, finch_name, finch_options) do
    response = Req.Response.new()

    case Body.check_deadline(req, response) do
      :ok -> run(req, response, finch_request, finch_name, finch_options)
      {:error, error} -> Req.Request.halt(req, error)
    end
  end

  defp run(req, response, finch_request, finch_name, finch_options) do
    meta = %{count: 0, bytes: 0, headers_reversed?: false, trailers_reversed?: false}

    case stream_while(finch_request, finch_name, {req, response, meta}, req.into, finch_options) do
      {:ok, {req, response, meta}} ->
        {req, finalize_response(response, meta)}

      {:ok, halted} ->
        halted

      {:error, exception, {err_req, err_response, _meta}} ->
        Body.release({err_req, err_response})
        {req, normalize_error(exception)}

      {:error, exception, acc} ->
        Body.release(acc)
        {req, normalize_error(exception)}
    end
  end

  defp stream_while(finch_request, Crawler.HTTP.Finch.Dynamic = finch_name, acc, into, options) do
    Finch.stream_while(
      finch_request,
      finch_name,
      acc,
      &collect(&1, &2, into),
      Keyword.put(options, :start_pool?, false)
    )
  rescue
    exception in ArgumentError ->
      if missing_dynamic_registry?(exception, __STACKTRACE__) do
        {:error, Finch.Error.exception(:pool_not_available), acc}
      else
        reraise exception, __STACKTRACE__
      end
  end

  defp stream_while(finch_request, finch_name, acc, into, options) do
    Finch.stream_while(finch_request, finch_name, acc, &collect(&1, &2, into), options)
  end

  defp missing_dynamic_registry?(%ArgumentError{message: message}, stacktrace) do
    dynamic_registry_frame?(stacktrace) and
      (unknown_dynamic_registry_message?(message) or ets_lookup_frame?(stacktrace))
  end

  defp unknown_dynamic_registry_message?(message) do
    sup_registry = Finch.Pool.Manager.supervisor_registry_name(Crawler.HTTP.Finch.Dynamic)

    message in [
      "unknown registry: #{inspect(Crawler.HTTP.Finch.Dynamic)}",
      "unknown registry: #{inspect(sup_registry)}"
    ]
  end

  defp ets_lookup_frame?([{:ets, :lookup, _args, _meta} | _rest]), do: true
  defp ets_lookup_frame?(_stacktrace), do: false

  defp dynamic_registry_frame?(stacktrace) do
    registry_call? =
      Enum.any?(Enum.take(stacktrace, 4), fn
        {Registry, :lookup, 2, _} -> true
        {Registry, :meta, 2, _} -> true
        _frame -> false
      end)

    manager_call? =
      Enum.any?(Enum.take(stacktrace, 8), fn
        {Finch.Pool.Manager, _fun, _arity, _} -> true
        _frame -> false
      end)

    registry_call? and manager_call?
  end

  defp collect(event, {req, response, _meta} = acc, into) do
    case Body.check_deadline(req, response) do
      :ok -> collect_event(event, acc, into)
      {:error, error} -> {:halt, Req.Request.halt(req, error)}
    end
  end

  defp collect_event({:status, status}, {req, response, meta}, _into) do
    {:cont, {req, %{response | status: status}, meta}}
  end

  defp collect_event({:headers, fields}, {req, response, meta}, _into) do
    headers =
      if not meta.headers_reversed? and map_size(response.headers) > 0,
        do: reverse_fields(response.headers),
        else: response.headers

    case append_fields(headers, fields, meta.count, meta.bytes) do
      {:ok, headers, count, bytes} ->
        {:cont,
         {req, %{response | headers: headers},
          %{meta | count: count, bytes: bytes, headers_reversed?: true}}}

      {:error, error} ->
        Body.release({req, response})
        {:halt, Req.Request.halt(req, error)}
    end
  end

  defp collect_event({:data, data}, {req, response, meta}, into) do
    {response, meta} = finalize_headers(response, meta)

    case into.({:data, data}, {req, response}) do
      {:cont, {next_req, next_response}} -> {:cont, {next_req, next_response, meta}}
      {:halt, halted} -> {:halt, halted}
    end
  end

  defp collect_event({:trailers, fields}, {req, response, meta}, _into) do
    trailers =
      if not meta.trailers_reversed? and map_size(response.trailers) > 0,
        do: reverse_fields(response.trailers),
        else: response.trailers

    case append_fields(trailers, fields, meta.count, meta.bytes) do
      {:ok, trailers, count, bytes} ->
        {:cont,
         {req, %{response | trailers: trailers},
          %{meta | count: count, bytes: bytes, trailers_reversed?: true}}}

      {:error, error} ->
        Body.release({req, response})
        {:halt, Req.Request.halt(req, error)}
    end
  end

  defp append_fields(acc, [], count, bytes), do: {:ok, acc, count, bytes}

  defp append_fields(acc, [{name, value} | rest], count, bytes) do
    raw_name = field_binary(name)
    value = field_binary(value)
    next_count = count + 1
    next_bytes = bytes + byte_size(raw_name) + byte_size(value)

    cond do
      next_count > @max_header_count ->
        {:error,
         %BodyLimitExceeded{
           key: :response_header_count,
           limit: @max_header_count,
           reason: {:limit, :response_header_count}
         }}

      next_bytes > @max_header_bytes ->
        {:error,
         %BodyLimitExceeded{
           key: :response_header_bytes,
           limit: @max_header_bytes,
           reason: {:limit, :response_header_bytes}
         }}

      true ->
        name = String.downcase(raw_name, :ascii)
        acc = Map.update(acc, name, [value], &[value | &1])
        append_fields(acc, rest, next_count, next_bytes)
    end
  end

  defp finalize_headers(response, %{headers_reversed?: true} = meta) do
    {%{response | headers: reverse_fields(response.headers)}, %{meta | headers_reversed?: false}}
  end

  defp finalize_headers(response, meta), do: {response, meta}

  defp finalize_response(response, meta) do
    {response, meta} = finalize_headers(response, meta)

    if meta.trailers_reversed?,
      do: %{response | trailers: reverse_fields(response.trailers)},
      else: response
  end

  defp reverse_fields(fields) do
    Map.new(fields, fn
      {name, [_single] = values} -> {name, values}
      {name, values} -> {name, Enum.reverse(values)}
    end)
  end

  defp field_binary(value) when is_binary(value), do: value
  defp field_binary(value), do: to_string(value)

  defp normalize_error(%Finch.Error{reason: :pool_not_available}) do
    %Req.TransportError{reason: :pool_not_available}
  end

  defp normalize_error(%Finch.Error{reason: reason}) do
    %Req.HTTPError{protocol: :http2, reason: reason}
  end

  defp normalize_error(%Finch.TransportError{reason: reason}) do
    %Req.TransportError{reason: reason}
  end

  defp normalize_error(%Finch.HTTPError{reason: {:max_header_list_size_exceeded, _, _}}) do
    BodyLimitExceeded.exception(key: :response_header_bytes)
  end

  defp normalize_error(%Finch.HTTPError{module: module, reason: reason}) do
    protocol = if module == Mint.HTTP2, do: :http2, else: :http1
    %Req.HTTPError{protocol: protocol, reason: reason}
  end

  defp normalize_error(error), do: error
end

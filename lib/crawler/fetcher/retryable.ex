defmodule Crawler.Fetcher.Retryable do
  @moduledoc """
  Retry evidence for a transient fetch failure.

  A fetch callback returns `{:error, %Crawler.Fetcher.Retryable{}}` for a
  transport error or a 408, 429, or 5xx response. `:status` is the response
  status, or `nil` for a transport error. `:retry_after` is the response
  `Retry-After` delay in milliseconds, or `nil`. `:result` is the
  `{:error, reason}` that the fetch returns when no retry follows.

  Every other result is final: a retrier returns it unchanged.
  """

  @enforce_keys [:result]
  defstruct [:result, :status, :retry_after]

  @type t :: %__MODULE__{
          result: {:error, term},
          status: 408 | 429 | 500..599 | nil,
          retry_after: non_neg_integer | nil
        }

  @transport_reasons [:timeout, :econnrefused, :econnreset, :closed]
  @max_retry_after_seconds 86_400
  @max_header_bytes 64

  @doc false
  def transient?(%Req.Response{status: status}), do: status in [408, 429] or status >= 500
  def transient?(%Req.TransportError{reason: reason}), do: reason in @transport_reasons
  def transient?(_outcome), do: false

  @doc false
  def new(reason, %Req.Response{status: status} = response) do
    %__MODULE__{result: {:error, reason}, status: status, retry_after: retry_after(response)}
  end

  def new(reason, _outcome), do: %__MODULE__{result: {:error, reason}}

  @doc false
  def unwrap({:error, %__MODULE__{result: result}}), do: result
  def unwrap(result), do: result

  @doc false
  def evidence_headers(%Req.Response{} = response) do
    case Req.Response.get_header(response, "retry-after") do
      [value | _] when byte_size(value) <= @max_header_bytes -> [{"retry-after", value}]
      _ -> []
    end
  end

  defp retry_after(response) do
    case evidence_headers(response) do
      [{_name, value}] -> parse(String.trim(value))
      [] -> nil
    end
  end

  defp parse(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> min(seconds, @max_retry_after_seconds) * 1_000
      {_seconds, _rest} -> nil
      :error -> http_date(value)
    end
  end

  defp http_date(value) do
    case Req.Utils.parse_http_date(value) do
      {:ok, at} ->
        at
        |> DateTime.diff(DateTime.utc_now(), :millisecond)
        |> max(0)
        |> min(@max_retry_after_seconds * 1_000)

      {:error, _reason} ->
        nil
    end
  end
end

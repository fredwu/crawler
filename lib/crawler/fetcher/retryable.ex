defmodule Crawler.Fetcher.Retryable do
  @moduledoc """
  Retry evidence for a transient fetch failure.

  A fetch callback returns `{:error, %Crawler.Fetcher.Retryable{}}` for a
  transport error or a 408, 429, or 5xx response. `:status` is the response
  status, or `nil` for a transport error. `:retry_after` is the response
  `Retry-After` delay in milliseconds exactly as advertised, or `nil`. It can be
  longer than any deadline or timer. `:result` is the `{:error, reason}` that
  the fetch returns when no retry follows.

  Every other result is final: a retrier returns it unchanged.
  """

  @enforce_keys [:result]
  defstruct [:result, :status, :retry_after]

  @type t :: %__MODULE__{
          result: {:error, term},
          status: 408 | 429 | 500..599 | nil,
          retry_after: non_neg_integer | nil
        }

  # `:nxdomain` is not here: the name does not exist.
  @transport_reasons [
    :timeout,
    :econnrefused,
    :econnreset,
    :closed,
    :dns_failure,
    :dns_timeout,
    :pool_exhausted,
    :pool_timeout,
    :pool_not_available
  ]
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
    with [value | _] <- Req.Response.get_header(response, "retry-after"),
         value = value |> String.trim() |> bounded(),
         true <- byte_size(value) <= @max_header_bytes do
      [{"retry-after", value}]
    else
      _ -> []
    end
  end

  # A longer number of seconds is valid. Without its leading zeros it either
  # fits, or is replaced by the largest delay that does: no timer can wait for it.
  defp bounded(value) when byte_size(value) <= @max_header_bytes, do: value

  defp bounded(value) do
    if value =~ ~r/\A[0-9]+\z/ do
      digits = String.trim_leading(value, "0")

      if byte_size(digits) <= @max_header_bytes,
        do: String.pad_leading(digits, 1, "0"),
        else: String.duplicate("9", @max_header_bytes)
    else
      value
    end
  end

  defp retry_after(response) do
    case evidence_headers(response) do
      [{_name, value}] -> parse(value)
      [] -> nil
    end
  end

  defp parse(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> seconds * 1_000
      {_seconds, _rest} -> nil
      :error -> http_date(value)
    end
  end

  defp http_date(value) do
    case Req.Utils.parse_http_date(value) do
      {:ok, at} ->
        at |> DateTime.diff(DateTime.utc_now(), :millisecond) |> max(0)

      {:error, _reason} ->
        nil
    end
  end
end

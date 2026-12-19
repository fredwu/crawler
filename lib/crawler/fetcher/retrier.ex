defmodule Crawler.Fetcher.Retrier do
  @moduledoc """
  Retries transient fetch failures. Callback exceptions propagate to the worker.

  The fetch callback returns `{:error, %Crawler.Fetcher.Retryable{}}` for a
  transport error or a 408, 429, or 5xx response. The default retrier retries
  only that result, up to `:retries` extra attempts. Every other result,
  including a limit, deadline, stale, or cancelled result, is returned at once.

  The delay before attempt `n` (from 0) is the response `Retry-After` when it
  is present. Otherwise it is `:retry_base_delay * 2^n` milliseconds, capped at
  30 seconds, with jitter over its upper half. The delay must end before the
  attempt and run deadlines, and a timer must be able to represent it. When it
  cannot, the fetch fails without a retry.
  """

  defmodule Spec do
    @moduledoc """
    Spec for defining a fetch retrier.

    `fetch_url` returns `{:error, %Crawler.Fetcher.Retryable{}}` for a
    transient failure. The retrier may return that result; the fetcher unwraps
    it to `{:error, reason}`. When a job that gave way for memory runs again,
    `opts` has the `:retries` that are left, and the `:retries_made` before.
    """

    @type fetch_url :: fun
    @type opts :: map

    @callback perform(fetch_url, opts) :: term
  end

  alias Crawler.Deadline
  alias Crawler.Fetcher.Retryable

  @behaviour __MODULE__.Spec

  @base_delay 1_000
  @max_backoff 30_000
  # The longest delay that a BEAM timer accepts.
  @max_sleep 4_294_967_295

  @impl true
  def perform(fetch_url, opts), do: attempt(fetch_url, opts, retry_count(opts), made(opts))

  defp attempt(fetch_url, opts, left, made) do
    case fetch_url.() do
      {:error, %Retryable{} = failure} = result ->
        with true <- left > 0,
             {:ok, delay} <- fitting_delay(failure, opts, made) do
          sleep(opts, delay)
          attempt(fetch_url, opts, left - 1, made + 1)
        else
          _no_retry -> result
        end

      result ->
        result
    end
  end

  defp sleep(%{retry_sleep: sleeper}, delay) when is_function(sleeper, 1), do: sleeper.(delay)
  defp sleep(_opts, delay), do: Process.sleep(delay)

  defp fitting_delay(failure, opts, count) do
    delay = failure.retry_after || backoff(opts, count)

    if delay <= @max_sleep and Enum.all?(deadlines(opts), &(delay < Deadline.remaining(&1))),
      do: {:ok, delay},
      else: :no_time
  end

  defp backoff(opts, count) do
    ceiling = min(base_delay(opts) * Integer.pow(2, min(count, 30)), @max_backoff)
    floor = div(ceiling, 2)
    floor + :rand.uniform(ceiling - floor + 1) - 1
  end

  defp deadlines(opts) do
    Enum.filter(
      [opts[:deadline], opts[:crawler_deadline], opts[:run_deadline]],
      &is_struct(&1, Deadline)
    )
  end

  defp base_delay(%{retry_base_delay: delay}) when is_integer(delay) and delay >= 0, do: delay
  defp base_delay(_opts), do: @base_delay

  defp retry_count(%{retries: retries}) when is_integer(retries) and retries > 0, do: retries
  defp retry_count(_opts), do: 0

  # The retries that the job had made before it gave way are not among its `:retries`.
  defp made(%{retries_made: made}), do: made
  defp made(_opts), do: 0
end

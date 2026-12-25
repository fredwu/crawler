defmodule Crawler.DispatchPort do
  @moduledoc false

  # Inward runtime port for crawl-recursion callbacks. Registered once by
  # `Crawler.start/2` so lower layers (`Dispatcher`, `Dispatcher.Worker`,
  # `Fetcher.Requester`, `Sitemap`) never depend upward on `Crawler`,
  # `QueueHandler`, `Execution`, `Fetcher`, or `Robots`.

  @handlers_key {__MODULE__, :handlers}

  def register(handlers) when is_map(handlers) do
    :persistent_term.put(@handlers_key, handlers)
    :ok
  end

  def crawl_reference(url, opts) do
    fetch_handler(:crawl_reference).(url, opts)
  end

  def enqueue_control(url, opts) do
    fetch_handler(:enqueue_control).(url, opts)
  end

  def crawl_now(opts) do
    fetch_handler(:crawl_now).(opts)
  end

  def control_request(opts) do
    fetch_handler(:control_request).(opts)
  end

  def run_execution(opts, fun) do
    fetch_handler(:run_execution).(opts, fun)
  end

  def robots_permitted(opts) do
    fetch_handler(:robots_permitted).(opts)
  end

  defp fetch_handler(key) do
    case :persistent_term.get(@handlers_key, nil) do
      %{^key => fun} when is_function(fun) ->
        fun

      _ ->
        raise RuntimeError,
              "Crawler.DispatchPort handler #{inspect(key)} is not registered (is :crawler started?)"
    end
  end
end

defmodule Crawler.DispatchPort do
  @moduledoc false

  # Inward runtime port for crawl-recursion callbacks and default callback
  # modules. Registered once by `Crawler.start/2` so lower layers (`Options`,
  # `Dispatcher`, `Dispatcher.Worker`, `Sitemap`, `Export.Producer`) never depend
  # upward on `Crawler`, `QueueHandler`, `Parser`, `Scraper`, or `Fetcher.*`.

  @handlers_key {__MODULE__, :handlers}

  def register(handlers) when is_map(handlers) do
    :persistent_term.put(@handlers_key, handlers)
    :ok
  end

  def crawl_reference(url, opts) do
    handler = opts[:dispatch_crawl_reference] || fetch_handler(:crawl_reference)
    handler.(url, opts)
  end

  def enqueue_control(url, opts) do
    handler = opts[:dispatch_enqueue_control] || fetch_handler(:enqueue_control)
    handler.(url, opts)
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

  def default_module(key, env \\ %{}) do
    case Map.get(env, :default_modules) do
      %{^key => mod} ->
        mod

      _ ->
        fetch_default_module(key)
    end
  end

  defp fetch_default_module(key) do
    case :persistent_term.get(@handlers_key, nil) do
      %{default_modules: %{^key => mod}} ->
        mod

      _ ->
        env_default_module(key)
    end
  end

  defp env_default_module(key) do
    case Application.get_env(:crawler, :default_modules) do
      %{^key => mod} ->
        mod

      _ ->
        _ = Application.load(:crawler)
        :crawler |> Application.get_env(:default_modules, %{}) |> Map.fetch!(key)
    end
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

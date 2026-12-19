defmodule Crawler.Options do
  @moduledoc """
  Options for the crawler.
  """

  alias Crawler.Mixfile
  alias Crawler.URL

  @assets []
  @javascript_goal :module
  @save_to nil
  @workers 10
  @interval 0
  @max_depths 3
  @max_pages :infinity
  @timeout 5_000
  @retries 2
  @retry_base_delay 1_000
  @store nil
  @force false
  @scope nil
  @user_agent "Crawler/#{Mixfile.project()[:version]} (https://github.com/fredwu/crawler)"
  @url_filter Crawler.Fetcher.UrlFilter
  @retrier Crawler.Fetcher.Retrier
  @modifier Crawler.Fetcher.Modifier
  @req_options []
  @scraper Crawler.Scraper
  @parser Crawler.Parser
  @encode_uri false
  @queue nil
  @respect_robots true
  @max_body 10_485_760
  @allow_private_hosts false
  @allow_unpinned_transport false

  @doc """
  Assigns default option values.

  ## Examples

      iex> Options.assign_defaults(%{}) |> Map.has_key?(:depth)
      true

      iex> Options.assign_defaults(%{}) |> Map.get(:max_depths)
      3

      iex> Options.assign_defaults(%{max_depths: 4}) |> Map.get(:max_depths)
      4

      iex> Options.assign_defaults(%{}) |> Map.get(:respect_robots)
      true

      iex> Options.assign_defaults(%{}) |> Map.get(:max_body)
      10_485_760
  """
  def assign_defaults(opts) do
    Map.merge(
      %{
        depth: 0,
        html_tag: "a",
        javascript_goal: javascript_goal(),
        assets: assets(),
        save_to: save_to(),
        workers: workers(),
        interval: interval(),
        max_depths: max_depths(),
        max_pages: max_pages(),
        timeout: timeout(),
        retries: retries(),
        retry_base_delay: retry_base_delay(),
        store: store(),
        force: force(),
        scope: scope(opts),
        user_agent: user_agent(),
        url_filter: url_filter(),
        retrier: retrier(),
        modifier: modifier(),
        req_options: req_options(),
        scraper: scraper(),
        parser: parser(),
        encode_uri: encode_uri(),
        queue: queue(),
        respect_robots: respect_robots(),
        max_body: max_body(),
        allow_private_hosts: allow_private_hosts(),
        allow_unpinned_transport: allow_unpinned_transport()
      },
      opts
    )
    |> validate_booleans!()
    |> Crawler.Limits.validate!(Crawler.Cookies.limits())
  end

  @doc """
  Takes the `url` argument and puts it in the `opts`.

  The `opts` map gets passed around internally and is stored with the page
  when `:store` keeps page data.

  ## Examples

      iex> Options.assign_url(%{}, "http://options/")
      %{url: "http://options/"}

      iex> Options.assign_url(%{url: "http://example.com/"}, "http://options/")
      %{url: "http://options/"}
  """
  def assign_url(%{encode_uri: true} = opts, url) do
    Map.put(opts, :url, URL.normalize(URI.encode(url)))
  end

  def assign_url(opts, url) do
    Map.put(opts, :url, URL.normalize(url))
  end

  @doc """
  Gives an unbound crawl its own scope unless the caller already set one.

  A shared scope shares the seen-URL set and the `:max_pages` budget.
  Explicit scope options take precedence over a supplied generation's scope,
  which takes precedence over the application default. A bound run keeps its
  identity, including `nil`, when its options pass through child dispatch.
  `:force` with no existing run still receives a fresh scope.
  """
  def assign_scope(opts) do
    scope = scope(opts)

    if is_nil(scope) and is_nil(opts[:generation]) do
      Map.put(opts, :scope, System.unique_integer([:positive]))
    else
      Map.put(opts, :scope, scope)
    end
  end

  defp scope(%{scope: scope}), do: scope
  defp scope(%{generation: {_incarnation, scope, _revision}}), do: scope
  defp scope(_opts), do: scope()

  defp assets, do: Application.get_env(:crawler, :assets, @assets)
  defp javascript_goal, do: Application.get_env(:crawler, :javascript_goal, @javascript_goal)
  defp save_to, do: Application.get_env(:crawler, :save_to, @save_to)
  defp workers, do: Application.get_env(:crawler, :workers, @workers)
  defp interval, do: Application.get_env(:crawler, :interval, @interval)
  defp max_depths, do: Application.get_env(:crawler, :max_depths, @max_depths)
  defp max_pages, do: Application.get_env(:crawler, :max_pages, @max_pages)
  defp timeout, do: Application.get_env(:crawler, :timeout, @timeout)
  defp retries, do: Application.get_env(:crawler, :retries, @retries)

  defp retry_base_delay,
    do: Application.get_env(:crawler, :retry_base_delay, @retry_base_delay)

  defp store, do: Application.get_env(:crawler, :store, @store)
  defp force, do: Application.get_env(:crawler, :force, @force)
  defp scope, do: Application.get_env(:crawler, :scope, @scope)
  defp user_agent, do: Application.get_env(:crawler, :user_agent, @user_agent)
  defp url_filter, do: Application.get_env(:crawler, :url_filter, @url_filter)
  defp retrier, do: Application.get_env(:crawler, :retrier, @retrier)
  defp modifier, do: Application.get_env(:crawler, :modifier, @modifier)
  defp req_options, do: Application.get_env(:crawler, :req_options, @req_options)
  defp scraper, do: Application.get_env(:crawler, :scraper, @scraper)
  defp parser, do: Application.get_env(:crawler, :parser, @parser)
  defp encode_uri, do: Application.get_env(:crawler, :encode_uri, @encode_uri)
  defp queue, do: Application.get_env(:crawler, :queue, @queue)
  defp respect_robots, do: Application.get_env(:crawler, :respect_robots, @respect_robots)
  defp max_body, do: Application.get_env(:crawler, :max_body, @max_body)

  defp allow_private_hosts,
    do: Application.get_env(:crawler, :allow_private_hosts, @allow_private_hosts)

  defp allow_unpinned_transport,
    do: Application.get_env(:crawler, :allow_unpinned_transport, @allow_unpinned_transport)

  defp validate_booleans!(opts) do
    for key <- [:allow_private_hosts, :allow_unpinned_transport] do
      unless is_boolean(Map.get(opts, key)) do
        raise ArgumentError, "#{inspect(key)} must be a boolean, got: #{inspect(opts[key])}"
      end
    end

    opts
  end
end

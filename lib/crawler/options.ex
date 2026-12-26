defmodule Crawler.Options do
  @moduledoc """
  Default option resolution and normalization for `Crawler.crawl/2`.

  Options may be passed per crawl or configured under the `:crawler`
  application environment. Core options include:

  - `:workers` (`10`), `:interval` (`0`), `:queue` (`nil`) — concurrency and
    rate limiting
  - `:max_depths` (`3`), `:max_pages` (`:infinity`), `:assets` (`[]`),
    `:javascript_goal` (`:module`), `:encode_uri` (`false`) — discovery scope
  - `:timeout` (`5_000`), `:retries` (`2`), `:retry_base_delay` (`1_000`),
    `:max_body` (`10_485_760`), `:respect_robots` (`true`), `:user_agent`,
    `:req_options` (`[]`) — HTTP fetching and limits
  - `:allow_private_hosts` (`false`) — allow fetching loopback, link-local, and
    private network addresses (disabled by default for SSRF protection)
  - `:allow_unpinned_transport` (`false`) — allow custom Req adapters or
    options that bypass Crawler's DNS-pinned transport
  - `:dns_resolver` (`nil`) — function that resolves a host name in place of the
    system resolver
  - `:store` (`nil`), `:save_to` (`nil`), `:scope` (`nil`), `:force` (`false`)
    — storage, archiving, and run isolation
  - `:url_filter`, `:retrier`, `:modifier`, `:parser`, `:scraper` —
    customizable behaviour modules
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
  @req_options []
  @encode_uri false
  @queue nil
  @respect_robots true
  @max_body 10_485_760
  @allow_private_hosts false
  @allow_unpinned_transport false

  @default_option_keys [
    :depth,
    :html_tag,
    :javascript_goal,
    :assets,
    :save_to,
    :workers,
    :interval,
    :max_depths,
    :max_pages,
    :timeout,
    :retries,
    :retry_base_delay,
    :store,
    :force,
    :scope,
    :user_agent,
    :url_filter,
    :retrier,
    :modifier,
    :req_options,
    :scraper,
    :parser,
    :encode_uri,
    :queue,
    :respect_robots,
    :max_body,
    :allow_private_hosts,
    :allow_unpinned_transport
  ]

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
    env = Map.new(Application.get_all_env(:crawler))
    default_modules = env.default_modules

    Map.merge(
      %{
        depth: 0,
        html_tag: "a",
        javascript_goal: Map.get(env, :javascript_goal, @javascript_goal),
        assets: Map.get(env, :assets, @assets),
        save_to: Map.get(env, :save_to, @save_to),
        workers: Map.get(env, :workers, @workers),
        interval: Map.get(env, :interval, @interval),
        max_depths: Map.get(env, :max_depths, @max_depths),
        max_pages: Map.get(env, :max_pages, @max_pages),
        timeout: Map.get(env, :timeout, @timeout),
        retries: Map.get(env, :retries, @retries),
        retry_base_delay: Map.get(env, :retry_base_delay, @retry_base_delay),
        store: Map.get(env, :store, @store),
        force: Map.get(env, :force, @force),
        scope: scope(opts, env),
        user_agent: Map.get(env, :user_agent, @user_agent),
        url_filter: Map.get(env, :url_filter, default_modules.url_filter),
        retrier: Map.get(env, :retrier, default_modules.retrier),
        modifier: Map.get(env, :modifier, default_modules.modifier),
        req_options: Map.get(env, :req_options, @req_options),
        scraper: Map.get(env, :scraper, default_modules.scraper),
        parser: Map.get(env, :parser, default_modules.parser),
        encode_uri: Map.get(env, :encode_uri, @encode_uri),
        queue: Map.get(env, :queue, @queue),
        respect_robots: Map.get(env, :respect_robots, @respect_robots),
        max_body: Map.get(env, :max_body, @max_body),
        allow_private_hosts: Map.get(env, :allow_private_hosts, @allow_private_hosts),
        allow_unpinned_transport:
          Map.get(env, :allow_unpinned_transport, @allow_unpinned_transport)
      },
      opts
    )
    |> validate_booleans!()
    |> Crawler.Limits.validate!(Crawler.Cookies.limits(), env)
  end

  @doc false
  # Child links within a bound crawl already inherit validated root options and
  # limits; skip re-reading application env and re-validating 42 limits per link.
  def assign_reference_defaults(
        %{
          generation: {incarnation, _scope, revision},
          max_body: max_body,
          attempt_timeout: attempt_timeout,
          max_cookies: max_cookies
        } = opts
      )
      when is_reference(incarnation) and is_reference(revision) and is_integer(max_body) and
             is_integer(attempt_timeout) and is_integer(max_cookies) do
    opts
  end

  def assign_reference_defaults(opts), do: assign_defaults(opts)

  @execution_runtime_keys [
    :execution_lease,
    :crawler_deadline,
    :scheduler_claim,
    :prepared_request
  ]

  @resource_transient_keys [
    :body_resource,
    :page_resource,
    :css_obligation_receipt,
    :return_reservation,
    :return_workspace
  ]

  @analysis_transient_keys [
    :analysis,
    :interpretation,
    :document_styles,
    :css_tokens,
    :css_references,
    :source_region
  ]

  @execution_transient_keys @execution_runtime_keys ++
                              @resource_transient_keys ++
                              [
                                :crawler_ingress,
                                :scheduler_mode,
                                :scheduler_kind,
                                :target_handle,
                                :representation_id,
                                :cookie_proof,
                                :analysis,
                                :interpretation,
                                :source_revision,
                                :source_entity_bytes,
                                :credit_resumed,
                                :queue_admission_caller
                              ]

  @response_transient_keys [
    :alias_url,
    :alias_created,
    :alias_candidate,
    :headers,
    :content_type,
    :cookie_navigation,
    :referrer_url,
    :robots_nofollow,
    :before_publish,
    :json_span,
    :css_revision
  ]

  @dispatch_transient_keys @response_transient_keys ++
                             [
                               :analysis,
                               :interpretation,
                               :prepared_request,
                               :execution_lease,
                               :crawler_deadline,
                               :css_obligation_receipt,
                               :credit_resumed
                             ]

  @retained_alias_transient_keys @analysis_transient_keys ++
                                   @resource_transient_keys ++
                                   [:prepared_request, :cookie_proof]

  @page_metadata_transient_keys @execution_runtime_keys ++
                                  @analysis_transient_keys ++
                                  [
                                    :scheduler_mode,
                                    :cookie_proof,
                                    :req_options,
                                    :modifier,
                                    :retrier,
                                    :return_reservation,
                                    :return_workspace,
                                    :before_publish,
                                    :credit_resumed
                                  ]

  @export_dispatch_transient_keys @execution_runtime_keys ++
                                    @resource_transient_keys ++
                                    [
                                      :scheduler_mode,
                                      :scheduler_kind,
                                      :analysis,
                                      :interpretation,
                                      :headers,
                                      :content_type,
                                      :css_tokens,
                                      :css_references,
                                      :document_styles,
                                      :before_publish,
                                      :source_revision,
                                      :source_entity_bytes
                                    ]

  @interpretation_transient_keys [
    :target_handle,
    :source_revision,
    :body_resource,
    :page_resource,
    :css_obligation_receipt,
    :cookie_proof,
    :scheduler_claim,
    :url,
    :scope,
    :generation,
    :queue,
    :queue_owner,
    :queue_name,
    :force,
    :execution_lease,
    :crawler_deadline,
    :run_deadline,
    :deadline,
    :modifier,
    :req_options,
    :user_agent,
    :site,
    :credentials,
    :cookie_site,
    :cookie_navigation,
    :retrier,
    :workers,
    :interval,
    :timeout,
    :attempt_timeout,
    :run_timeout
  ]

  @doc false
  def default_keys do
    @default_option_keys ++
      Crawler.Limits.keys() ++
      Map.keys(Crawler.Cookies.limits())
  end

  @doc false
  def strip_execution(opts), do: Map.drop(opts, @execution_transient_keys)

  @doc false
  def strip_dispatch(opts), do: Map.drop(opts, @dispatch_transient_keys)

  @doc false
  def strip_retained_alias(opts), do: Map.drop(opts, @retained_alias_transient_keys)

  @doc false
  def strip_page_metadata(opts), do: Map.drop(opts, @page_metadata_transient_keys)

  @doc false
  def strip_export_dispatch(opts), do: Map.drop(opts, @export_dispatch_transient_keys)

  @doc false
  def strip_css_runner(opts), do: Map.drop(opts, @execution_runtime_keys)

  @doc false
  def strip_interpretation(opts), do: Map.drop(opts, @interpretation_transient_keys)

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

  defp scope(%{scope: scope}, _env), do: scope
  defp scope(%{generation: {_incarnation, scope, _revision}}, _env), do: scope
  defp scope(_opts, env), do: Map.get(env, :scope, @scope)

  defp scope(opts), do: scope(opts, %{scope: Application.get_env(:crawler, :scope, @scope)})

  defp validate_booleans!(opts) do
    for key <- [:allow_private_hosts, :allow_unpinned_transport] do
      unless is_boolean(Map.get(opts, key)) do
        raise ArgumentError, "#{inspect(key)} must be a boolean, got: #{inspect(opts[key])}"
      end
    end

    opts
  end
end

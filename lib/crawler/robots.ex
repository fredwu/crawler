defmodule Crawler.Robots do
  @moduledoc false

  alias Crawler.Fetcher.Requester
  alias Crawler.Robots.Rules
  alias Crawler.Site
  alias Crawler.Sitemap
  alias Crawler.Store
  alias Crawler.Store.Retained

  @initial_body 65_536
  # A cached failure's map entry, expiry, and receipt records.
  @failure_overhead 1_024

  def permitted_result(opts) do
    opts = opts |> Map.new() |> Crawler.Options.assign_defaults()

    cond do
      opts[:respect_robots] == false ->
        {:ok, true}

      opts[:robots_fetch] == true ->
        {:ok, true}

      is_reference(opts[:execution_lease]) ->
        permitted_owned(opts)

      true ->
        opts = if opts[:deadline], do: Map.put(opts, :crawler_deadline, opts.deadline), else: opts
        Crawler.Execution.run(opts, &permitted_owned/1)
    end
  end

  defp permitted_owned(opts) do
    case load(opts) do
      {:error, _} = error -> error
      rules -> {:ok, Rules.allowed?(rules, opts[:url], opts[:user_agent])}
    end
  end

  def parse_result(body, opts) when is_binary(body) do
    store = Process.whereis(Store)

    with :ok <- Crawler.Deadline.check(opts.crawler_deadline),
         true <- String.valid?(body) || {:error, :invalid_robots_encoding},
         {:ok, lines} <- count_rule_lines(body, 0, 1, opts),
         cost = 4096 + 32 * byte_size(body) + 8192 * lines,
         true <- cost <= opts.max_analysis_bytes || {:error, {:limit, :max_analysis_bytes}},
         {:ok, receipt} <- Store.reserve_resource(opts, :analysis, cost, store) do
      rules = body |> Rules.parse() |> detach_rules() |> Rules.compile(opts[:user_agent])

      with {:ok, bytes} <- Retained.bytes(rules, cost),
           :ok <- Store.commit_resource(receipt, bytes) do
        {:ok, rules, receipt}
      else
        error ->
          release_store_receipt(opts, receipt, store)
          error
      end
    end
  end

  defp count_rule_lines(body, offset, count, opts) do
    remaining = byte_size(body) - offset

    cond do
      count > opts.max_control_entries ->
        {:error, {:limit, :max_control_entries}}

      true ->
        find_rule_line(body, offset, count, opts, remaining)
    end
  end

  defp find_rule_line(body, offset, count, opts, remaining) do
    case :binary.match(body, ["\r", "\n"], scope: {offset, remaining}) do
      :nomatch ->
        if remaining <= opts.max_control_token_bytes,
          do: {:ok, count},
          else: {:error, {:limit, :max_control_token_bytes}}

      {at, _} ->
        count_next_rule_line(body, offset, count, opts, at)
    end
  end

  defp count_next_rule_line(body, offset, count, opts, at) do
    if at - offset > opts.max_control_token_bytes do
      {:error, {:limit, :max_control_token_bytes}}
    else
      skip =
        if :binary.at(body, at) == 13 and at + 1 < byte_size(body) and
             :binary.at(body, at + 1) == 10,
           do: 2,
           else: 1

      with :ok <- Crawler.Deadline.check(opts.crawler_deadline),
           do: count_rule_lines(body, at + skip, count + 1, opts)
    end
  end

  defp detach_rules(binary) when is_binary(binary), do: :binary.copy(binary)
  defp detach_rules(list) when is_list(list), do: Enum.map(list, &detach_rules/1)

  defp detach_rules(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, detach_rules(value)} end)

  defp detach_rules(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&detach_rules/1) |> List.to_tuple()

  defp detach_rules(term), do: term

  defp load(opts) do
    case Site.origin(opts[:url]) do
      nil -> Rules.allow_all()
      origin -> load_origin(opts, origin)
    end
  end

  defp load_origin(opts, origin) do
    case Store.claim_robots(
           opts[:scope],
           origin,
           opts[:generation],
           opts[:queue],
           opts[:user_agent],
           opts
         ) do
      {:ready, rules} -> rules
      :owner -> store_fetch(opts, origin)
      :retry -> load_origin(opts, origin)
      {:error, _} = error -> error
    end
  end

  defp store_fetch(opts, origin) do
    case fetch(opts, origin) do
      {:cache, rules, receipt} ->
        finish_fetch(opts, origin, rules, receipt)

      {:error, reason} = error ->
        result =
          case reason do
            {kind, _} when kind in [:limit, :deadline] -> error
            _ -> Rules.disallow_all()
          end

        Store.forget_robots(opts[:scope], origin, result, opts[:generation], opts[:queue])
        error

      {:temporary, rules} ->
        cache_failure(opts, origin, rules)

      # A local failure says nothing about the origin, so the next page asks again.
      {:local, rules} ->
        forget(opts, origin, rules)
    end
  end

  defp finish_fetch(opts, origin, rules, receipt) do
    case Store.finish_robots(
           opts[:scope],
           origin,
           rules,
           opts[:generation],
           opts[:queue],
           %{robots_receipt: receipt}
         ) do
      :ok ->
        with :ok <- follow_site_sitemaps(opts, origin, rules), do: rules

      error ->
        release_store_receipt(opts, receipt, Process.whereis(Store))
        error
    end
  end

  # A failure that the Store cannot pay to keep is not kept.
  defp cache_failure(opts, origin, rules) do
    store = Process.whereis(Store)

    with {:ok, bytes} <- Retained.bytes({origin, rules}, opts.max_analysis_bytes),
         bytes = bytes + @failure_overhead,
         {:ok, receipt} <- Store.reserve_resource(opts, :analysis, bytes, store) do
      with :ok <- Store.commit_resource(receipt, bytes),
           :ok <-
             Store.cache_robots_failure(
               opts[:scope],
               origin,
               rules,
               opts[:generation],
               opts[:queue],
               %{ttl: opts.robots_failure_ttl, receipt: receipt}
             ) do
        rules
      else
        _ ->
          release_store_receipt(opts, receipt, store)
          forget(opts, origin, rules)
      end
    else
      _ -> forget(opts, origin, rules)
    end
  end

  defp forget(opts, origin, rules) do
    Store.forget_robots(opts[:scope], origin, rules, opts[:generation], opts[:queue])
    rules
  end

  defp follow_site_sitemaps(opts, origin, rules) do
    if origin == Site.origin(opts[:site] || opts[:url]),
      do: Sitemap.follow(opts, origin, rules),
      else: :ok
  end

  defp fetch(opts, origin) do
    robots_opts =
      opts
      |> Map.put(:url, origin <> "/robots.txt")
      |> Map.put(:robots_fetch, true)
      |> Map.put(:cookie_navigation, false)
      |> Map.put(:respect_robots, false)
      |> Map.delete(:credentials)
      |> Map.delete(:page_open)

    funded = min(opts.max_body, @initial_body)

    # The body funds its credit as it arrives, like a page body; only the
    # first bytes are reserved before the request.
    with {:ok, response_receipt} <-
           Store.reserve_resource(robots_opts, :response, funded + 16_384) do
      result = fetch_with_receipt(robots_opts, opts, response_receipt, funded)
      Store.release_resources(robots_opts, [response_receipt])
      result
    end
  end

  defp fetch_with_receipt(robots_opts, opts, response_receipt, funded) do
    with :ok <- Store.account_control_document(robots_opts),
         {:ok, prepared} <- Requester.prepare(robots_opts) do
      context =
        Map.merge(robots_opts, %{
          control_accounting: true,
          body_receipt: response_receipt,
          body_funded: funded
        })

      handle_fetch_result(
        Requester.send_traced(prepared, context),
        robots_opts,
        opts,
        response_receipt,
        funded
      )
    end
  end

  defp handle_fetch_result(
         {{:ok, %{status: status, body: body} = response}, _transported?},
         robots_opts,
         opts,
         response_receipt,
         funded
       ) do
    capacity = Req.Response.get_private(response, :crawler_body_funded, funded) + 16_384

    with {:ok, bytes} <- Retained.bytes({body, response.headers}, opts.max_body + 16_384),
         :ok <- fit_receipt(robots_opts, response_receipt, capacity, bytes),
         :ok <- Store.commit_resource(response_receipt, bytes) do
      cond do
        status in 200..299 and is_binary(body) -> cache_rules(body, robots_opts)
        status in 400..499 -> cache_rules("", robots_opts)
        true -> {:temporary, Rules.disallow_all()}
      end
    end
  end

  defp handle_fetch_result(
         {{:error, {kind, _detail}} = error, _transported?},
         _robots_opts,
         _opts,
         _response_receipt,
         _funded
       )
       when kind in [:deadline, :limit],
       do: error

  defp handle_fetch_result(
         {{:error, :stale} = error, _transported?},
         _robots_opts,
         _opts,
         _response_receipt,
         _funded
       ),
       do: error

  defp handle_fetch_result(
         {{:error, reason}, transported?},
         _robots_opts,
         _opts,
         _response_receipt,
         _funded
       ) do
    remote? = remote?(reason, transported?)
    {if(remote?, do: :temporary, else: :local), Rules.disallow_all()}
  end

  # Failures that the origin or the path to it caused. A step can return the
  # same exceptions as the adapter, without asking the origin.
  defp remote?({:encoding, _name}, _transported?), do: true
  defp remote?({:redirect_rejected, _url}, _transported?), do: true

  defp remote?({:transport, %module{}}, transported?),
    do:
      transported? and
        module in [Req.TransportError, Req.HTTPError, Req.TooManyRedirectsError]

  defp remote?(_reason, _transported?), do: false

  defp fit_receipt(_opts, _receipt, capacity, bytes) when bytes <= capacity, do: :ok

  defp fit_receipt(opts, receipt, _capacity, bytes),
    do: Store.extend_resource(opts, receipt, bytes)

  defp cache_rules(body, opts) do
    case parse_result(body, opts) do
      {:ok, rules, receipt} -> {:cache, rules, receipt}
      {:error, :invalid_robots_encoding} -> {:temporary, Rules.disallow_all()}
      {:error, _} = error -> error
    end
  end

  defp release_store_receipt(opts, receipt, store) when is_pid(store),
    do: Store.release_resources(opts, [{receipt, store}, receipt])

  defp release_store_receipt(opts, receipt, _store),
    do: Store.release_resources(opts, [receipt])
end

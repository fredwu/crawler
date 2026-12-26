defmodule Crawler.Fetcher.Pipeline do
  @moduledoc false

  alias Crawler.Analysis
  alias Crawler.Analysis.Budget
  alias Crawler.Charset
  alias Crawler.Deadline
  alias Crawler.Export.StagedIO
  alias Crawler.Limits
  alias Crawler.MediaType
  alias Crawler.Parser
  alias Crawler.Parser.CssSheets
  alias Crawler.Parser.Guarder
  alias Crawler.Store
  alias Crawler.Store.DecodedSource
  alias Crawler.Store.Retained

  @measure_workspace 98_304

  # Release entries for an unpublished reservation that Store and this process hold.
  def reservation(receipt), do: [{receipt, Process.whereis(Store)}, receipt]

  # What the execution has done when it waits. A callback that has had its page has
  # done what the fetch does not know. A page is stored once for its response, so the
  # job can run again with that one, until its stylesheets are registered.
  def restartable(opts, point) do
    restart? = opts[:scheduler_kind] == :fetch and not Process.get(:crawler_fetched, false)
    Map.put(opts, :credit_restart, if(restart?, do: point))
  end

  def restart_stored(%{url: url, referrer_url: url} = opts),
    do: restartable(opts, :source).credit_restart

  def restart_stored(_opts), do: nil

  def key_bound(opts) do
    workspace = DecodedSource.context_workspace()
    credit = %{retained: [], backing: [opts.body_resource], unavailable: 0}

    # The workspace stays held until the page metadata is funded.
    with_workspace(opts, credit, workspace, fn _funding, [receipt] ->
      with {:ok, bytes} <-
             DecodedSource.context_bytes(
               Map.take(opts, [:content_type, :headers]),
               Limits.decoded_context(opts),
               %{retained_bytes: 0, workspace_bytes: workspace}
             ) do
        type_bytes = if is_binary(opts[:content_type]), do: byte_size(opts.content_type), else: 0
        bound = 1_088 + 256 * type_bytes + max(type_bytes, 9) + 3 * bytes

        if bound <= opts.max_retained_bytes,
          do: {:consumed, {:ok, bound, receipt}},
          else: {:error, {:limit, :max_retained_bytes}}
      end
    end)
  end

  def retain_page_metadata(body, final, %{execution_lease: _} = opts, release) do
    metadata =
      opts |> Store.page_metadata() |> Map.merge(%{referrer_url: final, alias_url: final})

    case Retained.bytes(
           if(opts[:body_resource], do: metadata, else: {body, metadata}),
           opts.max_analysis_bytes
         ) do
      {:ok, bytes} ->
        with {:ok, receipt} <- Store.fund_copy(opts, :source, bytes, nil, release),
             do: {:ok, Map.put(opts, :page_resource, receipt)}

      error ->
        Store.release_resources(opts, release)
        error
    end
  end

  def retain_page_metadata(_body, _final, opts, release) do
    Store.release_resources(opts, release)
    {:ok, opts}
  end

  def decode_page(body, opts, bound, decoded?) do
    budget = Budget.new(Limits.analysis(opts))

    pipeline = %{
      retained: [],
      backing: [opts.body_resource],
      unavailable: 0,
      budget: budget,
      decoder_seed: nil,
      decoded?: decoded?,
      key_bound: bound,
      lexical: nil,
      restart: opts.credit_restart
    }

    if analysis_required?(opts) do
      with {:ok, result, budget} <- acquire_lexical(opts, pipeline),
           do: lexical_source(result, body, opts, %{pipeline | budget: budget})
    else
      decoded_source(body, opts, pipeline)
    end
  end

  def prepare_page(body, opts, pipeline) do
    if analysis_required?(opts) do
      options = Map.merge(opts, Limits.analysis(opts))

      with {:ok, analysis, pipeline} <- lexical_analysis(body, options, pipeline) do
        prepare_analysis(body, opts, analysis, pipeline)
      end
    else
      with {:ok, prepared} <- Parser.prepare_for_parse(body, opts),
           do: {:ok, prepared, page_credit(opts, pipeline)}
    end
  end

  defp waiting(opts, %{restart: restart}), do: Map.put(opts, :credit_restart, restart)
  defp waiting(opts, _credit), do: opts

  defp prepare_analysis(body, opts, nil, pipeline),
    do: {:ok, Parser.opaque(body, opts), page_credit(opts, pipeline)}

  defp prepare_analysis(body, opts, analysis, pipeline) do
    bytes = byte_size(body)
    tokens = analysis.budget.retained - analysis.allocation.seed.retained
    page_kind = kind(opts)
    references = {:collection, page_kind, max(tokens, 0)}

    with {:ok, receipt, seed, groups, pipeline} <-
           collect(opts, analysis.budget, pipeline, [], {bytes, page_kind}, fn budget ->
             Analysis.css_groups_result(%{analysis | budget: budget}, opts)
           end),
         commit = {:commit, receipt, groups.budget.retained - seed.retained},
         pipeline = %{pipeline | retained: pipeline.retained ++ [receipt]},
         {:ok, context, prefix} <-
           stylesheet_context(groups.groups, waiting(opts, pipeline), commit),
         pipeline = if(prefix == [], do: %{pipeline | restart: nil}, else: pipeline),
         {:ok, receipt, seed, prepared, pipeline} <-
           collect(opts, groups.budget, pipeline, prefix, {bytes, references}, fn budget ->
             Parser.prepare_collection(analysis, opts, context, %{groups | budget: budget})
           end),
         :ok <-
           Store.commit_resource(receipt, prepared.collection.budget.retained - seed.retained) do
      {:ok, prepared, page_credit(opts, %{pipeline | retained: pipeline.retained ++ [receipt]})}
    end
  end

  # Runs one collection step on a share of the budget that usually suffices.
  # `prefix` belongs to the first reservation only.
  defp collect(opts, whole, pipeline, prefix, {bytes, kind}, build) do
    Budget.with_estimate(whole, bytes, kind, fn budget, attempt, restore ->
      prefix = if attempt == 1, do: prefix, else: []

      with {:ok, receipt, seed, pipeline} <-
             reserve_analysis(opts, budget, pipeline, attempt, prefix) do
        handle_collect_result(build.(seed), opts, receipt, seed, pipeline, restore)
      end
    end)
  end

  defp handle_collect_result({:ok, result}, _opts, receipt, seed, pipeline, restore) do
    {:ok, receipt, restore.(seed), restore_result(result, restore), pipeline}
  end

  defp handle_collect_result(error, opts, receipt, _seed, _pipeline, _restore) do
    Store.release_resources(opts, reservation(receipt))
    error
  end

  defp kind(%{content_type: type}) do
    cond do
      MediaType.html?(type) -> :page
      MediaType.css?(type) -> :style
      MediaType.javascript?(type) -> :script
      true -> :markup
    end
  end

  defp restore_result(%{collection: collection, css_collection: css} = prepared, restore) do
    %{
      prepared
      | collection: restore_result(collection, restore),
        css_collection: restore_result(css, restore)
    }
  end

  defp restore_result(%{budget: budget} = result, restore),
    do: %{result | budget: restore.(budget)}

  # The analysis keeps the budget that it started from, for its cached copies.
  defp restore_analysis(%{allocation: allocation} = analysis, restore) do
    allocation = %{allocation | seed: restore.(allocation.seed)}
    %{analysis | budget: restore.(analysis.budget), allocation: allocation}
  end

  defp analysis_required?(opts) do
    opts[:fetch_kind] in [:manifest, :speculation_rules, :source_map] or
      Guarder.pass?(opts) or
      (opts[:html_tag] == "a" and
         (MediaType.feed?(opts[:content_type]) or MediaType.xml?(opts[:content_type])))
  end

  defp page_credit(opts, pipeline) do
    %{
      retained: pipeline.retained,
      backing: pipeline.backing,
      unavailable: pipeline.unavailable,
      reservation: opts[:return_reservation]
    }
  end

  # Without stylesheet groups no work separates the commit from the next
  # reservation, so they share one Store turn.
  defp stylesheet_context([], _opts, commit), do: {:ok, %{}, [commit]}

  defp stylesheet_context(groups, opts, {:commit, receipt, bytes}) do
    with :ok <- Store.commit_resource(receipt, bytes),
         {:ok, context} <- CssSheets.resolve_groups(opts, groups),
         do: {:ok, context, []}
  end

  defp acquire_lexical(opts, pipeline) do
    result =
      with_workspace(
        opts,
        pipeline,
        pipeline.key_bound,
        fn _funding, [workspace, measure] ->
          key_acquire_frame(opts, pipeline.budget, %{measure: measure, release: [workspace]})
        end,
        extra: [@measure_workspace]
      )

    with {:ok, acquired, budget} <- result,
         {:ok, budget} <- Budget.refund(budget, budget.retained - pipeline.budget.retained) do
      handle_lexical_acquisition(acquired, opts, %{pipeline | budget: budget})
    end
  end

  defp handle_lexical_acquisition({:waiting, _attempt}, opts, pipeline) do
    with :ok <- await_source(opts, :crawler_source_cache),
         do: acquire_lexical(opts, pipeline)
  end

  defp handle_lexical_acquisition({:error, _} = error, _opts, _pipeline), do: error
  defp handle_lexical_acquisition(other, _opts, pipeline), do: {:ok, other, pipeline.budget}

  defp decode_share(body, opts, pipeline, attempt, restore) do
    available = Budget.available(pipeline.budget)

    with {:ok, receipt, capacity} <-
           reserve_staged(opts, pipeline, :response, available, attempt, false) do
      # Without a type nothing is converted.
      opts = if pipeline.decoded?, do: %{opts | content_type: nil}, else: opts

      with {:ok, seed} <- Budget.charge(pipeline.budget, available - capacity),
           {:ok, decoded, budget, ownership} <- Charset.decode_owned_result(body, opts, seed) do
        {:ok, receipt, restore.(seed), {decoded, restore.(budget), ownership}}
      else
        error ->
          Store.release_resources(opts, reservation(receipt))
          error
      end
    end
  end

  defp key_acquire_frame(opts, budget, held) do
    with :ok <- Deadline.check(opts.crawler_deadline),
         {:ok, key, budget} <- Analysis.lexical_key_result(opts, budget),
         do: {:consumed, {:ok, Store.acquire_analysis(opts, key, make_ref(), held), budget}}
  end

  defp lexical_source({:compute, token}, body, opts, pipeline) do
    decoded_source(body, opts, %{pipeline | lexical: {:compute, token}})
  end

  defp lexical_source({:cached, analysis, credit}, _body, opts, pipeline) do
    pipeline = %{
      pipeline
      | retained: credit.retained,
        backing: credit.backing,
        decoder_seed: analysis.allocation.seed,
        unavailable: credit.unavailable,
        lexical: {:cached, analysis}
    }

    {:ok, analysis.regions[analysis.root].source,
     Map.put(opts, :body_resource, hd(credit.backing)), pipeline}
  end

  defp decoded_source(body, opts, pipeline) do
    with :ok <- Deadline.check(opts.crawler_deadline) do
      opts
      |> Store.acquire_decoded(make_ref())
      |> handle_decoded_acquisition(body, opts, pipeline)
    end
  end

  defp handle_decoded_acquisition({:decode, token}, body, opts, pipeline) do
    decode_source(body, opts, pipeline, token)
  end

  defp handle_decoded_acquisition({:decoded, root}, _body, opts, pipeline) do
    with {:ok, budget} <- historical_seed(root.decoder_seed, pipeline.budget) do
      pipeline = %{
        pipeline
        | budget: budget,
          backing: root.credit.backing,
          decoder_seed: root.decoder_seed,
          unavailable: budget.retained
      }

      {:ok, root.body, Map.put(opts, :body_resource, hd(root.credit.backing)), pipeline}
    end
  end

  defp handle_decoded_acquisition({:waiting, _attempt}, body, opts, pipeline) do
    with :ok <- await_source(opts, :crawler_decoded_source),
         do: decoded_source(body, opts, pipeline)
  end

  defp handle_decoded_acquisition({:error, _} = error, _body, _opts, _pipeline), do: error

  defp decode_source(body, opts, pipeline, token) do
    text? = Charset.textual?(opts[:content_type]) and not pipeline.decoded?
    kind = if text?, do: :text, else: :opaque

    decoded =
      Budget.with_estimate(pipeline.budget, byte_size(body), kind, fn budget, attempt, restore ->
        decode_share(body, opts, %{pipeline | budget: budget}, attempt, restore)
      end)

    with {:ok, receipt, seed, {decoded, budget, ownership}} <- decoded do
      publish_decoded_source(opts, pipeline, token, receipt, seed, decoded, budget, ownership)
    end
  end

  defp publish_decoded_source(opts, pipeline, token, receipt, seed, decoded, budget, ownership) do
    copy = if ownership == :retained, do: 128 + min(byte_size(decoded), 64), else: 0
    commit = {:commit_response, receipt, max(budget.retained - seed.retained, copy), copy}
    backing = if ownership == :borrowed, do: opts.body_resource, else: receipt
    hold = if ownership == :borrowed, do: reservation(receipt), else: []

    # Backing has its own receipt; preserve the decoder charge as the semantic floor.
    decoded_pipeline = %{
      pipeline
      | budget: budget,
        decoder_seed: budget,
        backing: [backing],
        unavailable: budget.retained
    }

    result =
      with_workspace(
        opts,
        decoded_pipeline,
        publication_workspace(token),
        fn
          _funding, _receipts when token == nil ->
            :ok

          _funding, [workspace, context, measure | held] ->
            {:consumed,
             Store.publish_decoded(
               opts,
               token,
               decoded,
               %{budget: budget, unavailable: seed.retained},
               ownership,
               %{context: context, measure: measure, release: [workspace | held]}
             )}
        end,
        prefix: [commit],
        extra: if(token, do: [DecodedSource.context_workspace(), @measure_workspace], else: []),
        hold: hold
      )

    with :ok <- result,
         do: {:ok, decoded, Map.put(opts, :body_resource, backing), decoded_pipeline}
  end

  defp lexical_analysis(_body, opts, %{lexical: {:cached, cached}} = pipeline) do
    with {:ok, seed} <- historical_seed(cached.allocation.seed, pipeline.budget),
         {:ok, analysis} <-
           with_workspace(opts, pipeline, pipeline.key_bound + Budget.cost(:context), fn _, _ ->
             Analysis.cached_result(cached, opts, seed)
           end) do
      pipeline = %{pipeline | budget: analysis.budget, unavailable: seed.retained}

      with_workspace(opts, pipeline, 0, fn funding, _receipts ->
        if funding.retained_capacity >= analysis.budget.retained - seed.retained,
          do: {:ok, analysis, pipeline},
          else: {:error, {:limit, :receipt_capacity}}
      end)
    end
  end

  defp lexical_analysis(body, opts, %{lexical: {:compute, token}} = pipeline) do
    case lexical_candidate(body, opts, pipeline) do
      :copy ->
        {:ok, nil, pipeline}

      {:ok, receipt, seed, analysis, pipeline} ->
        publish_analysis(opts, token, receipt, seed, analysis, pipeline)

      error ->
        error
    end
  end

  defp lexical_candidate(body, opts, pipeline) do
    Budget.with_estimate(pipeline.budget, byte_size(body), kind(opts), fn budget,
                                                                          attempt,
                                                                          restore ->
      with {:ok, receipt, seed, pipeline} <- reserve_analysis(opts, budget, pipeline, attempt) do
        body
        |> Analysis.analyze_page(opts, seed)
        |> candidate(opts, receipt, seed, pipeline, restore)
      end
    end)
  end

  defp candidate({:ok, analysis}, _opts, receipt, seed, pipeline, restore),
    do: {:ok, receipt, restore.(seed), restore_analysis(analysis, restore), pipeline}

  defp candidate(error, opts, receipt, _seed, _pipeline, _restore) do
    Store.release_resources(opts, reservation(receipt))

    if error == {:error, :invalid_json} and opts.fetch_kind == :source_map,
      do: :copy,
      else: error
  end

  defp publish_analysis(opts, token, receipt, seed, analysis, pipeline) do
    commit = {:commit, receipt, analysis.budget.retained - seed.retained}
    pipeline = %{pipeline | retained: [receipt], budget: analysis.budget}

    with :ok <-
           with_workspace(
             opts,
             pipeline,
             publication_workspace(token),
             fn
               _funding, _receipts when token == nil ->
                 :ok

               _funding, [workspace, measure] ->
                 {:consumed,
                  Store.publish_analysis(opts, token, analysis, :borrowed, %{
                    measure: measure,
                    release: [workspace]
                  })}
             end,
             prefix: [commit],
             extra: if(token, do: [@measure_workspace], else: [])
           ),
         do: {:ok, analysis, pipeline}
  end

  defp reserve_analysis(opts, budget, pipeline, attempt, prefix \\ []) do
    available = Budget.available(budget)

    with {:ok, receipt, capacity} <-
           reserve_staged(opts, pipeline, :analysis, available, attempt, true, prefix) do
      case Budget.charge(budget, available - capacity) do
        {:ok, budget} ->
          pipeline = %{pipeline | unavailable: pipeline.unavailable + available - capacity}
          {:ok, receipt, budget, pipeline}

        error ->
          Store.release_resources(opts, reservation(receipt))
          error
      end
    end
  end

  # Reserves up to `maximum` of Store-held `kind` credit, or all of it, and checks the
  # pipeline funding with that reservation as its overlap, in one Store turn. With
  # `shortfall?`, the unreserved part counts as unavailable.
  defp reserve_staged(opts, pipeline, kind, maximum, attempt, shortfall?, prefix \\ []) do
    offset = length(prefix)
    op = if attempt in [1, :last], do: :reserve_up_to, else: :reserve

    unavailable =
      if shortfall? and op == :reserve_up_to,
        do: {:shortfall, pipeline.unavailable, maximum, offset},
        else: pipeline.unavailable

    ops =
      prefix ++
        [
          {op, kind, maximum, Process.whereis(Store)},
          {:funding, %{credit(pipeline, {:op, offset}) | unavailable: unavailable}}
        ]

    with {:ok, results} <- Store.resources(waiting(opts, pipeline), ops) do
      [reserved, funding] = Enum.drop(results, offset)
      {receipt, capacity} = if(op == :reserve, do: {reserved, maximum}, else: reserved)

      case StagedIO.authorized(funding, capacity) do
        :ok ->
          {:ok, receipt, capacity}

        error ->
          Store.release_resources(opts, reservation(receipt))
          error
      end
    end
  end

  defp historical_seed(history, current) do
    # The current branch contains only refunded key preflight and an unavailable baseline.
    if current.scratch == 0 and Enum.all?(current.counts, fn {_key, count} -> count == 0 end) do
      retained = max(history.retained, current.retained)
      peak = max(retained, max(history.peak, current.peak))
      seed = %{history | limit: current.limit, caps: current.caps, retained: retained, peak: peak}

      if retained <= seed.limit and peak <= seed.limit,
        do: {:ok, seed},
        else: {:error, {:limit, :analysis_bytes}}
    else
      {:error, :invalid_budget_continuation}
    end
  end

  defp publication_workspace(nil), do: 0
  defp publication_workspace(_token), do: DecodedSource.context_workspace()

  # Reserves a `bytes` scratch workspace and checks the pipeline funding with it,
  # in one Store turn that first applies `:prefix` and also reserves the
  # `:extra` scratch workspaces. `callback.(funding, receipts)` receives the
  # workspace, the extra receipts, and the `:hold` release entries. It returns
  # `{:consumed, result}` when it took over all of them; otherwise they are
  # released here.
  defp with_workspace(opts, pipeline, bytes, callback, options \\ []) do
    prefix = Keyword.get(options, :prefix, [])
    hold = Keyword.get(options, :hold, [])

    ops =
      prefix ++
        [
          {:reserve, :scratch, bytes, self()},
          {:funding, credit(pipeline, {:op, length(prefix)})}
          | Enum.map(Keyword.get(options, :extra, []), &{:reserve, :scratch, &1, self()})
        ]

    case Store.resources(waiting(opts, pipeline), ops) do
      {:ok, results} ->
        [workspace, funding | extra] = Enum.drop(results, length(prefix))
        run_workspace(opts, funding, bytes, [workspace | extra] ++ hold, callback)

      error ->
        Store.release_resources(opts, hold)
        error
    end
  end

  defp run_workspace(opts, funding, bytes, receipts, callback) do
    result =
      try do
        with :ok <- StagedIO.authorized(funding, bytes), do: callback.(funding, receipts)
      catch
        kind, reason ->
          Store.release_resources(opts, receipts)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case result do
      {:consumed, result} ->
        result

      result ->
        Store.release_resources(opts, receipts)
        result
    end
  end

  defp credit(pipeline, overlap) do
    %{
      retained: pipeline.retained,
      backing: pipeline.backing,
      overlap: overlap,
      unavailable: pipeline.unavailable
    }
  end

  defp await_source(opts, kind) do
    source = opts.source_revision
    target = opts.target_handle
    lease = opts.execution_lease

    receive do
      {^kind, ^source, ^target, ^lease, reason} when reason in [:ready, :retry] ->
        Deadline.check(opts.crawler_deadline)

      {^kind, ^source, ^target, ^lease, :retired} ->
        {:error, :source_retired}
    after
      Deadline.remaining(opts.crawler_deadline) ->
        {:error, {:deadline, opts.crawler_deadline.kind}}
    end
  end
end

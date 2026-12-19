defmodule Crawler.Parser.CssSheets do
  @moduledoc false

  use GenServer

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Occurrence
  alias Crawler.Deadline
  alias Crawler.Dispatcher
  alias Crawler.Execution
  alias Crawler.Limits
  alias Crawler.Parser.CssParser.Variables
  alias Crawler.Parser.CssSheets.Cache
  alias Crawler.Parser.CssSheets.Projection
  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.Store.Export
  alias Crawler.Store.Retained
  alias Crawler.Store.Server.Css

  defmodule Error do
    @moduledoc false
    defexception [:reason]
    @impl true
    def message(%{reason: reason}), do: "CSS settlement failed: #{inspect(reason)}"
  end

  @metadata_bytes 16_384
  @workspace_bytes 98_304
  @first_work 1_024
  # What the cache keeps of one registration, and of one result, beside their terms.
  @registration_bytes 1_536
  @result_bytes 512
  @short [:analysis_bytes, :max_retained_bytes, {:css_graph, :work}]
  # The result also pays for what its group keeps of registrations whose receipts end.
  @group_parts [:joined, :failed, :pending, :slots]
  # `Retained.bytes({term, opts})`, with the options measured once per call.
  @pair_bytes 24

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The pictures of `groups`, whose sheets join. In the mode `:refresh`, a sheet that a
  newer one has replaced does not come back.
  """
  def resolve_groups(opts, groups, mode \\ :resolve) do
    opts = normalize(opts)

    if is_nil(opts[:generation]) do
      local_groups(groups, Limits.validate!(opts))
    else
      Execution.run(opts, &resolve_managed_groups(&1, groups, mode))
    end
  end

  def settle(opts) do
    opts = normalize(opts)
    urls = [opts[:url], opts[:referrer_url]] |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if not is_nil(opts[:generation]) and server?() and urls != [] do
      result = Execution.run(opts, &settle_groups(&1, urls))

      case unwrap(result) do
        {:ok, urls} -> Enum.uniq(urls)
        {:error, :stale} -> []
        error -> error
      end
    else
      []
    end
  end

  def run_settlement(opts, group, _revision),
    do: described(opts, fn -> settle_described(opts, group) end)

  @doc false
  def dispatch_picture(url, opts) do
    occurrence = %Occurrence{
      id: {:css_picture, url},
      region: nil,
      value: url,
      url: url,
      element: "href",
      context: %{html_tag: "link", reference_tag: "link", page_open: false}
    }

    Dispatcher.dispatch(
      Occurrence.handler_element(occurrence),
      Occurrence.handler_options(occurrence, opts)
    )
  end

  defdelegate compute_result(snapshot, opts, budget), to: Projection

  defdelegate project_result(pictures, request, group, revision, budget), to: Projection

  @impl true
  def init(_opts), do: {:ok, Cache.initial_state()}

  @impl true
  def handle_call({:describe, opts, key}, _from, state),
    do: Cache.handle_describe(opts, key, state)

  def handle_call({:groups, opts}, _from, state), do: Cache.handle_groups(opts, state)

  def handle_call({:abort, opts, key, revision}, _from, state),
    do: Cache.handle_abort(opts, key, revision, state)

  @impl true
  def handle_info({:crawler_resource_delivery, receipt, lease, origin, ref, payload}, state),
    do: {:noreply, Cache.handle_delivery(receipt, lease, origin, ref, payload, state)}

  def handle_info({:crawler_resource_abandon, receipt, _lease}, state),
    do: {:noreply, Cache.handle_abandon(receipt, state)}

  def handle_info(:cleanup, state), do: {:noreply, Cache.handle_cleanup(state)}

  defp resolve_managed_groups(opts, groups, mode) do
    {restart, opts} = Map.pop(opts, :credit_restart)

    Enum.reduce_while(groups, {:ok, Projection.empty_context()}, fn group, {:ok, context} ->
      # Until the first group is registered, the job can run again.
      restart = if context.css_revision == [], do: restart

      case resolve_group(opts, group, mode, restart) do
        {:ok, resolved} -> {:cont, {:ok, Projection.merge_context(context, resolved)}}
        error -> {:halt, error}
      end
    end)
  end

  defp settle_groups(opts, urls) do
    with {:ok, keys} <- call({:groups, Cache.authority_options(opts)}) do
      Enum.reduce_while(keys, {:ok, []}, &settle_group(opts, urls, &1, &2))
    end
  end

  defp settle_group(opts, urls, key, {:ok, urls_found}) do
    group = %{style_group: elem(key, 2), source_revision: nil, sheets: [], failed: urls}

    case resolve_group(opts, group, :settle) do
      {:ok, context} ->
        extra =
          context.css_references
          |> Map.values()
          |> List.flatten()
          |> Enum.map(&Projection.resolve_picture/1)

        {:cont, {:ok, Enum.reject(extra, &is_nil/1) ++ urls_found}}

      error ->
        {:halt, error}
    end
  end

  # A sheet that joined the group after it was described made its snapshot larger than
  # the credit for it. Nothing was registered, and the credit has been released.
  defp described(opts, resolve) do
    with {:error, :css_group_grew} <- resolve.(),
         :ok <- Deadline.check(opts.crawler_deadline),
         do: described(opts, resolve)
  end

  defp settle_described(opts, group) do
    key = Cache.group_key(opts, group)

    with {:ok, descriptor} <- call({:describe, Cache.authority_options(opts), key}),
         {:ok, [receipt, {output, capacity}, workspace]} <-
           reserve(opts, descriptor.cache, [], descriptor.bytes) do
      deliver_settlement(opts, key, group, descriptor, receipt, output, capacity, workspace)
    end
  end

  defp deliver_settlement(opts, key, group, descriptor, receipt, output, capacity, workspace) do
    with {:ok, ref} <-
           Store.deliver_resource(
             receipt,
             descriptor.cache,
             {:snapshot, opts, key, receipt, output, :settle,
              %{snapshot: descriptor.bytes, output: capacity}}
           ) do
      settlement_reply(ref, opts, key, group)
    end
  after
    Store.release_resources(opts, [output, receipt, workspace])
  end

  # Reserves all that a resolution needs in one Store turn. The cache holds a grant
  # from the time that it is reserved, and only this execution can deliver it, so an
  # execution that waits for credit must not have made one. `facts` are reserved
  # first, then the snapshot, the output, and the workspace that measures it.
  #
  # The resolved output holds the snapshot plus at most 128 bytes per unit of
  # CSS work. Most groups need little work, so that much is reserved for it first.
  defp reserve(opts, cache, facts, snapshot) do
    output = snapshot + 128 * first_work(opts)

    result =
      Store.resources(
        opts,
        facts ++
          [
            {:reserve, :css_snapshot, snapshot, cache},
            {:reserve, :scratch, @workspace_bytes, self()},
            {:reserve_up_to, :scratch, output, cache}
          ]
      )

    case result do
      {:ok, receipts} ->
        {facts, [snapshot, workspace, output]} = Enum.split(receipts, length(facts))
        {:ok, facts ++ [snapshot, output, workspace]}

      error ->
        error
    end
  end

  defp first_work(opts), do: min(opts.max_css_work, @first_work)

  # Reserves what an analysis can take instead, up to what the budget can pay now.
  defp widen(snapshot, opts), do: renew(snapshot, opts, opts.max_analysis_bytes + @metadata_bytes)

  # The output was not delivered, so this execution waits for credit with no grant of
  # the cache. The caller has dropped what the former credit paid for.
  defp renew(snapshot, opts, bytes) do
    %{output_receipt: output, cache: cache} = snapshot
    :erlang.garbage_collect()
    Store.release_resources(opts, [{output, cache}, output])

    with {:ok, [{receipt, capacity}]} <-
           Store.resources(opts, [{:reserve_up_to, :scratch, bytes, cache}]),
         do: {:ok, %{snapshot | output_receipt: receipt, output_capacity: capacity}}
  end

  defp settlement_reply(ref, opts, key, group) do
    with {:ok, {:snapshot, snapshot}} <- await(ref, opts),
         do: settle_snapshot(snapshot, opts, key, group)
  end

  defp settle_snapshot(%{mode: :cached, revision: revision}, _opts, _key, _group),
    do: {:ok, revision}

  defp settle_snapshot(snapshot, opts, key, group) do
    with {:ok, :compute} <-
           Store.schedule_css(Cache.runner_options(opts), group, snapshot.revision) do
      case compute_and_commit(snapshot, opts, key) do
        {:ok, context} ->
          discover_settled_pictures(context, opts)
          {:ok, snapshot.revision}

        other ->
          other
      end
    end
  end

  defp discover_settled_pictures(context, opts) do
    unless Authority.export_managed?(opts[:scope], opts[:generation]) do
      context.css_references
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq_by(&{&1.token.value, &1.base_url})
      |> Enum.each(&discover_settled_picture(&1, opts))
    end
  end

  defp discover_settled_picture(picture, opts) do
    case Projection.resolve_picture(picture) do
      nil -> :ok
      url -> dispatch_picture(url, opts)
    end
  end

  defp resolve_group(opts, raw, mode, restart \\ nil),
    do: described(opts, fn -> resolve_described(opts, raw, mode, restart) end)

  defp resolve_described(opts, raw, mode, restart) do
    cache = Process.whereis(__MODULE__)

    with true <- is_pid(cache),
         {:ok, options_bytes} <- Retained.bytes(opts, opts.max_analysis_bytes),
         {:ok, raw_bytes} <- paired_bytes(raw, options_bytes, opts.max_analysis_bytes),
         facts_capacity = 2 * raw_bytes + @metadata_bytes,
         key = Cache.group_key(opts, raw.style_group),
         {:ok, obligation} <- obligation_bytes(opts, elem(key, 2)),
         {:ok, descriptor} <- call({:describe, Cache.authority_options(opts), key}),
         snapshot_capacity = descriptor.bytes + 2 * facts_capacity,
         {:ok, [facts, obligation, snapshot, {output, output_capacity}, workspace]} <-
           reserve(
             Map.put(opts, :credit_restart, restart),
             cache,
             [
               {:reserve, :css_facts, facts_capacity, cache},
               {:reserve, :css_facts, obligation, self()}
             ],
             snapshot_capacity
           ) do
      result =
        register_group(opts, raw, mode, key, cache, %{
          facts: facts,
          facts_capacity: facts_capacity,
          obligation: obligation,
          snapshot: snapshot,
          output: output,
          capacities: %{snapshot: snapshot_capacity, output: output_capacity}
        })

      unused = if match?({:ok, _}, result), do: [], else: [facts, output]
      Store.release_resources(opts, [obligation, snapshot, workspace | unused])
      result
    else
      false -> {:error, :css_cache_unavailable}
      error -> error
    end
  end

  # The message copies the options too, which the snapshot's receipt pays until the
  # cache has answered. The facts pay for what it keeps.
  defp register_group(opts, raw, mode, key, cache, credit) do
    with {:ok, prepared} <- Projection.prepare_group(raw, opts),
         {:ok, size} <- Retained.bytes(prepared, credit.facts_capacity - @registration_bytes),
         actual = size + @registration_bytes,
         :ok <- Store.commit_resource(credit.facts, actual),
         opts = Map.put(opts, :css_obligation_receipt, credit.obligation),
         prepared = Map.merge(prepared, %{bytes: actual, capacities: credit.capacities}),
         {:ok, ref} <-
           Store.deliver_resource(
             credit.facts,
             cache,
             {:register, opts, prepared, credit.snapshot, credit.output, mode}
           ) do
      await_resolution(ref, opts, key)
    end
  end

  # What the Store keeps of a group's revision, which it cannot refuse once the
  # cache has it: its record, and the export's. Until then the execution holds it.
  defp obligation_bytes(opts, group) do
    with {:ok, record} <- Css.record_bytes(Cache.runner_options(opts), opts.max_analysis_bytes),
         {:ok, export} <- invalidation_bytes(opts, group),
         do: {:ok, record + export}
  end

  defp invalidation_bytes(opts, group) do
    if Authority.export_managed?(opts[:scope], opts[:generation]),
      do: Export.invalidation_bytes(group, opts.max_analysis_bytes),
      else: {:ok, 0}
  end

  defp await_resolution(ref, opts, key) do
    case await(ref, opts) do
      {:ok, {:snapshot, %{mode: :cached} = snapshot}} ->
        funded_committed_context(snapshot, opts)

      {:ok, {:snapshot, snapshot}} ->
        schedule_snapshot(snapshot, opts, key)

      other ->
        other
    end
  end

  defp schedule_snapshot(snapshot, opts, key) do
    case Store.schedule_css(Cache.runner_options(opts), elem(key, 2), snapshot.revision) do
      {:ok, :compute} ->
        case compute_and_commit(snapshot, opts, key) do
          {:superseded, _latest} -> renewed_context(snapshot, opts)
          result -> result
        end

      {:ok, status} when status in [:queued, :settled] ->
        funded_committed_context(snapshot, opts)

      error ->
        error
    end
  end

  # The cache took the output's credit for a result that it did not keep.
  defp renewed_context(snapshot, opts) do
    with {:ok, snapshot} <- renew(snapshot, opts, snapshot.output_capacity),
         do: funded_committed_context(snapshot, opts)
  end

  # The workspace that the resolution reserved pays for the measure.
  defp funded_committed_context(snapshot, opts) do
    with {:ok, snapshot, context, bytes} <- funded(snapshot, opts, &committed_context(&1, opts)),
         :ok <- Store.commit_resource(snapshot.output_receipt, bytes + @metadata_bytes),
         do: {:ok, context}
  end

  # Work that the output's credit cannot pay is not done before it is reserved, and what
  # is larger than it is dropped before more is.
  defp funded_result(snapshot, opts) do
    first = %{opts | max_css_work: first_work(opts)}

    with {:ok, snapshot, result, _bytes} <-
           funded(snapshot, opts, fn
             ^snapshot -> compute(snapshot, first)
             snapshot -> compute(snapshot, opts)
           end),
         do: {:ok, snapshot, result}
  end

  defp funded(snapshot, opts, compute) do
    with {:short, _limit} <- paid(snapshot, compute),
         {:ok, snapshot} <- widen(snapshot, opts) do
      case paid(snapshot, compute) do
        {:short, limit} -> {:error, {:limit, final_limit(snapshot, opts, limit)}}
        result -> result
      end
    end
  end

  # The result of a computation that stays within the output's credit, as it is kept.
  defp paid(snapshot, compute) do
    with {:ok, result} <- compute.(snapshot),
         {:ok, bytes} <- Retained.bytes(result, snapshot.output_capacity - @metadata_bytes) do
      {:ok, snapshot, result, bytes}
    else
      {:error, {:limit, limit}} when limit in @short -> {:short, limit}
      error -> error
    end
  end

  # What ended a computation that had less than it may take is the credit.
  defp final_limit(_snapshot, _opts, {:css_graph, :work} = limit), do: limit

  defp final_limit(snapshot, opts, limit) do
    if credit(snapshot) < opts.max_analysis_bytes, do: :max_retained_bytes, else: limit
  end

  # What a computation can take: its input, which the snapshot's receipt pays, and the
  # output's credit.
  defp credit(snapshot) do
    Projection.compute_input_bytes(snapshot.group) + snapshot.output_capacity - @metadata_bytes
  end

  defp computation(snapshot, opts) do
    limits = Limits.analysis(opts)
    Budget.new(%{limits | max_total_bytes: min(limits.max_total_bytes, credit(snapshot))})
  end

  defp committed_context(snapshot, opts) do
    pictures =
      case snapshot.committed.outcome do
        nil -> []
        outcome -> outcome.pictures
      end

    revision = snapshot.committed.revision || {:pending, snapshot.revision}
    budget = computation(snapshot, opts)

    with {:ok, budget} <- Projection.adopt_snapshot_result(snapshot, budget) do
      case project_result(pictures, snapshot.request, snapshot.committed, revision, budget) do
        {:ok, context, _budget} -> {:ok, context}
        error -> error
      end
    end
  end

  defp compute_and_commit(snapshot, opts, key) do
    case funded_result(snapshot, opts) do
      {:error, _} = error ->
        call({:abort, Cache.authority_options(opts), key, snapshot.revision})
        complete(opts, key, snapshot.revision, error)
        error

      {:ok, snapshot, result} ->
        commit_computed(snapshot, result, opts, key)
    end
  end

  defp commit_computed(snapshot, result, opts, key) do
    kept = %{outcome: result.outcome, urls: MapSet.new(result.urls)}

    with {:ok, size} <- kept_bytes(kept, snapshot),
         actual = size + @result_bytes,
         :ok <- Store.commit_resource(snapshot.output_receipt, actual),
         {:ok, ref} <-
           Cache.deliver(
             snapshot.output_receipt,
             Process.get(:crawler_execution_lease),
             snapshot.cache,
             {:commit, opts, key, snapshot.revision, Map.put(kept, :bytes, actual)},
             self()
           ),
         :ok <- await(ref, opts) do
      finish_commit(result.context, opts, key, snapshot.revision)
    else
      {:superseded, latest} ->
        complete(opts, key, snapshot.revision, :superseded)
        {:superseded, latest}

      error ->
        call({:abort, Cache.authority_options(opts), key, snapshot.revision})
        complete(opts, key, snapshot.revision, error)
        error
    end
  end

  defp finish_commit(context, opts, key, revision) do
    # A newer revision can follow. The cache has this result, and counts its
    # pictures as emitted.
    case complete(opts, key, revision, {:ok, revision}) do
      status when status in [:ok, :superseded] -> {:ok, context}
      error -> error
    end
  end

  defp kept_bytes(result, snapshot),
    do: Retained.bytes({result, Map.take(snapshot.group, @group_parts)}, snapshot.output_capacity)

  defp paired_bytes(term, options_bytes, limit) do
    with {:ok, bytes} <- Retained.bytes(term, max(limit - options_bytes - @pair_bytes, 0)),
         do: {:ok, bytes + options_bytes + @pair_bytes}
  end

  defp compute(snapshot, opts) do
    case compute_result(snapshot, opts, computation(snapshot, opts)) do
      {:ok, result, _budget} -> {:ok, result}
      error -> error
    end
  end

  defp await(ref, opts) do
    receive do
      {:crawler_resource_delivery, receipt, lease, _origin, ^ref, payload} ->
        if Authority.resource_current?(receipt, lease, self()) and Cache.current?(opts),
          do: {:ok, payload},
          else: {:error, :stale}

      {^ref, result} ->
        result
    after
      Deadline.remaining(opts.crawler_deadline) ->
        {:error, {:deadline, opts.crawler_deadline.kind}}
    end
  end

  defp complete(opts, key, revision, result),
    do: Store.complete_css(opts[:execution_lease], elem(key, 2), revision, result)

  defp call(request) do
    GenServer.call(__MODULE__, request)
  catch
    :exit, _reason -> {:error, :css_cache_unavailable}
  end

  defp local_groups(groups, opts) do
    Enum.reduce_while(groups, {:ok, Projection.empty_context()}, fn group, {:ok, context} ->
      outcome = Variables.analyze(group.sheets, true, Limits.css(opts))

      case outcome.status do
        :ok ->
          request = %{sheets: Enum.map(group.sheets, &Map.put(&1, :region_id, &1.id))}

          projected =
            Projection.project(
              outcome.pictures,
              request,
              Projection.empty_group(),
              outcome.revision
            )

          {:cont, {:ok, Projection.merge_context(context, projected)}}

        {:limited, limit} ->
          {:halt, {:error, {:limit, {:css_graph, limit}}}}
      end
    end)
  end

  defp unwrap({:error, {:limit, {:css_graph, limit}}}),
    do: raise(Variables.LimitError, limit: limit)

  defp unwrap({:error, reason}) when reason != :stale, do: raise(Error, reason: reason)
  defp unwrap(result), do: result
  defp server?, do: is_pid(Process.whereis(__MODULE__))

  defp normalize(opts) when is_list(opts), do: normalize(Map.new(opts))

  defp normalize(opts) when is_map(opts) do
    lease = opts[:execution_lease] || Process.get(:crawler_execution_lease)

    if is_reference(lease) and
         Authority.current?(opts[:scope], opts[:generation], opts[:queue], lease),
       do: Map.put(opts, :execution_lease, lease),
       else: opts
  end

  defp normalize(_opts), do: %{}
end

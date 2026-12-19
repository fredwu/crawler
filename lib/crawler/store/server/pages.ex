defmodule Crawler.Store.Server.Pages do
  @moduledoc false

  # Stored pages, aliases, alias settlements, and custom-storage claims, and
  # the idle-page cleanup they trigger. Owns page holders in `holds`,
  # `claims`, and `settlements`.

  alias Crawler.Store.Aliases
  alias Crawler.Store.Authority
  alias Crawler.Store.Claims
  alias Crawler.Store.DB
  alias Crawler.Store.Page
  alias Crawler.Store.PageCandidates
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.Settlements
  alias Crawler.Store.State

  def handle(
        {:add, {url, scope} = key, generation, queue, fetch_tag, target},
        _from,
        state,
        lease
      ) do
    if Shared.current_work?(state, lease, scope, generation, queue) do
      result =
        case DB.lookup(key) do
          [{pid, _page}] ->
            {:error, {:already_registered, pid}}

          [] ->
            DB.register(key, %Page{
              url: url,
              fetch_tag: fetch_tag,
              target_handle: target,
              storage_revision: make_ref()
            })
        end

      state = if match?({:ok, _}, result), do: State.track_page(state, key, queue), else: state
      {:reply, result, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:note_picture_type, {_url, scope} = key, content_type, generation, queue},
        _from,
        state,
        lease
      ) do
    result =
      if Shared.current_work?(state, lease, scope, generation, queue) do
        DB.update(key, &%{&1 | picture_type: content_type})
        :ok
      else
        {:error, :stale}
      end

    {:reply, result, state}
  end

  def handle(
        {:register_alias, {_url, scope} = key, generation, queue},
        {worker, _},
        state,
        lease
      ) do
    if Shared.current_work?(state, lease, scope, generation, queue) do
      {result, state} = Aliases.register(state, key, queue, worker)
      {:reply, result, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:claim_custom_storage, opts, receipt}, from, state, _lease),
    do: Crawler.Store.CustomStorage.claim(state, opts, receipt, from)

  def handle({:finish_custom_storage, opts, success?}, {worker, _}, state, _lease),
    do: {:reply, :ok, Crawler.Store.CustomStorage.finish(state, opts, success?, worker)}

  def handle({:retain_alias, key, source_key, body, opts, receipt}, {worker, _}, state, _lease) do
    lease = opts[:execution_lease]

    valid? =
      Shared.current_claim_execution?(state, opts, worker) and
        state.executions[lease][:source_revision] === opts[:source_revision] and
        Shared.alias_representation?(state, opts) and
        case Resources.receipt(state.resources, receipt) do
          %{kind: :source, lease: ^lease, executor: ^worker, actual: actual, holders: holders}
          when is_integer(actual) ->
            actual >= Settlements.bookkeeping_bytes() and
              match?(%{status: :pending, lease: ^lease, origin: ^worker}, holders[self()]) and
              Crawler.Store.Retained.bytes(
                {:retain_alias, key, source_key, body, opts, receipt},
                actual - Settlements.bookkeeping_bytes()
              ) != {:error, {:limit, :max_retained_bytes}}

          _ ->
            false
        end

    if valid? do
      {reply, state} = Settlements.retain(state, key, source_key, body, opts, worker, receipt)
      state = ResourceManager.release_owner(state, receipt)
      {:reply, reply, state}
    else
      state = Shared.release_rejected_pregrant(state, opts, worker, receipt, :source)
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:discard_retained_alias, ref}, {worker, _}, state, _lease) do
    {:reply, :ok, Settlements.discard(state, ref, worker)}
  end

  def handle({:start_settlement, ref}, {worker, _}, state, _lease) do
    {reply, state} = start_settlement(state, ref, worker)
    {:reply, reply, state}
  end

  def handle({:settlement_payload, ref, token, opts, receipt}, {worker, _}, state, _lease) do
    lease = opts[:execution_lease]
    candidate = state.settlements.candidates[ref]

    valid? =
      match?(%Settlements.Candidate{status: {:running, ^token}}, candidate) and
        Shared.current_claim_execution?(state, opts, worker) and
        {opts.scope, opts.generation, opts.queue} ===
          {elem(candidate.key, 1), candidate.generation, candidate.queue} and
        case Resources.receipt(state.resources, receipt) do
          %{kind: :source, lease: ^lease, executor: ^worker, actual: actual, holders: holders}
          when is_integer(actual) ->
            match?(%{status: :pending, lease: ^lease, origin: ^worker}, holders[self()]) and
              actual >= Resources.receipt(state.resources, hd(candidate.resources)).actual

          _ ->
            false
        end

    if valid? do
      stored =
        candidate.opts
        |> Map.drop([:scheduler_claim, :scheduler_mode])
        |> Map.merge(%{
          execution_lease: lease,
          crawler_deadline: opts.crawler_deadline,
          page_resource: receipt,
          body_resource: nil
        })

      source =
        {candidate.opts.representation_id, candidate.opts.source_revision, candidate.opts.store,
         elem(candidate.key, 0)}

      execution = Map.put(state.executions[lease], :custom_storage_source, source)
      state = %{state | executions: Map.put(state.executions, lease, execution)}
      {:reply, {:ok, candidate.body, stored}, state}
    else
      state = Shared.release_rejected_pregrant(state, opts, worker, receipt, :source)
      {:reply, {:error, :stale}, state}
    end
  end

  def handle({:complete_settlement, ref, token}, {worker, _}, state, _lease) do
    state =
      if Claims.owned?(state.claims, token, worker),
        do: Settlements.complete(state, ref, token),
        else: state

    {:reply, :ok, Shared.schedule_frontier(state)}
  end

  def handle(
        {:rollback_alias, {_url, scope} = key, generation, queue, created?},
        {worker, _},
        state,
        lease
      ) do
    if Shared.current_work?(state, lease, scope, generation, queue) do
      {:reply, :ok, Aliases.rollback(state, key, queue, worker, created?)}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:add_page_data, {_url, _scope} = key, body, opts, generation, queue, role},
        {worker, _},
        state,
        lease
      ) do
    granted =
      if lease,
        do: ensure_page_grants(state, ResourceManager.page_receipts(opts), lease, worker),
        else: {:ok, state}

    # A grant that other work's credit blocks leaves no grant, and the client
    # sends the page again.
    case granted do
      {:ok, state} ->
        store_page_data(state, key, body, {opts, generation, queue, role}, worker, lease)

      {error, state} ->
        {:reply, ResourceManager.shortfall_reply(state, error, lease), state}
    end
  end

  def handle({:processed, {_url, scope} = key, generation, queue}, _from, state, lease) do
    if Shared.current_work?(state, lease, scope, generation, queue) do
      result = DB.update(key, &%{&1 | processed: true})
      {:reply, result, reconcile_page_cleanup(state, key, queue)}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:complete_page, {_url, scope} = key, alias_key, generation, queue, count?, receipt},
        {worker, _},
        state,
        lease
      ) do
    with true <- Shared.current_work?(state, lease, scope, generation, queue),
         {:ok, state} <- retain_completed_alias(state, key, alias_key, receipt, worker) do
      state = note_landing(state, lease, key, alias_key)

      state =
        case DB.update(key, &%{&1 | processed: true}) do
          {_page, %Page{processed: true}} ->
            state
            |> reconcile_page_cleanup(key, queue)
            |> Settlements.complete_source(key, worker)

          {_page, _previous} ->
            state
            |> Shared.count_completed_page(count?, scope)
            |> complete_alias(lease, alias_key, queue)
            |> reconcile_page_cleanup(key, queue)
            |> Settlements.complete_source(key, worker)

          :error ->
            state
        end

      {:reply, :ok, state}
    else
      _ -> {:reply, {:error, :stale}, Shared.reject_alias_completion(state, receipt, worker)}
    end
  end

  def handle({:delete, {_url, scope} = key, generation, queue}, _from, state, lease) do
    if Shared.current_work?(state, lease, scope, generation, queue) do
      {:reply, :ok, ResourceManager.remove_page(state, key)}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  defp store_page_data(state, {_url, scope} = key, body, request, worker, lease) do
    {opts, generation, queue, role} = request
    receipt = opts[:page_resource]
    backing = opts[:body_resource]
    refs = ResourceManager.page_receipts(opts)

    old_refs =
      case DB.lookup(key) do
        [{_, %{opts: stored}}] when is_map(stored) -> ResourceManager.page_receipts(stored)
        _ -> MapSet.new()
      end

    backing? =
      is_nil(backing) or
        (Authority.resource_current?(backing, lease, worker) and
           match?(
             %{holders: holders} when is_map_key(holders, self()),
             Resources.receipt(state.resources, backing)
           ))

    resources_current? =
      if is_nil(lease),
        do: MapSet.subset?(refs, old_refs),
        else: Authority.resource_current?(receipt, lease, self()) and backing?

    allowed? = Shared.current_work?(state, lease, scope, generation, queue) and resources_current?

    if allowed? do
      staged =
        if role == :recording,
          do: PageCandidates.stage(state, key, body, opts, worker, lease),
          else: :immediate

      case staged do
        {:staged, state} ->
          {:reply, :stored, state}

        :immediate ->
          result =
            DB.update(key, fn page ->
              %{
                page
                | body: body,
                  opts: opts,
                  target_handle: opts[:target_handle] || page.target_handle,
                  storage_revision: make_ref()
              }
            end)

          finish_page_replacement(state, result, lease, {scope, receipt, refs, old_refs})
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  # Grants the Store its hold on each page receipt, all or none: a grant that
  # fails releases the grants made before it.
  defp ensure_page_grants(state, refs, lease, worker) do
    result =
      Enum.reduce_while(refs, {:ok, state, []}, fn ref, {:ok, state, granted} ->
        case ensure_page_grant(state, ref, lease, worker) do
          {:ok, state} -> {:cont, {:ok, state, granted}}
          {:granted, state} -> {:cont, {:ok, state, [ref | granted]}}
          error -> {:halt, {error, Enum.reduce(granted, state, &release_page_grant(&2, &1))}}
        end
      end)

    case result do
      {:ok, state, _granted} -> {:ok, state}
      failed -> failed
    end
  end

  defp release_page_grant(state, ref),
    do:
      elem(ResourceManager.transition(state, Resources.release(state.resources, ref, self())), 1)

  def release_claim(state, token, worker) do
    case Claims.take(state.claims, token, worker) do
      {nil, _claims} ->
        state

      {claim, claims} ->
        Process.demonitor(token, [:flush])
        state = Settlements.claim_finished(%{state | claims: claims}, token)

        if Shared.existing_claim_scope?(state, claim) do
          state
          |> State.finish_work(claim.scope, claim.queue)
          |> settle_scope_work(claim.scope)
          |> Crawler.Store.ExportRun.progress({claim.scope, claim.generation})
        else
          state
        end
    end
  end

  def note_claim_limit(state, lease, token, worker, reason) do
    with reason when not is_nil(reason) <- Crawler.Store.RunStatus.limit_reason(reason),
         %{worker: ^worker} = claim <- state.claims.active[token],
         true <- Shared.current_work?(state, lease, claim.scope, claim.generation, claim.queue),
         true <-
           Settlements.running?(state, token, claim.primary_key, claim.generation, claim.queue) do
      Crawler.Store.ExportRun.stop_at_limit(state, claim.scope, claim.generation, reason)
    else
      _ -> state
    end
  end

  # The page that the redirects of a claim ended at, if the claim has its alias. A
  # page that another request loads or has loaded counts beside the redirect.
  defp note_landing(state, _lease, _key, nil), do: state
  defp note_landing(state, _lease, key, key), do: state

  defp note_landing(state, lease, {url, scope}, {landing, scope}) do
    claim = get_in(state.executions, [lease, :opts, :scheduler_claim])

    case state.scheduler_workers[claim] do
      %{job: %{logical_key: ^url}} = record ->
        workers = Map.put(state.scheduler_workers, claim, Map.put(record, :landing, landing))
        %{state | scheduler_workers: workers}

      _ ->
        state
    end
  end

  defp note_landing(state, _lease, _key, _alias_key), do: state

  @doc """
  Counts a page once that a redirect and a request of its own both completed. The
  one that completes last finds that the other has counted it.
  """
  def count_landing(state, claim, %{authority: {scope, generation, _queue}} = job) do
    with %{landing: landing} <- state.scheduler_workers[claim],
         %{status: :succeeded} <-
           Crawler.Frontier.outcome(state.scheduler.frontier, job.id) do
      run = {scope, generation}
      logical = job.logical_key

      %{
        state
        | scheduler:
            Crawler.Store.Scheduler.count_once(state.scheduler, run, claim, logical, landing)
      }
    else
      _ -> state
    end
  end

  defp retain_completed_alias(state, _key, _alias_key, nil, _worker), do: {:ok, state}

  defp retain_completed_alias(state, key, key, receipt, worker),
    do: {:ok, Shared.reject_alias_completion(state, receipt, worker)}

  defp retain_completed_alias(state, key, alias_key, receipt, worker) do
    lease = state.execution_workers[worker]

    with %{worker: ^worker, physical_final_url: final, opts: %{scheduler_claim: claim}} <-
           state.executions[lease],
         true <- is_binary(final) and Crawler.URL.canonical(final) === elem(alias_key, 0),
         %{job: %{logical_key: logical, authority: {scope, _, _}}} = record <-
           state.scheduler_workers[claim],
         true <-
           key === {logical, scope},
         %{kind: :source, lease: ^lease, executor: ^worker, actual: actual, holders: holders}
         when is_integer(actual) and actual >= 8192 <-
           Resources.receipt(state.resources, receipt),
         %{status: :pending, origin: ^worker, lease: ^lease} <- holders[self()],
         true <- Authority.resource_current?(receipt, lease, self()),
         {:ok, _} <- Crawler.Store.Retained.bytes({claim, alias_key}, actual - 8192) do
      case {State.owns_page?(state, alias_key, elem(record.job.authority, 2)),
            record[:completed_alias]} do
        {true, nil} ->
          {:ok, state} =
            ResourceManager.transition(state, Resources.adopt(state.resources, receipt, self()))

          record = Map.put(record, :completed_alias, {alias_key, receipt})

          state = %{state | scheduler_workers: Map.put(state.scheduler_workers, claim, record)}
          state = ResourceManager.retain_persistent(state, receipt, scope)

          {:ok, state}

        _ ->
          {:ok, Shared.reject_alias_completion(state, receipt, worker)}
      end
    else
      _ -> {:error, :stale}
    end
  end

  def consume_completed_alias(state, claim, job) do
    case state.scheduler_workers[claim][:completed_alias] do
      {{logical, scope}, _receipt} ->
        {^scope, generation, queue} = job.authority

        state = commit_completed_alias(state, logical, scope, job, generation, queue)

        release_completed_alias(state, claim)

      _ ->
        state
    end
  end

  def release_completed_alias(state, claim) do
    case state.scheduler_workers[claim] do
      %{completed_alias: {_key, receipt}} = record ->
        state = %{
          state
          | scheduler_workers:
              Map.put(state.scheduler_workers, claim, Map.delete(record, :completed_alias))
        }

        ResourceManager.release_persistent(state, receipt)

      _ ->
        state
    end
  end

  defp commit_completed_alias(state, logical, scope, job, generation, queue) do
    if match?(%{status: :succeeded}, Crawler.Frontier.outcome(state.scheduler.frontier, job.id)) and
         Shared.current_work?(state, nil, scope, generation, queue) do
      DB.update(
        {logical, scope},
        &%{&1 | processed: true, alias_owner: {:completed, job.id}}
      )

      state = State.forget_page(state, {logical, scope})

      scheduler =
        Crawler.Store.Scheduler.mark_processed(state.scheduler, {scope, generation}, logical)

      %{state | scheduler: scheduler}
    else
      state
    end
  end

  defp complete_alias(state, _lease, nil, _queue), do: state

  defp complete_alias(state, lease, key, queue) do
    claim = get_in(state.executions, [lease, :opts, :scheduler_claim])

    if match?({^key, _}, get_in(state.scheduler_workers, [claim, :completed_alias])) do
      state
    else
      mark_alias_page(state, key, queue)
    end
  end

  defp mark_alias_page(state, key, queue) do
    if State.owns_page?(state, key, queue) do
      DB.update(key, &%{&1 | processed: true})
      State.forget_page(state, key)
    else
      state
    end
  end

  def checkout_settlement(state, queue, worker) do
    case Settlements.next(state, queue) do
      nil ->
        {:reply, :empty, state}

      ref ->
        {reply, state} = start_settlement(state, ref, worker)

        reply =
          case reply do
            {:ok, token, options, bytes} -> {:alias_settlement, ref, token, options, bytes}
            :skip -> :empty
          end

        {:reply, reply, state}
    end
  end

  defp start_settlement(state, ref, worker) do
    queue =
      case state.settlements.candidates[ref] do
        %{queue: queue} -> queue
        _ -> nil
      end

    {reply, state} = enroll_settlement(state, ref, worker)
    Shared.ensure_queue_ticket(state, queue)
    {reply, state}
  end

  defp enroll_settlement(state, ref, worker) do
    case Settlements.start(state, ref) do
      {:ok, candidate, state} ->
        token = Process.monitor(worker)
        opts = Map.put(candidate.opts, :page_key, candidate.key)
        claims = Claims.track(state.claims, token, worker, opts)
        state = Settlements.started(%{state | claims: claims}, ref, token)

        options =
          candidate.opts
          |> Map.take(
            Map.keys(Crawler.Limits.defaults()) ++
              [
                :scope,
                :generation,
                :queue,
                :run_deadline,
                :crawler_deadline,
                :attempt_timeout,
                :run_timeout
              ]
          )
          |> Map.put(:scheduler_kind, :alias_settlement)
          |> Map.put(:scheduler_claim, nil)

        bytes = Resources.receipt(state.resources, hd(candidate.resources)).actual
        {{:ok, token, options, bytes}, state}

      {:skip, scope, state} ->
        {:skip, settle_scope_work(state, scope)}

      {:skip, state} ->
        {:skip, state}
    end
  end

  def settle_scope_work(state, scope) do
    state = Settlements.prune(state, scope)
    state = cleanup_idle_pages(state, scope)
    {queues, state} = Settlements.schedule(state, scope)
    Enum.each(queues, &Shared.ensure_queue_ticket(state, &1))
    state
  end

  def settle_released_claim(state, {scope, generation}) do
    if Map.has_key?(state.scopes, scope) and State.generation(state, scope) === generation do
      if State.current?(state, scope, generation),
        do: settle_scope_work(state, scope),
        else: cleanup_idle_pages(state, scope)
    else
      state
    end
  end

  def settle_released_claim(state, _run), do: state

  def cleanup_retired_jobs(state, ids, claims) do
    state = Enum.reduce(claims, state, &release_completed_alias(&2, &1))
    state = Enum.reduce(claims, state, &Settlements.claim_finished(&2, &1))

    Enum.reduce(ids, state, fn id, state ->
      case state.scheduler.frontier.jobs[id] do
        %{job: job, outcome: %Crawler.Job.Outcome{}} -> cleanup_terminal_page(state, job)
        _ -> state
      end
    end)
  end

  def cleanup_terminal_page(state, job) do
    {scope, generation, queue} = job.authority

    if Map.has_key?(state.scopes, scope) and State.generation(state, scope) === generation do
      key = {job.logical_key, scope}
      state = reconcile_page_cleanup(state, key, queue)

      state =
        case DB.lookup(key) do
          [{_, %Page{target_handle: target}}] ->
            release_failed_page(state, target, key, scope, generation)

          _ ->
            state
        end

      cleanup_idle_pages(state, scope)
    else
      state
    end
  end

  defp cleanup_idle_pages(state, scope) do
    direct_pages = get_in(state.scopes[scope].work, [nil, Access.key(:pages, MapSet.new())])
    {pages, state} = State.take_idle_pages(state, scope)

    Enum.reduce(pages, state, fn key, state ->
      cond do
        Aliases.completed?(state, key) ->
          state

        MapSet.member?(direct_pages || MapSet.new(), key) ->
          cleanup_direct_page(state, key, scope)

        true ->
          ResourceManager.remove_page(state, key)
      end
    end)
  end

  defp cleanup_direct_page(state, key, scope) do
    generation = State.generation(state, scope)

    case DB.lookup(key) do
      [{_, %Page{target_handle: target}}] when is_reference(target) ->
        state = release_failed_page(state, target, key, scope, generation)
        if DB.lookup(key) == [], do: state, else: State.track_page(state, key, nil)

      [{_, %Page{}}] ->
        State.track_page(state, key, nil)

      _ ->
        state
    end
  end

  defp finish_page_replacement(state, :error, _lease, _context),
    do: {:reply, :error, state}

  defp finish_page_replacement(state, result, lease, {scope, receipt, refs, old_refs}) do
    state =
      if lease,
        do: retain_page_resources(state, scope, receipt, refs, old_refs),
        else: state

    state =
      Enum.reduce(
        MapSet.difference(old_refs, refs),
        state,
        &ResourceManager.release_persistent(&2, &1)
      )

    {:reply, if(lease, do: :stored, else: result), state}
  end

  defp retain_page_resources(state, scope, receipt, refs, old_refs) do
    {_, state} =
      ResourceManager.transition(state, Resources.adopt(state.resources, receipt, self()))

    Enum.reduce(MapSet.difference(refs, old_refs), state, fn ref, state ->
      ResourceManager.retain_persistent(state, ref, scope)
    end)
  end

  defp reconcile_page_cleanup(state, {_, scope} = key, queue) do
    case DB.lookup(key) do
      [{_, %Page{}}] ->
        if Aliases.completed?(state, key) do
          State.forget_page(state, key)
        else
          track_provisional_page(state, key, scope, queue)
        end

      _ ->
        state
    end
  end

  defp track_provisional_page(state, key, scope, queue) do
    owner =
      case Aliases.owner(state, key) do
        {:owned, owner} -> owner
        _ -> queue
      end

    if Map.has_key?(state.scopes, scope) and State.queue_active?(state, scope, owner),
      do: State.track_page(state, key, owner),
      else: state
  end

  defp release_failed_page(state, target, key, scope, generation) do
    failed_owner? =
      case state.scheduler.frontier.jobs[target] do
        %{job: owner_job, outcome: %{status: status}} ->
          group =
            get_in(state.scheduler.frontier.runs, [
              {scope, generation},
              :groups,
              owner_job.logical_key
            ])

          Crawler.Frontier.run_key(owner_job) === {scope, generation} and
            status != :succeeded and not is_nil(group) and MapSet.size(group.active) == 0 and
            not Aliases.completed?(state, key)

        _ ->
          false
      end

    pending? =
      case Aliases.owner(state, key) do
        {:owned, queue} when is_pid(queue) or is_nil(queue) ->
          Crawler.Frontier.queue_pending(state.scheduler.frontier, {scope, generation}, queue) > 0

        _ ->
          false
      end

    if failed_owner? and not pending? do
      ResourceManager.remove_page(state, key)
    else
      state
    end
  end

  defp ensure_page_grant(state, ref, lease, worker) do
    case {Resources.receipt(state.resources, ref), state.executions[lease]} do
      {%{holders: holders}, %{arena: arena}} ->
        if Map.has_key?(holders, self()) or not Authority.resource_current?(ref, lease, worker) do
          {:ok, state}
        else
          grant_page(state, ref, arena, lease, worker)
        end

      _ ->
        {:ok, state}
    end
  end

  # A grant that the budget cannot pay leaves no charge; any other refusal
  # leaves the page without the Store's hold, and storing it answers `:stale`.
  defp grant_page(state, ref, arena, lease, worker) do
    retained =
      Resources.retain_from(ResourceManager.ledger(state), ref, arena, lease, worker, self())

    case ResourceManager.transition(state, retained) do
      {:ok, state} -> {:granted, state}
      {{:error, {:limit, _}} = error, _state} -> error
      {_error, state} -> {:ok, state}
    end
  end
end

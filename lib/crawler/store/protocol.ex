defmodule Crawler.Store.Protocol do
  @moduledoc false

  alias Crawler.Deadline
  alias Crawler.Job.Outcome
  alias Crawler.Limits
  alias Crawler.Options
  alias Crawler.Store.DecodedSource
  alias Crawler.Store.Page
  alias Crawler.Store.Retained
  alias Crawler.Store.RunStatus
  alias Crawler.Store.Settlements
  alias Crawler.Store.SourceManager
  alias Crawler.URL

  @claim_authority [
    :scope,
    :generation,
    :queue,
    :execution_lease,
    :scheduler_claim,
    :target_handle,
    :representation_id
  ]

  @credit_wait 5_000
  @credit_press 250
  @credit_limit {:limit, :max_retained_bytes}

  def identity(url, scope) when is_binary(url), do: {URL.canonical(url), scope}
  def identity(url, scope), do: {url, scope}

  def note_picture_type(server, {url, scope}, content_type, generation, queue)
      when is_binary(content_type) do
    call(server, {:note_picture_type, identity(url, scope), content_type, generation, queue})
  end

  def register_alias(server, {url, scope}, generation, queue) do
    call(server, {:register_alias, identity(url, scope), generation, queue})
  end

  def rollback_alias(server, {url, scope}, generation, queue, created?) do
    call(server, {:rollback_alias, identity(url, scope), generation, queue, created?})
  end

  def retain_alias(server, {url, scope}, body, opts) do
    opts = Options.strip_retained_alias(opts)

    payload =
      {:retain_alias, identity(url, scope), identity(opts[:url], scope), body,
       Map.put(opts, :url, url)}

    funded_source_call(server, opts, payload, Settlements.bookkeeping_bytes(), fn receipt ->
      Tuple.append(payload, receipt)
    end)
  end

  # Measures `payload` under its own workspace, funds a Store-held source copy of
  # `bytes + copy + extra`, and sends `request.(receipt)`. The send releases the
  # caller's hold on that copy.
  defp funded_source_call(server, opts, payload, extra, request) do
    with {:ok, workspace} <- reserve_resource(server, opts, :scratch, 98_304),
         {:ok, receipt} <- fund_source_copy(server, opts, payload, extra, workspace) do
      call_releasing(server, request.(receipt), [receipt])
    end
  end

  defp fund_source_copy(server, opts, payload, extra, workspace) do
    with {:ok, bytes} <- Retained.bytes(payload, opts.max_retained_bytes),
         {:ok, copy} <- Retained.copy_bytes(payload, opts.max_retained_bytes) do
      fund_export_receipt(server, opts, :source, bytes + copy + extra, nil, [workspace])
    else
      error ->
        release_resources(server, opts, [workspace])
        error
    end
  end

  def claim_custom_storage(server, opts) do
    context =
      Map.take(opts, [
        :scope,
        :generation,
        :queue,
        :execution_lease,
        :representation_id,
        :source_revision,
        :store,
        :url,
        :max_pending
      ])

    # The claim may wait for another owner, so the copy is released after the reply.
    with {:ok, workspace} <- reserve_resource(server, opts, :scratch, 98_304),
         {:ok, receipt} <- fund_source_copy(server, opts, context, 8192, workspace) do
      try do
        call(server, {:claim_custom_storage, context, receipt}, :infinity)
      after
        release_resource(server, receipt)
      end
    end
  end

  def finish_custom_storage(server, opts, success?) do
    context = Map.take(opts, [:scope, :generation, :queue, :execution_lease])
    call(server, {:finish_custom_storage, context, success?})
  end

  def discard_retained_alias(server, ref), do: call(server, {:discard_retained_alias, ref})

  def complete_settlement(server, ref, token),
    do: call(server, {:complete_settlement, ref, token})

  def settlement_payload(server, ref, token, opts, bytes, callback) do
    # The stored page options name this receipt, so it stays held until the
    # callback has stored the page.
    with {:ok, receipt} <- fund_export_receipt(server, opts, :source, bytes, nil) do
      try do
        deliver_settlement(server, ref, token, opts, receipt, callback)
      after
        release_resources(server, opts, [{:pregrant, receipt}, receipt])
      end
    end
  end

  defp deliver_settlement(server, ref, token, opts, receipt, callback) do
    case call(server, {:settlement_payload, ref, token, opts, receipt}) do
      {:ok, body, stored} -> callback.(body, stored)
      error -> error
    end
  end

  def add_page_data(server, key, body, opts, generation, queue),
    do: put_page_data(server, key, body, opts, generation, queue, :immediate)

  def record_page_data(server, key, body, opts),
    do: put_page_data(server, key, body, opts, opts[:generation], opts[:queue], :recording)

  defp put_page_data(server, {url, scope}, body, opts, generation, queue, role) do
    case Process.get(:crawler_execution_lease) do
      nil ->
        call(server, {:add_page_data, identity(url, scope), body, opts, generation, queue, role})

      lease ->
        put_leased_page_data(server, {url, scope}, body, opts, generation, queue, role, lease)
    end
  end

  defp put_leased_page_data(server, {url, scope}, body, opts, generation, queue, role, lease) do
    credit = Map.take(Map.new(opts), [:crawler_deadline])
    opts = Options.strip_page_metadata(opts)

    with {:ok, opts} <- fund_page_data(server, body, opts, lease) do
      request = {:add_page_data, identity(url, scope), body, opts, generation, queue, role}
      with_credit(server, credit, fn _retry? -> call(server, request) end)
    end
  end

  defp fund_page_data(_server, _body, %{page_resource: receipt} = opts, _lease)
       when is_reference(receipt),
       do: {:ok, opts}

  defp fund_page_data(server, body, opts, lease) do
    limit = opts[:max_analysis_bytes] || Limits.defaults().max_analysis_bytes

    with {:ok, bytes} <-
           Retained.bytes(if(opts[:body_resource], do: opts, else: {body, opts}), limit),
         {:ok, receipt} <-
           reserve_resource(
             server,
             Map.put(opts, :execution_lease, lease),
             :source,
             bytes,
             server_pid(server)
           ),
         :ok <- commit_resource(server, receipt, bytes) do
      {:ok, Map.put(opts, :page_resource, receipt)}
    end
  end

  def complete_page(server, {url, scope}, generation, queue, alias_url, count?) do
    alias_key = if is_binary(alias_url), do: identity(alias_url, scope)
    request = {:complete_page, identity(url, scope), alias_key, generation, queue, count?}

    case Process.get(:crawler_funded_page) do
      %Page{opts: %{scheduler_claim: claim} = opts}
      when not is_nil(alias_key) and not is_nil(claim) ->
        funded_source_call(server, opts, {claim, alias_key}, 8192, &Tuple.append(request, &1))

      _ ->
        call(server, Tuple.append(request, nil))
    end
  end

  def dispose_scope(server, scope, generation, queue),
    do: call(server, {:dispose_scope, scope, generation, queue})

  # A reader whose copy of cached rules other executions' credit blocks asks
  # again within the deadline in `opts`.
  def claim_robots(server, scope, origin, generation, queue, user_agent, opts) do
    with_credit(server, opts, fn _retry? ->
      call(server, {:claim_robots, scope, origin, generation, queue, user_agent}, :infinity)
    end)
  end

  def finish_robots(server, scope, origin, rules, generation, queue, context) do
    call(server, {:finish_robots, scope, origin, rules, generation, queue, context})
  end

  def forget_robots(server, scope, origin, rules, generation, queue) do
    call(server, {:forget_robots, scope, origin, rules, generation, queue})
  end

  def cache_robots_failure(server, scope, origin, rules, generation, queue, %{ttl: ttl} = kept)
      when is_integer(ttl) and ttl > 0 do
    call(server, {:cache_robots_failure, scope, origin, rules, generation, queue, kept})
  end

  def save_cookies(_server, nil, _url, _headers, _generation, _context), do: :ok

  # A write that other executions' credit blocks is sent again within the
  # deadline in `context`.
  def save_cookies(server, scope, url, headers, generation, context) do
    request = {:save_cookies, scope, url, List.wrap(headers), generation, context}
    with_credit(server, context, fn _retry? -> call(server, request) end)
  end

  def cookie_header(_server, nil, _url, _generation, _context), do: nil

  def cookie_header(server, scope, url, generation, context) do
    call(server, {:cookie_header, scope, url, generation, context})
  end

  def bind_run(server, opts), do: call(server, {:bind_execution_run, with_limits(opts)})

  def finish_claim(server, token, reason) do
    if is_nil(reason) or RunStatus.limit_reason(reason),
      do: call(server, {:finish_claim, token, reason}),
      else: {:error, :invalid_limit}
  end

  def working?(server, scope), do: call(server, {:working?, scope})

  def attach_owner(server, feeder, owner, scope) when is_pid(feeder) and is_pid(owner) do
    call(server, {:attach_owner, feeder, owner, scope})
  end

  def release_queue(server, queue) when is_pid(queue), do: call(server, {:release_queue, queue})
  def release_queue(_server, _queue), do: :ok

  def admit_job(server, opts, prepared, kind, ingress),
    do: call(server, {:admit_job, opts, prepared, kind, ingress})

  # A direct admission that current credit cannot pay waits, within its
  # deadline, while other executions hold credit that they will release.
  def admit_direct(server, opts, prepared, deadline, kind, caller) do
    with_credit(server, %{crawler_deadline: deadline}, fn _retry? ->
      call(server, {:admit_direct, opts, prepared, deadline, kind, caller}, :infinity)
    end)
  end

  def checkout_job(server, queue), do: call(server, {:checkout_job, queue})

  def complete_job(server, claim, outcome, origin),
    do: call(server, {:complete_job, claim, Outcome.bounded(outcome), origin})

  def run_deadline(server, scope, generation),
    do: call(server, {:run_deadline, scope, generation})

  def await_finalizer(server, target, deadline) do
    with_credit(server, %{crawler_deadline: deadline}, fn _retry? ->
      call(server, {:await_finalizer, target, deadline}, :infinity)
    end)
  end

  def acquire_decoded(server, opts, attempt, held) when is_reference(attempt) do
    with_decode_context(server, opts, held, fn context, measure, hold ->
      command = {:acquire_decoded, attempt, make_ref()}
      funded_source_request(server, opts, context, command, measure, hold)
    end)
  end

  def publish_decoded(server, opts, token, body, checkpoint, ownership, held) do
    limits = Map.new(Limits.analysis(opts))

    case SourceManager.validate_decoder(body, checkpoint, ownership, limits) do
      :ok ->
        publish_valid_decoded(server, opts, token, body, checkpoint, ownership, limits, held)

      error ->
        release_held(server, opts, held, error)
    end
  end

  defp publish_valid_decoded(server, opts, token, body, checkpoint, ownership, limits, held) do
    with_decode_context(server, opts, held, fn context, measure, hold ->
      capsule = %{
        source_revision: opts.source_revision,
        decode_context: %{content_type: context[:content_type], headers: context[:headers]},
        body: body,
        decoder_seed: checkpoint.budget,
        limits: limits,
        unavailable: checkpoint.unavailable,
        root_ownership: ownership,
        retained_receipts: [],
        backing_receipts: [],
        copy_receipt: make_ref()
      }

      funded_source_request(
        server,
        opts,
        context,
        {:publish_decoded, token, capsule},
        measure,
        hold
      )
    end)
  end

  defp release_held(_server, _opts, nil, result), do: result

  defp release_held(server, opts, held, result) do
    release_resources(
      server,
      opts,
      Enum.reject([held[:context], held[:measure]], &is_nil/1) ++ held.release
    )

    result
  end

  defp with_decode_context(server, opts, nil, callback) do
    workspace_bytes = DecodedSource.context_workspace()

    with {:ok, [workspace, measure]} <-
           reserve_resources(server, opts, [{:scratch, workspace_bytes}, {:scratch, 98_304}]),
         do:
           with_decode_context(
             server,
             opts,
             %{context: workspace, measure: measure, release: []},
             callback
           )
  end

  defp with_decode_context(server, opts, held, callback) do
    context = analysis_context(opts)

    prepaid = %{
      retained_bytes: 0,
      workspace_bytes: DecodedSource.context_workspace()
    }

    case DecodedSource.context_bytes(
           %{content_type: context[:content_type], headers: context[:headers]},
           Limits.decoded_context(opts),
           prepaid
         ) do
      {:ok, _bytes} -> callback.(context, held.measure, [held.context | held.release])
      error -> release_held(server, opts, held, error)
    end
  end

  # Funds the copy of a source-cache request, then sends it. The send releases
  # the copy and `hold`; funding releases `measure`. A request that waits for
  # credit keeps `hold`, drops its copy, and is funded and sent again; `hold`
  # is released when the wait runs out.
  defp funded_source_request(server, opts, context, command, measure, hold) do
    result =
      with_credit(server, opts, fn retry? ->
        case retry_measure(server, opts, measure, retry?) do
          {:ok, measure} ->
            send_source_request(server, opts, context, command, measure, hold)

          error ->
            release_resources(server, opts, hold)
            {:sent, error}
        end
      end)

    case result do
      {:sent, reply} ->
        reply

      expired ->
        release_resources(server, opts, hold)
        expired
    end
  end

  defp send_source_request(server, opts, context, command, measure, hold) do
    case fund_frame(server, opts, {:source_cache, context, command}, [measure]) do
      {:ok, receipt} ->
        request = {:source_cache, context, with_copy_receipt(command, receipt)}

        case call_releasing(server, request, [receipt | hold]) do
          {:error, :credit_busy} = busy ->
            release_resources(server, opts, [receipt])
            busy

          reply ->
            {:sent, reply}
        end

      error ->
        release_resources(server, opts, hold)
        {:sent, error}
    end
  end

  defp retry_measure(_server, _opts, measure, false), do: {:ok, measure}

  defp retry_measure(server, opts, _measure, true),
    do: reserve_resource(server, opts, :scratch, 98_304)

  defp with_copy_receipt({:acquire_decoded, attempt, _}, receipt),
    do: {:acquire_decoded, attempt, receipt}

  defp with_copy_receipt({:publish_decoded, token, capsule}, receipt),
    do: {:publish_decoded, token, %{capsule | copy_receipt: receipt}}

  defp with_copy_receipt({:acquire, key, attempt, _}, receipt),
    do: {:acquire, key, attempt, receipt}

  defp with_copy_receipt({:publish, token, entry}, receipt),
    do: {:publish, token, %{entry | copy_receipt: receipt}}

  def acquire_analysis(server, opts, key, attempt, held) do
    context = analysis_context(opts)

    with {:ok, held} <- measure_workspace(server, opts, held),
         do:
           funded_source_request(
             server,
             opts,
             context,
             {:acquire, key, attempt, make_ref()},
             held.measure,
             held.release
           )
  end

  defp measure_workspace(server, opts, nil) do
    with {:ok, measure} <- reserve_resource(server, opts, :scratch, 98_304),
         do: {:ok, %{measure: measure, release: []}}
  end

  defp measure_workspace(_server, _opts, held), do: {:ok, held}

  def publish_analysis(server, opts, token, analysis, ownership, held) do
    context = analysis_context(opts)

    entry = %{
      source_revision: opts.source_revision,
      lexical_key: analysis.lexical_key,
      analysis: analysis,
      root_ownership: ownership,
      retained_receipts: [],
      backing_receipts: [],
      copy_receipt: make_ref()
    }

    with {:ok, held} <- measure_workspace(server, opts, held),
         do:
           funded_source_request(
             server,
             opts,
             context,
             {:publish, token, entry},
             held.measure,
             held.release
           )
  end

  defp analysis_context(opts) do
    opts
    |> Map.take([
      :scope,
      :generation,
      :queue,
      :execution_lease,
      :scheduler_claim,
      :target_handle,
      :representation_id,
      :source_revision,
      :content_type,
      :headers,
      :max_interpretations,
      :max_pending,
      :max_frontier_bytes,
      :max_analysis_bytes,
      :max_body,
      :max_retained_bytes
    ])
    |> Map.put(:analysis_limits, Map.new(Limits.analysis(opts)))
  end

  # Funds a Store-held copy of `payload`. `release` holds the workspaces that
  # paid for the measurement; funding the copy consumes them.
  def fund_frame(server, opts, payload, release) do
    with {:ok, bytes} <- Retained.bytes(payload, opts.max_retained_bytes),
         {:ok, copy} <- Retained.copy_bytes(payload, opts.max_retained_bytes) do
      fund_export_receipt(server, opts, :response, max(bytes, copy), copy, release)
    else
      error ->
        release_resources(server, opts, release)
        error
    end
  end

  def fund_copy(server, opts, kind, bytes, copy, release),
    do: fund_export_receipt(server, opts, kind, bytes, copy, release)

  # Reserves and commits one Store-held copy in a single Store turn, then
  # applies `release`. A failed commit leaves no charge.
  defp fund_export_receipt(server, opts, kind, bytes, copy, release \\ []) do
    commit =
      if is_nil(copy),
        do: {:commit, {:op, 0}, bytes},
        else: {:commit_response, {:op, 0}, bytes, copy}

    ops = [{:reserve, kind, bytes, server_pid(server)}, commit]

    case resources(server, opts, ops, release) do
      {:ok, [receipt, :ok]} -> {:ok, receipt}
      error -> error
    end
  end

  def target_outcome(server, handle), do: call(server, {:target_outcome, handle})

  def run_status(server, opts, paused?) do
    authority = Map.take(opts, [:scope, :generation, :queue, :target_handle])
    call(server, {:run_status, authority, paused?})
  end

  def report_run_limit(server, reason) do
    if RunStatus.limit_reason(reason),
      do: call(server, {:report_run_limit, reason}),
      else: {:error, :invalid_limit}
  end

  def publish_source(server, opts, receipt, source) do
    authority = claim_authority(opts)
    call_as(server, authority, {:publish_source, authority, receipt, source})
  end

  def publish_source(server, opts, receipt, source, {bytes, copy}) do
    authority = claim_authority(opts)
    call_as(server, authority, {:publish_source, authority, receipt, source, {bytes, copy}})
  end

  def response_source(server, opts) do
    authority = claim_authority(opts)

    case with_credit(server, opts, fn _retry? ->
           call_as(server, authority, {:response_source, authority})
         end) do
      {:error, :representation_deferred} -> give_way()
      reply -> reply
    end
  end

  def retry_direct(server, claim, deadline) do
    with_credit(server, %{crawler_deadline: deadline}, fn _retry? ->
      call(server, {:retry_direct, claim, deadline}, :infinity)
    end)
  end

  def note_attempt(server, opts), do: note_response(server, opts, :attempt, [])

  def note_response(server, opts, reuse, release) do
    authority = claim_authority(opts)
    call_as(server, authority, {:note_response, authority, reuse}, release)
  end

  def note_request_result(server, opts, outcome) do
    authority = claim_authority(opts)
    call_as(server, authority, {:note_request_result, authority, Outcome.bounded(outcome)})
  end

  # The authority that a claimed execution's per-page Store calls carry,
  # instead of its options.
  defp claim_authority(opts), do: Map.new(@claim_authority, &{&1, opts[&1]})

  def prepare_control(server, opts, prepared, receipt) do
    with_credit(server, opts, fn _retry? ->
      call(server, {:prepare_control, opts, prepared, receipt})
    end)
  end

  def cookie_snapshot(server, scope, url, generation, context, expected),
    do: call(server, {:cookie_snapshot, scope, url, generation, context, expected})

  def save_cookies_with_proof(server, scope, url, headers, generation, context, expected) do
    request =
      {:save_cookies_with_proof, scope, url, List.wrap(headers), generation, context, expected}

    with_credit(server, context, fn _retry? -> call(server, request) end)
  end

  def validate_cookie_proof(server, scope, generation, context, expected),
    do: call(server, {:validate_cookie_proof, scope, generation, context, expected})

  def cookie_outcome(server, scope, generation, queue),
    do: GenServer.call(server, {:cookie_outcome, scope, generation, queue})

  def account_control_document(server, opts),
    do: with_credit(server, opts, fn _retry? -> call(server, {:control_document, opts}) end)

  def account_control_bytes(server, opts, bytes),
    do: call(server, {:control_bytes, opts, bytes})

  def control_transport_started(server, context),
    do: call(server, {:control_transport_started, context})

  def control_transport_finished(server, context),
    do: call(server, {:control_transport_finished, context})

  def account_control_entity(server, context, sequence, bytes),
    do: call(server, {:control_entity, context, sequence, bytes})

  def schedule_css(server, opts, group, revision),
    do: call(server, {:schedule_css, opts, group, revision})

  def complete_css(server, lease, group, revision, outcome),
    do: GenServer.call(server, {:complete_css, lease, group, revision, outcome})

  def notify_css_revision(server, opts, group, revision, receipt),
    do: GenServer.cast(server, {:css_revision, self(), opts, group, revision, receipt})

  def reserve_resource(server, opts, kind, bytes, holder \\ self()) do
    request = {:reserve_resource, opts[:execution_lease], kind, bytes, holder}
    with_credit(server, opts, fn _retry? -> GenServer.call(server, request) end)
  end

  def resource_funding(server, opts, credit, holder),
    do: call(server, {:resource_funding, opts, credit, holder})

  def reserve_resource_up_to(server, opts, kind, maximum, holder) do
    with_credit(server, opts, fn _ ->
      call(server, {:reserve_resource_up_to, opts, kind, maximum, holder})
    end)
  end

  # Raises an uncommitted receipt's capacity before the caller allocates into
  # it, waiting while other executions hold the credit.
  def extend_resource(server, opts, receipt, capacity) do
    lease = opts[:execution_lease] || resource_lease()

    with_credit(server, opts, fn _ ->
      GenServer.call(server, {:extend_resource, lease, receipt, capacity})
    end)
  end

  # Lowers an uncommitted receipt's capacity once the caller needs no more of it.
  def narrow_resource(server, opts, receipt, capacity) do
    lease = opts[:execution_lease] || resource_lease()
    GenServer.call(server, {:narrow_resource, lease, receipt, capacity})
  end

  def commit_resource(server, receipt, bytes),
    do: GenServer.call(server, {:commit_resource, resource_lease(), receipt, bytes})

  def commit_response_resource(server, receipt, bytes, copy_bytes) do
    GenServer.call(
      server,
      {:commit_response_resource, resource_lease(), receipt, bytes, copy_bytes}
    )
  end

  # Adds `holder` to `receipt`, waiting within the deadline in `opts` while
  # other executions hold the credit that its copy needs.
  def retain_resource(server, receipt, holder, opts) do
    request = {:retain_resource, resource_lease(), receipt, holder}
    with_credit(server, opts, fn _retry? -> GenServer.call(server, request) end)
  end

  def release_resource(server, receipt, holder \\ self()),
    do: GenServer.call(server, {:release_resource, receipt, resource_lease(), holder})

  def deliver_resource(server, receipt, holder, payload) do
    GenServer.call(
      server,
      {:deliver_resource, receipt, Process.get(:crawler_execution_lease), holder, payload}
    )
  end

  def begin_execution(server, opts, deadline, observer) do
    opts = Map.new(opts)

    request =
      {:begin_execution, opts |> with_limits() |> Map.put(:execution_observer, observer),
       deadline}

    wait_opts =
      opts
      |> Map.take([:attempt_timeout])
      |> Map.put(:crawler_deadline, deadline)

    with_credit(server, wait_opts, fn _ ->
      call(server, request, :infinity)
    end)
  end

  def begin_execution(server, opts, deadline, observer, []) do
    with {:ok, lease} <- begin_execution(server, opts, deadline, observer),
         do: {:ok, lease, {:ok, []}}
  end

  def begin_execution(server, opts, deadline, observer, reserve) do
    opts = opts |> Map.new() |> Map.put(:execution_reserve, reserve)
    begin_execution(server, opts, deadline, observer)
  end

  def finish_execution(server, opts, caller, credit, copy_bytes, first, last, end?) do
    lease = Map.take(opts, [:execution_lease])

    with_credit(server, opts, fn retry? ->
      first = if retry?, do: [], else: first

      GenServer.call(
        server,
        {:finish_execution, lease, caller, credit, copy_bytes, first, last, end?}
      )
    end)
  end

  def begin_preparation(server, opts, deadline, observer) do
    limits =
      Map.take(opts, [
        :max_body,
        :max_analysis_bytes,
        :max_control_bytes,
        :max_control_documents,
        :max_retained_bytes
      ])

    with_credit(server, %{crawler_deadline: deadline}, fn _retry? ->
      GenServer.call(server, {:begin_preparation, limits, deadline, observer}, :infinity)
    end)
  end

  def end_preparation(server, lease), do: GenServer.call(server, {:end_preparation, lease})

  def prepare_execution_return(server, opts, caller, credit) do
    with_credit(server, opts, fn _retry? ->
      GenServer.call(server, {:prepare_execution_return, opts, caller, credit})
    end)
  end

  def accept_execution_return(server, token),
    do: GenServer.call(server, {:accept_execution_return, token})

  def accept_execution_return(server, token, {claim, outcome, origin}) do
    GenServer.call(
      server,
      {:accept_execution_return, token, {claim, Outcome.bounded(outcome), origin}}
    )
  end

  def discard_execution_return(server, executor) do
    {:ok, refs} = GenServer.call(server, {:discard_execution_return, executor})
    flush_return_notifications(refs)

    receive do
      {:crawler_execution_revoked, ^executor, _lease, result} -> {:revoked, result}
    after
      0 -> :ok
    end
  end

  defp flush_return_notifications(refs) do
    Enum.each(refs, fn ref ->
      receive do
        {:crawler_resource_abandon, ^ref, _lease} -> :ok
      after
        0 -> :ok
      end
    end)
  end

  def end_execution(server, lease), do: GenServer.call(server, {:end_execution, lease})

  def expire_execution(server, executor),
    do: GenServer.call(server, {:expire_execution, executor})

  def resources(server, opts, ops, release \\ []) do
    authority = resource_authority(opts)

    # A retry carries no release: the first attempt applied it.
    with_credit(server, opts, fn retry? ->
      GenServer.call(server, {:resources, authority, ops, if(retry?, do: [], else: release)})
    end)
  end

  # Like `resources/4`, without the credit wait: a batch that current credit
  # cannot pay fails at once, for a caller that holds credit it can release
  # before it asks again.
  def try_resources(server, opts, ops),
    do: GenServer.call(server, {:resources, resource_authority(opts), ops, []})

  # A reservation that current credit cannot pay waits, within the caller's
  # deadline, until other work has released enough. `request.(retry?)` is asked
  # again while it answers `{:error, :credit_busy}`. Both leased executions and
  # pre-lease callers register event-driven waits with the Store so releases,
  # cumulative small refunds, and arena closures wake them without polling loops.
  def with_credit(server, opts, request) do
    deadline =
      case opts[:crawler_deadline] do
        %Deadline{} = deadline -> deadline
        _ -> Deadline.after_ms(@credit_wait, :attempt)
      end

    press_at = System.monotonic_time(:millisecond) + @credit_press

    wait = %{
      lease: credit_lease(opts),
      ref: make_ref(),
      press_at: press_at,
      pressed?: false,
      half_attempt_retried?: false,
      max_wait: :infinity,
      attempt_timeout: opts[:attempt_timeout],
      restart: opts[:credit_restart],
      registered?: false
    }

    with_credit(server, request, deadline, false, wait)
  end

  defp with_credit(server, request, deadline, retry?, wait) do
    case request.(retry?) do
      {:error, :credit_busy} ->
        wait_for_credit(server, request, deadline, wait)

      # The Store can have decided while this was asked. It granted nothing then.
      reply ->
        if end_wait(server, wait) == :restart, do: give_way(), else: reply
    end
  end

  defp wait_for_credit(server, request, deadline, wait) do
    {next, wait} = register_wait(server, wait)

    case await_next(next, wait, deadline) do
      {:retry, wait} -> retry_credit(server, request, deadline, wait)
      :restart -> restart_wait(server, wait)
      _other -> end_with_limit(server, wait)
    end
  end

  defp retry_credit(server, request, deadline, wait) do
    if Deadline.check(deadline) == :ok,
      do: with_credit(server, request, deadline, true, wait),
      else: end_with_limit(server, wait)
  end

  defp restart_wait(server, wait) do
    end_wait(server, wait)
    give_way()
  end

  defp end_with_limit(server, wait) do
    if end_wait(server, wait) == :restart, do: give_way(), else: {:error, @credit_limit}
  end

  defp await_next(:retry, wait, _deadline), do: {:retry, wait}

  defp await_next(:wait, wait, deadline) do
    case await_credit(wait, deadline) do
      :retry -> {:retry, wait}
      :half_attempt_retry -> {:retry, %{wait | half_attempt_retried?: true}}
      :press -> {:retry, %{wait | pressed?: true}}
      other -> other
    end
  end

  # Small charges that waiting executions hold can keep every large growth refused
  # while others work, so one that has waited this long may draw into the margin.
  defp register_wait(server, %{lease: lease} = wait) when is_reference(lease) do
    press? = wait.pressed? or System.monotonic_time(:millisecond) >= wait.press_at
    flags = %{press?: press?, restart: wait.restart}

    case GenServer.call(server, {:await_credit, lease, wait.ref, flags}) do
      :ok -> {:wait, %{wait | registered?: true, pressed?: press?, max_wait: :infinity}}
      :retry -> {:retry, %{wait | pressed?: press?}}
      {:error, :stale} -> {:wait, wait}
    end
  end

  defp register_wait(server, wait) do
    case GenServer.call(server, {:await_credit, nil, wait.ref, %{}}) do
      {:ok, max_wait} -> {:wait, %{wait | registered?: true, max_wait: max_wait}}
      :retry -> {:retry, wait}
      {:error, :stale} -> {:wait, wait}
    end
  end

  defp await_credit(%{lease: lease, ref: ref, pressed?: false, press_at: press_at}, deadline)
       when is_reference(lease) do
    remaining = Deadline.remaining(deadline)
    until_press = max(press_at - System.monotonic_time(:millisecond), 0)

    if until_press < remaining do
      receive do
        {:crawler_credit, ^ref, reply} -> reply
      after
        until_press -> :press
      end
    else
      await_until_deadline(ref, remaining)
    end
  end

  defp await_credit(
         %{
           ref: ref,
           max_wait: max_wait,
           attempt_timeout: attempt_timeout,
           half_attempt_retried?: retried?
         },
         deadline
       ) do
    remaining = Deadline.remaining(deadline)

    case pre_lease_wait(max_wait, attempt_timeout, retried?, deadline, remaining) do
      :half_attempt_retry ->
        :half_attempt_retry

      {timeout, reply} when timeout < remaining ->
        receive do
          {:crawler_credit, ^ref, message} -> message
        after
          timeout -> reply
        end

      _other ->
        await_until_deadline(ref, remaining)
    end
  end

  defp pre_lease_wait(max_wait, attempt_timeout, false, %{kind: :attempt}, remaining)
       when is_integer(attempt_timeout) and attempt_timeout > 0 do
    target = div(attempt_timeout - 1, 2)

    if remaining <= target do
      :half_attempt_retry
    else
      requeue_in = remaining - target

      if is_integer(max_wait) and max_wait < requeue_in,
        do: {max_wait, :retry},
        else: {requeue_in, :half_attempt_retry}
    end
  end

  defp pre_lease_wait(max_wait, _attempt_timeout, _retried?, _deadline, remaining)
       when is_integer(max_wait),
       do: {min(max_wait, remaining), :retry}

  defp pre_lease_wait(_max_wait, _attempt_timeout, _retried?, _deadline, remaining),
    do: {remaining, :timeout}

  defp await_until_deadline(ref, remaining) do
    receive do
      {:crawler_credit, ^ref, reply} -> reply
    after
      remaining -> :timeout
    end
  end

  # The wait is over, whatever its result. Answers `:restart` when the Store decided
  # that meanwhile.
  defp end_wait(_server, %{registered?: false}), do: :ok

  defp end_wait(server, %{lease: lease, ref: ref}) do
    GenServer.call(server, {:end_credit_wait, lease, ref})
    flush_credit(ref, :ok)
  end

  defp flush_credit(ref, result) do
    receive do
      {:crawler_credit, ^ref, :restart} -> flush_credit(ref, :restart)
      {:crawler_credit, ^ref, _reply} -> flush_credit(ref, result)
    after
      0 -> result
    end
  end

  defp give_way do
    Process.put(:crawler_gave_way, true)
    {:error, :representation_deferred}
  end

  defp credit_lease(opts), do: opts[:execution_lease] || resource_lease()

  defp resource_lease,
    do: Process.get(:crawler_execution_lease) || Process.get(:crawler_preparation_lease)

  def reserve_resources(server, opts, specs, release \\ []) do
    ops =
      Enum.map(specs, fn
        {kind, bytes} -> {:reserve, kind, bytes, self()}
        {kind, bytes, holder} -> {:reserve, kind, bytes, holder}
      end)

    resources(server, opts, ops, release)
  end

  def release_resources(_server, _opts, []), do: :ok

  def release_resources(server, opts, release) do
    {:ok, []} = resources(server, opts, [], release)
    :ok
  end

  defp resource_authority(opts) do
    opts = Map.new(opts)

    %{
      execution_lease: opts[:execution_lease] || resource_lease(),
      scope: opts[:scope],
      generation: opts[:generation],
      queue: opts[:queue]
    }
  end

  # Sends `request` under the execution lease that `authority` names, and
  # applies `release` after it in the same Store turn.
  defp call_as(server, authority, request, release \\ []) do
    case {authority.execution_lease, release} do
      {nil, []} ->
        GenServer.call(server, request)

      {nil, release} ->
        result = GenServer.call(server, request)
        release_resources(server, %{}, release)
        result

      {lease, []} ->
        GenServer.call(server, {:execution, lease, request})

      {lease, release} ->
        GenServer.call(server, {:execution, lease, request, release})
    end
  end

  # Sends `request` under the caller's execution lease, if any.
  def request(server, request, timeout \\ 5_000), do: call(server, request, timeout)

  def request_releasing(server, request, release), do: call_releasing(server, request, release)

  # The Store applies `release` after it handles `request`, in the same turn.
  # Only for requests that reply in that turn.
  defp call_releasing(server, request, []), do: call(server, request)

  defp call_releasing(server, request, release) do
    case Process.get(:crawler_execution_lease) do
      nil ->
        result = GenServer.call(server, request)
        release_resources(server, %{}, release)
        result

      lease ->
        GenServer.call(server, {:execution, lease, request, release})
    end
  end

  def call(server, request, timeout \\ 5_000) do
    case Process.get(:crawler_execution_lease) do
      nil -> GenServer.call(server, request, timeout)
      lease -> GenServer.call(server, {:execution, lease, request}, timeout)
    end
  end

  # The Store reads only limit options and the run authority; absent limits
  # take their defaults, and a generation names its scope.
  defp with_limits(opts) do
    opts = Map.merge(Limits.defaults(), Map.new(opts))

    scope =
      case opts do
        %{scope: scope} -> scope
        %{generation: {_incarnation, scope, _revision}} -> scope
        _ -> nil
      end

    opts |> Map.put(:scope, scope) |> Map.put_new(:queue, nil)
  end

  defp server_pid(server) when is_pid(server), do: server
  defp server_pid(server) when is_atom(server), do: Process.whereis(server)
end

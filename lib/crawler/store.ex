defmodule Crawler.Store do
  @moduledoc """
  Crawl state store and ETS-backed page table.

  Pages live in an ETS page table owned by this process, so they remain readable
  after the worker that fetched them finishes. `find/1`, `find_processed/1`, and
  `all_urls/0` read the table directly. `drop_scope/1` removes one scope's pages
  and counters without affecting other scopes.

  `Crawler.stop/1` drops the stopped scope. When that call also stops the queue,
  other scopes sharing that queue keep their processed pages and counters; only
  in-flight URLs and page slots on that queue are dropped.

  Crawl authority consists of the scope, its opaque generation, and the
  registered queue. Revocation returns `{:error, :stale}`. `current?/3` reads
  that authority from a mirror updated before the store replies, without making
  a store call. A store restart invalidates every previous generation and stops
  crawler-managed queues.

  All runs share a 64 MiB retained-memory budget; a run's `:max_retained_bytes`
  bounds that run within it. Returned callback errors and exception data are
  charged against retained credit until the receiving process exits; an unfunded
  return fails with `{:error, {:limit, :max_retained_bytes}}`.

  Logical URLs use canonical URL identity for pages, aliases, and shared page
  counts. Request representations track the frozen effective request (including
  credentials, cookies, headers, and partition); a logical URL alone does not
  establish representation equivalence.

  A queued URL that fails or crashes stays recorded until its queue is idle in
  that scope, then is dropped so a later crawl can fetch it again. Direct fetch
  registrations and processed pages remain until the scope is dropped.
  """

  alias Crawler.Options
  alias Crawler.Store.Authority
  alias Crawler.Store.DB
  alias Crawler.Store.Page
  alias Crawler.Store.Protocol
  alias Crawler.Store.Server

  @doc false
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Starts the store process.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(Server, opts, name: __MODULE__)
  end

  @doc """
  Finds a stored URL and returns its page data.
  """
  def find({url, scope}), do: DB.get(Protocol.identity(url, scope))

  @doc """
  Finds a stored URL and returns its page data only if it's processed.
  """
  def find_processed({url, scope}) do
    case DB.get(Protocol.identity(url, scope)) do
      %Page{processed: true} = page -> page
      _ -> nil
    end
  end

  @doc """
  Adds a URL to the page table.
  """
  def add({url, scope}, generation \\ nil, queue \\ nil, fetch_tag \\ nil, target \\ nil) do
    Protocol.call(
      __MODULE__,
      {:add, Protocol.identity(url, scope), generation, queue, fetch_tag, target}
    )
  end

  @doc """
  Adds the page data for a URL to the page table.

  A custom `:store` module implements this function with the same arguments.
  """
  def add_page_data(key, body, opts) do
    add_page_data(key, body, opts, opts[:generation], opts[:queue])
  end

  @doc """
  Marks a URL as processed in the page table.
  """
  def processed({url, scope}, generation \\ nil, queue \\ nil) do
    Protocol.call(__MODULE__, {:processed, Protocol.identity(url, scope), generation, queue})
  end

  @doc false
  def complete_page(key, generation, queue, alias_url \\ nil, count? \\ true) do
    Protocol.complete_page(__MODULE__, key, generation, queue, alias_url, count?)
  end

  @doc """
  Removes one URL from the page table.
  """
  def delete({url, scope}, generation \\ nil, queue \\ nil) do
    Protocol.call(__MODULE__, {:delete, Protocol.identity(url, scope), generation, queue})
  end

  @doc """
  Removes every page and counter for `scope`.

  Returns a new generation token for the scope. A worker with the previous
  token cannot write into the next crawl.
  """
  def drop_scope(scope) do
    Protocol.call(__MODULE__, {:drop_scope, scope})
  end

  @doc """
  Returns the scope's current opaque generation token.

  Compare tokens for equality only. A scope reset or Store restart invalidates
  its previous token. Other scopes keep their tokens during a scope reset.
  """
  def generation(scope), do: Protocol.call(__MODULE__, {:generation, scope})

  @doc """
  Checks that `generation` (and `queue`, when given) is the scope's current
  authority. Inside an execution the work must also be that execution's own.
  This reads the Store's authority mirror without calling the Store.
  """
  def current?(scope, generation, queue \\ nil) do
    Authority.work_current?(
      scope,
      generation,
      queue,
      Process.get(:crawler_execution_lease)
    )
  end

  @doc """
  Returns the URLs of pages kept in the store.
  """
  def all_urls, do: Enum.uniq(DB.urls())

  @doc """
  Counts processed pages for one crawl scope.
  """
  def ops_count(scope), do: Protocol.call(__MODULE__, {:ops_count, scope})

  @doc """
  Counts processed pages across every crawl scope.
  """
  def ops_count, do: Protocol.call(__MODULE__, :ops_count)

  @doc false
  def ops_inc(scope \\ nil, generation \\ nil, queue \\ nil) do
    Protocol.call(__MODULE__, {:ops_inc, scope, generation, queue})
  end

  @doc false
  def ops_reset, do: Protocol.call(__MODULE__, :ops_reset)

  @doc false
  def inflight_count(scope), do: Protocol.call(__MODULE__, {:inflight_count, scope})

  @doc false
  def pending_count(scope), do: Protocol.call(__MODULE__, {:pending_count, scope})

  @doc false
  def queue_record(queue) when is_pid(queue), do: Authority.queue_record(queue)
  def queue_record(_queue), do: nil

  @doc false
  # Acquires the decoded source for this execution's representation.
  # `held` is `nil` or `%{context: receipt, measure: receipt, release: entries}`;
  # this function always releases them.
  def acquire_decoded(opts, attempt, held \\ nil) when is_reference(attempt) do
    Protocol.acquire_decoded(__MODULE__, opts, attempt, held)
  end

  @doc false
  def publish_decoded(opts, token, body, checkpoint, ownership, held \\ nil) do
    Protocol.publish_decoded(__MODULE__, opts, token, body, checkpoint, ownership, held)
  end

  @doc false
  def acquire_analysis(opts, key, attempt, held \\ nil) do
    Protocol.acquire_analysis(__MODULE__, opts, key, attempt, held)
  end

  @doc false
  def publish_analysis(opts, token, analysis, ownership, held \\ nil) do
    Protocol.publish_analysis(__MODULE__, opts, token, analysis, ownership, held)
  end

  @doc false
  # Begins an execution and reserves `reserve` (`{kind, bytes}` scratch specs) in
  # its arena in the same Store turn.
  def begin_execution(opts, deadline, observer, reserve) do
    Protocol.begin_execution(__MODULE__, opts, deadline, observer, reserve)
  end

  @doc false
  # Funds the caller's `copy_bytes` copy of the return value, prepares its
  # handoff with `credit`, and with `end?` ends the execution in one Store turn.
  def finish_execution(opts, caller, credit, copy_bytes, first, last, end? \\ true) do
    Protocol.finish_execution(__MODULE__, opts, caller, credit, copy_bytes, first, last, end?)
  end

  @doc false
  def accept_execution_return(token, {claim, outcome, origin}) do
    Protocol.accept_execution_return(__MODULE__, token, {claim, outcome, origin})
  end

  @doc false
  # Applies adjacent resource transitions for one execution in a single Store turn.
  def resources(opts, ops, release \\ []) do
    Protocol.resources(__MODULE__, opts, ops, release)
  end

  # Internal protocol client delegations to Crawler.Store.Protocol

  @doc false
  def note_picture_type(key, content_type, generation, queue) when is_binary(content_type) do
    Protocol.note_picture_type(__MODULE__, key, content_type, generation, queue)
  end

  @doc false
  def register_alias(key, generation, queue),
    do: Protocol.register_alias(__MODULE__, key, generation, queue)

  @doc false
  def rollback_alias(key, generation, queue, created?),
    do: Protocol.rollback_alias(__MODULE__, key, generation, queue, created?)

  @doc false
  def retain_alias(key, body, opts), do: Protocol.retain_alias(__MODULE__, key, body, opts)

  @doc false
  def claim_custom_storage(opts), do: Protocol.claim_custom_storage(__MODULE__, opts)

  @doc false
  def finish_custom_storage(opts, success?),
    do: Protocol.finish_custom_storage(__MODULE__, opts, success?)

  @doc false
  def discard_retained_alias(ref), do: Protocol.discard_retained_alias(__MODULE__, ref)

  @doc false
  def complete_settlement(ref, token), do: Protocol.complete_settlement(__MODULE__, ref, token)

  @doc false
  def settlement_payload(ref, token, opts, bytes, callback),
    do: Protocol.settlement_payload(__MODULE__, ref, token, opts, bytes, callback)

  @doc false
  def add_page_data(key, body, opts, generation, queue),
    do: Protocol.add_page_data(__MODULE__, key, body, opts, generation, queue)

  @doc false
  def record_page_data(key, body, opts),
    do: Protocol.record_page_data(__MODULE__, key, body, opts)

  @doc false
  defdelegate page_metadata(opts), to: Options, as: :strip_page_metadata

  @doc false
  def dispose_scope(scope, generation \\ :current, queue \\ nil),
    do: Protocol.dispose_scope(__MODULE__, scope, generation, queue)

  @doc false
  def claim_robots(scope, origin, generation, queue \\ nil, user_agent \\ nil, opts \\ %{}) do
    Protocol.claim_robots(__MODULE__, scope, origin, generation, queue, user_agent, opts)
  end

  @doc false
  def finish_robots(scope, origin, rules, generation, queue \\ nil, context \\ %{}) do
    Protocol.finish_robots(__MODULE__, scope, origin, rules, generation, queue, context)
  end

  @doc false
  def forget_robots(scope, origin, rules, generation, queue \\ nil) do
    Protocol.forget_robots(__MODULE__, scope, origin, rules, generation, queue)
  end

  @doc false
  def cache_robots_failure(scope, origin, rules, generation, queue, %{ttl: ttl} = kept)
      when is_integer(ttl) and ttl > 0 do
    Protocol.cache_robots_failure(__MODULE__, scope, origin, rules, generation, queue, kept)
  end

  @doc false
  def save_cookies(scope, url, headers, generation \\ nil, context \\ %{}) do
    Protocol.save_cookies(__MODULE__, scope, url, headers, generation, context)
  end

  @doc false
  def cookie_header(scope, url, generation \\ nil, context \\ %{}) do
    Protocol.cookie_header(__MODULE__, scope, url, generation, context)
  end

  @doc false
  def bind_run(opts), do: Protocol.bind_run(__MODULE__, opts)

  @doc false
  def finish_claim(token, reason \\ nil), do: Protocol.finish_claim(__MODULE__, token, reason)

  @doc false
  def working?(scope), do: Protocol.working?(__MODULE__, scope)

  @doc false
  def attach_owner(feeder, owner, scope) when is_pid(feeder) and is_pid(owner),
    do: Protocol.attach_owner(__MODULE__, feeder, owner, scope)

  @doc false
  def release_queue(queue), do: Protocol.release_queue(__MODULE__, queue)

  @doc false
  def admit_job(opts, prepared, kind \\ :fetch),
    do: admit_job(opts, prepared, kind, :reference)

  @doc false
  def admit_job(opts, prepared, kind, ingress),
    do: Protocol.admit_job(__MODULE__, opts, prepared, kind, ingress)

  @doc false
  def admit_direct(opts, prepared, deadline, kind \\ :fetch, caller \\ nil),
    do: Protocol.admit_direct(__MODULE__, opts, prepared, deadline, kind, caller)

  @doc false
  def checkout_job(queue), do: Protocol.checkout_job(__MODULE__, queue)

  @doc false
  def complete_job(claim, outcome, origin \\ :completion),
    do: Protocol.complete_job(__MODULE__, claim, outcome, origin)

  @doc false
  def run_deadline(scope, generation), do: Protocol.run_deadline(__MODULE__, scope, generation)

  @doc false
  def await_finalizer(target, deadline),
    do: Protocol.await_finalizer(__MODULE__, target, deadline)

  @doc false
  def fund_frame(opts, payload, release),
    do: Protocol.fund_frame(__MODULE__, opts, payload, release)

  @doc false
  def fund_copy(opts, kind, bytes, copy, release),
    do: Protocol.fund_copy(__MODULE__, opts, kind, bytes, copy, release)

  @doc false
  def target_outcome(handle), do: Protocol.target_outcome(__MODULE__, handle)

  @doc false
  def run_status(opts, paused?), do: Protocol.run_status(__MODULE__, opts, paused?)

  @doc false
  def report_run_limit(reason), do: Protocol.report_run_limit(__MODULE__, reason)

  @doc false
  def publish_source(opts, receipt, source),
    do: Protocol.publish_source(__MODULE__, opts, receipt, source)

  @doc false
  def publish_source(opts, receipt, source, {bytes, copy}),
    do: Protocol.publish_source(__MODULE__, opts, receipt, source, {bytes, copy})

  @doc false
  def response_source(opts), do: Protocol.response_source(__MODULE__, opts)

  @doc false
  def retry_direct(claim, deadline), do: Protocol.retry_direct(__MODULE__, claim, deadline)

  @doc false
  def note_attempt(opts), do: Protocol.note_attempt(__MODULE__, opts)

  @doc false
  def note_response(opts, reuse, release \\ []),
    do: Protocol.note_response(__MODULE__, opts, reuse, release)

  @doc false
  def note_request_result(opts, outcome),
    do: Protocol.note_request_result(__MODULE__, opts, outcome)

  @doc false
  def prepare_control(opts, prepared, receipt),
    do: Protocol.prepare_control(__MODULE__, opts, prepared, receipt)

  @doc false
  def cookie_snapshot(scope, url, generation, context, expected),
    do: Protocol.cookie_snapshot(__MODULE__, scope, url, generation, context, expected)

  @doc false
  def save_cookies_with_proof(scope, url, headers, generation, context, expected) do
    Protocol.save_cookies_with_proof(
      __MODULE__,
      scope,
      url,
      headers,
      generation,
      context,
      expected
    )
  end

  @doc false
  def validate_cookie_proof(scope, generation, context, expected),
    do: Protocol.validate_cookie_proof(__MODULE__, scope, generation, context, expected)

  @doc false
  def cookie_outcome(scope, generation \\ nil, queue \\ nil),
    do: Protocol.cookie_outcome(__MODULE__, scope, generation, queue)

  @doc false
  def account_control_document(opts), do: Protocol.account_control_document(__MODULE__, opts)

  @doc false
  def account_control_bytes(opts, bytes),
    do: Protocol.account_control_bytes(__MODULE__, opts, bytes)

  @doc false
  def control_transport_started(context),
    do: Protocol.control_transport_started(__MODULE__, context)

  @doc false
  def control_transport_finished(context),
    do: Protocol.control_transport_finished(__MODULE__, context)

  @doc false
  def account_control_entity(context, sequence, bytes),
    do: Protocol.account_control_entity(__MODULE__, context, sequence, bytes)

  @doc false
  def schedule_css(opts, group, revision),
    do: Protocol.schedule_css(__MODULE__, opts, group, revision)

  @doc false
  def complete_css(lease, group, revision, outcome),
    do: Protocol.complete_css(__MODULE__, lease, group, revision, outcome)

  @doc false
  def notify_css_revision(opts, group, revision, receipt),
    do: Protocol.notify_css_revision(__MODULE__, opts, group, revision, receipt)

  @doc false
  def reserve_resource(opts, kind, bytes, holder \\ self()),
    do: Protocol.reserve_resource(__MODULE__, opts, kind, bytes, holder)

  @doc false
  def resource_funding(opts, credit, holder \\ self()),
    do: Protocol.resource_funding(__MODULE__, opts, credit, holder)

  @doc false
  def reserve_resource_up_to(opts, kind, maximum, holder \\ self()),
    do: Protocol.reserve_resource_up_to(__MODULE__, opts, kind, maximum, holder)

  @doc false
  def extend_resource(opts, receipt, capacity),
    do: Protocol.extend_resource(__MODULE__, opts, receipt, capacity)

  @doc false
  def narrow_resource(opts, receipt, capacity),
    do: Protocol.narrow_resource(__MODULE__, opts, receipt, capacity)

  @doc false
  def commit_resource(receipt, bytes), do: Protocol.commit_resource(__MODULE__, receipt, bytes)

  @doc false
  def commit_response_resource(receipt, bytes, copy_bytes),
    do: Protocol.commit_response_resource(__MODULE__, receipt, bytes, copy_bytes)

  @doc false
  def retain_resource(receipt, holder, opts \\ %{}),
    do: Protocol.retain_resource(__MODULE__, receipt, holder, opts)

  @doc false
  def release_resource(receipt, holder \\ self()),
    do: Protocol.release_resource(__MODULE__, receipt, holder)

  @doc false
  def deliver_resource(receipt, holder, payload),
    do: Protocol.deliver_resource(__MODULE__, receipt, holder, payload)

  @doc false
  def begin_execution(opts, deadline, observer \\ nil),
    do: Protocol.begin_execution(__MODULE__, opts, deadline, observer)

  @doc false
  def begin_preparation(opts, deadline, observer),
    do: Protocol.begin_preparation(__MODULE__, opts, deadline, observer)

  @doc false
  def end_preparation(lease), do: Protocol.end_preparation(__MODULE__, lease)

  @doc false
  def prepare_execution_return(opts, caller, credit),
    do: Protocol.prepare_execution_return(__MODULE__, opts, caller, credit)

  @doc false
  def accept_execution_return(token), do: Protocol.accept_execution_return(__MODULE__, token)

  @doc false
  def discard_execution_return(executor),
    do: Protocol.discard_execution_return(__MODULE__, executor)

  @doc false
  def end_execution(lease), do: Protocol.end_execution(__MODULE__, lease)

  @doc false
  def expire_execution(executor), do: Protocol.expire_execution(__MODULE__, executor)

  @doc false
  def try_resources(opts, ops), do: Protocol.try_resources(__MODULE__, opts, ops)

  @doc false
  def with_credit(opts, request), do: Protocol.with_credit(__MODULE__, opts, request)

  @doc false
  def reserve_resources(opts, specs, release \\ []),
    do: Protocol.reserve_resources(__MODULE__, opts, specs, release)

  @doc false
  def release_resources(opts, release), do: Protocol.release_resources(__MODULE__, opts, release)

  @doc false
  def request(request, timeout \\ 5_000), do: Protocol.request(__MODULE__, request, timeout)

  @doc false
  def request_releasing(request, release),
    do: Protocol.request_releasing(__MODULE__, request, release)
end

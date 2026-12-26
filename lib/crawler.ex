defmodule Crawler do
  @moduledoc """
  A high performance web crawler in Elixir.
  """

  alias Crawler.DispatchPort
  alias Crawler.Options
  alias Crawler.Parser.CssSheets
  alias Crawler.Queue
  alias Crawler.QueueHandler
  alias Crawler.Store
  alias Crawler.Worker

  use Application

  @doc """
  Starts the Crawler application supervision tree. It has two parts that restart
  apart from each other (`:one_for_one`). One owns the connection pools and the address
  lookups. The other owns the crawl state (`:rest_for_one`):

  - Crawler.QueueTickets: queue ticket broker and worker roster
  - Crawler.CssRunners: task supervisor for CSS settlement runners
  - Crawler.ExportDrivers: task supervisor for export finalization drivers
  - `Crawler.Store`: owns the page table, run authority, and crawl state
  - Crawler.QueueSupervisor: dynamic supervisor for crawler-managed queues
  - Crawler.Parser.CssSheets: stylesheet graph and settlement cache

  Queues started by Crawler stop when `Crawler.Store` restarts. CSS runners and
  export drivers are temporary tasks monitored by the store.
  """
  def start(_type, _args) do
    # OTP 26 code_server crashes the VM when a process is killed while it loads
    # an on_load module that others wait for. Fetch deadlines kill executors
    # during their first TLS request, which loads this module on first use.
    Code.ensure_loaded(:pubkey_os_cacerts)

    DispatchPort.register(%{
      crawl_reference: &__MODULE__.crawl_reference/2,
      enqueue_control: &QueueHandler.enqueue_control/2,
      crawl_now: &__MODULE__.crawl_now/1,
      control_request: &Crawler.Fetcher.control_request/1,
      run_execution: &Crawler.Execution.run/2,
      robots_permitted: &Crawler.Robots.permitted_result/1
    })

    roster_table =
      :ets.new(:crawler_queue_tickets_roster, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true}
      ])

    children = [
      {Crawler.QueueTickets,
       Crawler.QueueTickets.application_options()
       |> Keyword.put(:credit_target, Store)
       |> Keyword.put(:roster_table, roster_table)},
      {Task.Supervisor, name: Crawler.CssRunners},
      {Task.Supervisor, name: Crawler.ExportDrivers},
      {Store, store_options()},
      {DynamicSupervisor, name: Crawler.QueueSupervisor, strategy: :one_for_one},
      CssSheets
    ]

    crawl = %{
      id: Crawler,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one, name: Crawler]]},
      type: :supervisor
    }

    case Supervisor.start_link([Crawler.HTTP.Supervisor, crawl],
           strategy: :one_for_one,
           name: Crawler.Supervisor
         ) do
      {:ok, pid} ->
        Crawler.QueueTickets.clear_handoff()
        {:ok, pid, {:crawler_app_state, roster_table}}

      error ->
        error
    end
  end

  @doc false
  # The work that the Store starts but does not own: export finalization and
  # CSS settlement runners.
  def store_options,
    do: [
      ports: %{
        finalize: &Crawler.Export.Runner.finalize/2,
        css_settlement: &Worker.settle_css/3
      }
    ]

  @doc """
  Enqueues a crawl for `url` with `opts`.

  This is the default crawl entry point. The queue schedules work according to
  the configured worker count and rate limit, launching
  `Crawler.Dispatcher.Worker` which calls `Crawler.crawl_now/1`.

  Returns `{:ok, opts}` when the starting URL is accepted, before it is fetched, and
  `{:error, reason}` when it is not. Raises `ArgumentError` for an option with an invalid
  value. Errors of the fetch are in `run_status/1`. See
  [Running Crawls](running-crawls.html#what-crawler-crawl-2-returns) for each error.

  Copying crawl options into a different scope acquires authority for that
  scope. A stale token for the same scope stays stale unless `:force` resets it.

  Reusing the returned options for the same run keeps its absolute run
  deadline. A `:force` reset or another scope starts a new run deadline.
  """
  def crawl(url, opts \\ []) do
    opts =
      url
      |> prepare_options(opts)
      |> Options.assign_scope()
      |> select_scope()

    enqueue_allowed(opts, :root)
  end

  @doc false
  def crawl_reference(url, opts) do
    opts =
      opts
      |> Enum.into(%{})
      |> Map.put(:force, false)
      |> Options.assign_reference_defaults()
      |> Options.assign_url(url)
      |> assign_site()

    opts = if is_nil(opts[:generation]), do: Options.assign_scope(opts), else: opts

    enqueue_allowed(opts, :reference)
  end

  defp prepare_options(url, opts) do
    opts
    |> Enum.into(%{})
    |> Options.assign_defaults()
    |> Options.assign_url(url)
    |> assign_site()
  end

  defp select_scope(%{scope: scope, generation: {_incarnation, selected, _revision}} = opts)
       when scope !== selected,
       do: Map.drop(opts, [:generation, :run_deadline])

  defp select_scope(opts), do: opts

  defp enqueue_allowed(opts, ingress) do
    QueueHandler.enqueue(opts, ingress)
  end

  defp assign_site(%{site: site} = opts) when is_binary(site), do: opts
  defp assign_site(opts), do: Map.put(opts, :site, opts[:url])

  @doc """
  Stops a crawl.

  Pass the options returned by `Crawler.crawl/2`. This drops that scope's
  URLs, counters, and in-flight page slots. When the crawl started the queue,
  the queue and the processes it started are shut down. A queue created
  outside Crawler keeps running. Stopping the scope that started a queue
  shuts that queue down when these options contain its `:queue` and `:scope`.
  This does not change the caller's exit trapping. Direct fetch options with
  a generation can also stop their run when the scope is `nil`.
  Options from an older generation leave the current run and queue unchanged.

  Stopping the crawl that created a shared queue shuts that queue down. Other
  scopes using it stop making progress. Pages they have already stored stay
  readable.
  """
  def stop({:crawler_app_state, roster_table}) do
    Crawler.QueueTickets.handoff_roster(roster_table)
    :ok
  end

  def stop(opts) do
    opts = Enum.into(opts, %{})
    scope = opts[:scope]
    owner = owning_queue(opts)

    # With its queue, so that no worker that this frees begins a job of another scope.
    queue = if is_pid(owner), do: opts.queue

    disposal =
      cond do
        not is_nil(opts[:generation]) -> Store.dispose_scope(scope, opts.generation, queue)
        not is_nil(scope) -> Store.dispose_scope(scope, :current, queue)
        true -> :ok
      end

    if disposal == :ok and is_pid(owner), do: Queue.stop(owner)

    :ok
  end

  @doc """
  Pauses the crawler. A worker that the queue has already started continues, and
  can still take a job that is admitted after the pause.
  """
  def pause(opts), do: OPQ.pause(opts[:queue])

  @doc """
  Resumes the crawler after it was paused.
  """
  def resume(opts), do: OPQ.resume(opts[:queue])

  @doc """
  Returns the redacted outcome of the run's latest cookie save, or `nil`.

  This is the latest save result, not a cumulative report. A retired generation
  or queue returns `{:error, :stale}`.

  The outcome has exactly `:status` (`:ok` or `:limited`), `:processed`,
  `:expired`, `:evicted`, `:rejected`, `:unprocessed?`, and a sorted `:limits`
  list. It has no cookie values, domains, or partition keys. When the jar is
  full, the oldest-created cookie is evicted first. An oversized `Set-Cookie`
  value is rejected, and values past `:max_cookie_updates` are not processed.
  """
  def cookie_outcome(opts) do
    opts = Map.new(opts)
    Store.cookie_outcome(opts[:scope], opts[:generation], opts[:queue])
  end

  @doc """
  Checks whether the crawler is still crawling.

  A scope with no remaining work reports `false` even when its queue still
  holds another scope's work. Pages this scope has queued still count until
  their workers finish and the run settles, so `run_status/1` is then terminal.
  A paused or stopped crawl, and one that its run deadline or a limit of the whole run
  ended, reports `false`.
  """
  def running?(opts) do
    opts = Enum.into(opts, %{})

    cond do
      paused?(opts) -> false
      closed?(opts[:scope], opts[:generation], opts[:queue]) -> published_cleanup?(opts)
      true -> Store.working?(opts[:scope])
    end
  end

  defp published_cleanup?(opts),
    do: match?({:ok, %{state: :finalizing, running?: true}}, Crawler.Export.Client.status(opts))

  @doc """
  Returns the current run's bounded status for options returned by `crawl/2`.

  `:root_status` is the canonical root target's outcome, not an assertion that
  every descendant succeeded. `:reported_limit` exposes the first recorded run
  limit even when the root succeeded. Active work is `:running` or `:paused`;
  after quiescence a recorded limit takes precedence over the root outcome.
  A run deadline reports `:limited` immediately, while `:terminal?` remains
  false until owned work settles. Failure reasons contain no callback payloads.

  Paused work is not terminal and reports `:running?` as false. A disposed or
  replaced generation, or a target from another run, returns `{:error, :stale}`.
  See [Running Crawls](running-crawls.html#checking-progress-and-outcomes) for the
  fields.
  Use `export_status/1` separately to distinguish archive publication states.
  """
  def run_status(opts) do
    opts = Map.new(opts)
    Store.run_status(opts, paused?(opts))
  end

  @doc """
  Crawls immediately, this is used by `Crawler.Dispatcher.Worker.start_link/1`.

  For general purpose use cases, always use `Crawler.crawl/2` instead.
  """
  def crawl_now(opts), do: Worker.run(opts)

  @doc """
  Returns bounded export status without private source or request data.

  Cancellation remains readable while the export owner cleans up. A previous
  failure or limit stays visible. After promotion, publication success is final;
  status stays `:finalizing` and counts as running until cleanup succeeds and its
  actors exit. Cleanup failure reports `{:snapshot, :cleanup_failed}` without
  removing the promoted archive. Published status remains readable for the exact
  generation after its deadline and cleanup. Disposal or replacement makes it
  stale. An unproved cleanup keeps a bounded failed recovery record after disposal
  while no replacement scope exists. Its receipt and credit remain owned until
  cleanup is proved; other retired status ends when cleanup removes its record.
  """
  def export_status(opts), do: Crawler.Export.Client.status(opts, paused?(Map.new(opts)))

  @doc """
  Frees an archive or snapshot path that a stopped VM still holds.

  A VM that ends in the middle of a save leaves its claim on the path, and later saves
  there fail with `:destination_owned`. `save_to` is the `:save_to` of the crawl. For
  one `Crawler.Snapper.snap/2` file, it is the `:save_to` of the snapshot, and
  `:snapshot` is the path of the file in it, for example `"resources/<public_id>.html"`.

  Options:

  - `:owners_stopped` - must be `true`. With it you confirm that no other VM, container
    or host still saves to this path. Crawler can see only an owner in this VM. An owner
    elsewhere loses its unpublished files.
  - `:snapshot` - the artifact path of one snapshot.

  Returns:

  - `{:ok, :recovered}` - the path is free, and the unpublished files are gone. A
    published archive that you deleted is freed in the same way.
  - `{:ok, :published}` - the save was complete. The archive or file is untouched and
    only left-over private files are gone. An archive keeps its claim.
  - `{:error, :not_confirmed}` - `:owners_stopped` is not `true`. Nothing was read.
  - `{:error, :not_found}` - there is no claim on this path.
  - `{:error, :live_owner}` - a save or another recovery in this VM works on this path.
  - `{:error, {:refused, reason}}` - the claim or a file is not as the claim's record
    says, or a filesystem operation failed. What does not match stays.

  A call that was interrupted or refused can be repeated. See the
  [archive guide](archives-and-snapshots.html#recovery) for the cases that need manual
  work.
  """
  @spec recover_archive(Path.t(), keyword()) ::
          {:ok, :recovered | :published}
          | {:error, :not_confirmed | :not_found | :live_owner | {:refused, atom()}}
  def recover_archive(save_to, opts \\ []) do
    opts = Keyword.validate!(opts, [:snapshot, owners_stopped: false])

    if opts[:owners_stopped] == true,
      do: Crawler.Export.Filesystem.recover(save_to, opts[:snapshot]),
      else: {:error, :not_confirmed}
  end

  defp owning_queue(%{queue: queue} = opts) when is_pid(queue) do
    scope = opts[:scope]

    case Store.queue_record(queue) do
      %{owner: owner, scope: ^scope} when is_pid(owner) -> owner
      _ -> nil
    end
  end

  defp owning_queue(_opts), do: nil

  defp closed?(_scope, nil, _queue), do: false

  defp closed?(scope, generation, queue) do
    not Store.current?(scope, generation, queue)
  end

  defp paused?(opts), do: match?({:paused, _, _}, queue_info(opts))

  defp queue_info(opts) do
    case opts[:queue] do
      queue when is_pid(queue) -> GenStage.call(queue, :info)
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end
end

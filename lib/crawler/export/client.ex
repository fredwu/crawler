defmodule Crawler.Export.Client do
  @moduledoc false

  # The export layer's calls into the Store's export ledger: funded commands,
  # replies, filesystem custody, and the managed source witness.

  alias Crawler.Store

  @doc false
  def options(opts) do
    Map.take(
      opts,
      Map.keys(Crawler.Limits.defaults()) ++
        [
          :scope,
          :generation,
          :queue,
          :execution_lease,
          :scheduler_claim,
          :target_handle,
          :representation_id,
          :source_revision,
          :crawler_deadline,
          :run_deadline,
          :url,
          :save_to
        ]
    )
  end

  def context(opts) do
    case target_reply(opts, :context) do
      {:ok, nil, receipt} ->
        Store.release_resource(receipt)
        {:ok, nil}

      {:ok, context, _receipt} ->
        {:ok, context}

      error ->
        error
    end
  end

  def status(opts, paused? \\ false), do: Store.request({:export_status, Map.new(opts), paused?})

  @doc false
  def prepare(opts, epoch, token, cursor),
    do: request(opts, {:prepare, epoch, token, cursor})

  def seal(opts, epoch, token),
    do: Store.with_credit(opts, fn _retry? -> reply(opts, {:seal, epoch, token}) end)

  @doc "The batch of sealed artifacts after `cursor`, like the first one from `seal/3`."
  def sealed(opts, epoch, seal, cursor),
    do: Store.with_credit(opts, fn _retry? -> reply(opts, {:sealed, epoch, seal, cursor}) end)

  def refresh_batch(opts, epoch, limit \\ 16),
    do: Store.with_credit(opts, fn _retry? -> refresh_batch_once(opts, epoch, limit) end)

  defp refresh_batch_once(opts, epoch, limit) do
    owner = Process.whereis(Store)

    with {:ok, metadata} <-
           Store.reserve_resource(opts, :snapshot, Crawler.Store.ExportRun.refresh_bytes(), owner) do
      try do
        reply(opts, {:refresh_batch, epoch, limit, metadata})
      after
        Store.release_resource(metadata, owner)
        Store.release_resource(metadata)
      end
    end
  end

  def release_refresh(opts, epoch, receipt),
    do: Store.request({:export, options(opts), {:refresh_release, epoch, receipt}})

  @doc """
  Reports a refresh that failed. Its rows are another job's, so the job that failed
  is not the one that reports them.
  """
  def refresh_failed(opts, epoch, reason),
    do: Store.request({:export, options(opts), {:refresh_failed, epoch, reason(reason)}})

  # The Store is not sent more than the reason's name.
  defp reason(reason) when is_atom(reason), do: reason

  defp reason({kind, name} = reason)
       when kind in [:limit, :deadline, :snapshot] and is_atom(name),
       do: reason

  defp reason({:limit, {domain, name}} = reason) when is_atom(domain) and is_atom(name),
    do: reason

  defp reason(_reason), do: :export_failed

  def group_versions(opts, epoch, groups) do
    with {:ok, receipt} <-
           Store.reserve_resource(opts, :snapshot, min(opts.max_manifest_bytes, 65_536)) do
      case command(opts, {:group_versions, epoch, groups, receipt}) do
        {:ok, versions} ->
          {:ok, versions, receipt}

        error ->
          Store.release_resource(receipt)
          error
      end
    end
  end

  def refresh_candidate(opts, epoch, target, version, descriptor, memberships),
    do:
      command(
        opts,
        {:refresh_candidate, epoch, target, version, descriptor, memberships}
      )

  def refresh_discovered(opts, epoch, target, version, groups, bound, edges, digest \\ nil) do
    digest = edge_digest(edges, digest)

    command(
      opts,
      {:refresh_discovered, epoch, target, version, groups, bound, edges, digest}
    )
  end

  # A command whose manifest growth other work's credit blocks is not applied
  # and is sent again within the caller's deadline.
  defp command(opts, command) do
    opts = options(opts)
    Store.with_credit(opts, fn _retry? -> command_once(opts, command) end)
  end

  defp command_once(opts, command) do
    with {:ok, workspace} <- Store.reserve_resource(opts, :scratch, 98_304) do
      payload = {:export, opts, {:funded_command, make_ref(), workspace, command}}

      case Store.fund_frame(opts, payload, []) do
        {:ok, receipt} ->
          Store.request_releasing(
            {:export, options(opts), {:funded_command, receipt, workspace, command}},
            [receipt, workspace]
          )

        error ->
          Store.release_resources(opts, [workspace])
          error
      end
    end
  end

  def commit(opts, epoch, token, seal, prepared, manifest_operation) do
    Store.request(
      {:export, options(opts), {:commit, epoch, token, seal, prepared, manifest_operation}}
    )
  end

  @reply_bytes 65_536

  # The reply receipt starts small; the Store raises it to the measured reply,
  # up to `:max_manifest_bytes`, before it replies. A raise that other work's
  # credit blocks answers `{:error, :credit_busy}` and the caller asks again.
  defp reply(opts, command) do
    ops = [
      {:reserve, :scratch, 98_304, self()},
      {:reserve, :snapshot, min(@reply_bytes, opts.max_manifest_bytes), self()}
    ]

    with {:ok, [workspace, receipt]} <- Store.try_resources(opts, ops) do
      case Store.request_releasing(
             {:export, options(opts), {:funded_reply, receipt, command}},
             [workspace]
           ) do
        {:ok, result} ->
          {:ok, result, receipt}

        error ->
          Store.release_resource(receipt)
          error
      end
    end
  end

  def filesystem(opts, epoch) do
    reference = make_ref()

    with {:ok, receipt} <- Store.reserve_resource(opts, :snapshot, 65_536) do
      result =
        case Store.request({:export, options(opts), {:filesystem, epoch, reference, receipt}}) do
          {:pending, ^reference} -> await_filesystem(reference, opts.crawler_deadline)
          result -> result
        end

      if match?({:error, _}, result), do: Store.release_resource(receipt)
      result
    end
  end

  defp await_filesystem(reference, deadline) do
    receive do
      {:crawler_export_filesystem, ^reference, result} ->
        case Crawler.Deadline.check(deadline) do
          :ok -> result
          error -> error
        end
    after
      Crawler.Deadline.remaining(deadline) ->
        GenServer.cast(Store, {:export_waiter_done, reference, self()})
        {:error, {:deadline, deadline.kind}}
    end
  end

  @doc false
  # `rendered` is the `{seal, target}` whose output the write stages, if any.
  def write(opts, epoch, operation, plan, credit, rendered \\ nil),
    do: request(opts, {:write, epoch, operation, plan, credit, rendered})

  @doc false
  # Like `write/6`, without the credit wait, for a caller that holds credit it
  # can release before it sends the write again.
  def try_write(opts, epoch, operation, plan, credit, rendered \\ nil),
    do:
      Store.request({:export, options(opts), {:write, epoch, operation, plan, credit, rendered}})

  @doc false
  # Confirms a write. The write prepaid it, so it never waits for credit.
  def written(opts, epoch, operation, ticket, rendered \\ nil),
    do: Store.request({:export, options(opts), {:written, epoch, operation, ticket, rendered}})

  # A request that other work's credit blocks is not applied and is sent again
  # within the deadline.
  defp request(opts, command) do
    opts = options(opts)
    Store.with_credit(opts, fn _retry? -> Store.request({:export, opts, command}) end)
  end

  @source_backoff 5

  @doc """
  Waits for the current owner of this representation's source, if any. When that
  owner already has its bounded set of waiters, the caller backs off and asks
  again within its deadline instead of failing the export.
  """
  def source_info(opts, epoch), do: source_info(opts, epoch, @source_backoff)

  defp source_info(opts, epoch, delay) do
    case target_reply(opts, {:source_info, epoch}) do
      {:error, :source_busy} ->
        with :ok <- backoff(opts.crawler_deadline, delay),
             do: source_info(opts, epoch, min(delay * 2, 100))

      result ->
        result
    end
  end

  defp backoff(deadline, delay) do
    wait = min(delay + :rand.uniform(delay), Crawler.Deadline.remaining(deadline))
    Process.sleep(wait)
    Crawler.Deadline.check(deadline)
  end

  def source(opts, epoch, operation, type, final_url),
    do: command(opts, {:source, epoch, operation, type, final_url})

  def arm(opts, epoch), do: command(opts, {:arm, epoch})

  def candidate(opts, epoch, version, descriptor, memberships),
    do: command(opts, {:candidate, epoch, version, descriptor, memberships})

  def discovered(opts, epoch, version, groups, bound, edges, digest \\ nil) do
    digest = edge_digest(edges, digest)
    command(opts, {:discovered, epoch, version, groups, bound, edges, digest})
  end

  defp edge_digest(_edges, digest) when is_binary(digest) and byte_size(digest) == 32, do: digest
  defp edge_digest(edges, _digest) when is_map(edges), do: Crawler.Export.Plan.edge_digest(edges)
  defp edge_digest(_edges, _digest), do: nil

  defp target_reply(opts, command),
    do: Store.with_credit(opts, fn _retry? -> target_reply_once(opts, command) end)

  defp target_reply_once(opts, command) do
    ops = [{:reserve, :scratch, 98_304, self()}, {:reserve, :snapshot, 65_536, self()}]

    with {:ok, [workspace, receipt]} <- Store.try_resources(opts, ops) do
      case Store.request_releasing(
             {:export, options(opts), {:target_reply, receipt, command}},
             [workspace]
           ) do
        {:ok, result} ->
          {:ok, result, receipt}

        error ->
          Store.release_resource(receipt)
          error
      end
    end
  end

  def witness_source(opts, body, seed) do
    if Crawler.Store.Authority.export_managed?(opts.scope, opts.generation) do
      with :ok <-
             Crawler.Store.SourceManager.validate_decoder(
               body,
               %{budget: seed, unavailable: seed.retained},
               :borrowed,
               Crawler.Limits.analysis(opts)
             ),
           {:ok, workspace} <- Store.reserve_resource(opts, :scratch, 98_304) do
        witness = %{
          revision: opts.source_revision,
          digest: :crypto.hash(:sha256, body),
          bytes: byte_size(body),
          root_ownership: :borrowed,
          decoder_seed: seed
        }

        with {:ok, receipt} <- Store.fund_frame(opts, witness, [workspace]) do
          Store.request_releasing({:source_witness, options(opts), witness, receipt}, [
            {:pregrant, receipt},
            receipt
          ])
        end
      end
    else
      :ok
    end
  end
end

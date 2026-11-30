defmodule Crawler.Worker do
  @moduledoc """
  Handles the crawl tasks.
  """

  require Logger

  alias Crawler.Diagnostics
  alias Crawler.Fetcher
  alias Crawler.Fetcher.AliasSettlement
  alias Crawler.Store
  alias Crawler.Store.Page

  @doc """
  Runs one crawl task and returns when the fetch and parse have finished.
  """
  def run(%Crawler.QueueTickets.Ticket{} = ticket) do
    with :ok <- Crawler.QueueTickets.ack(ticket),
         do: run_checked_out(Store.checkout_job(ticket.queue))
  end

  def run(opts),
    do:
      run_safely(opts, fn ->
        Crawler.Execution.run_job(opts, &run_admitted(:fetch, &1))
      end)

  defp run_checked_out({:alias_settlement, ref, token, options, bytes}),
    do: AliasSettlement.run(ref, token, options, bytes)

  defp run_checked_out({:ok, claim, kind, opts}) do
    Crawler.Execution.run(opts, fn owned -> run_admitted(kind, owned) end, claim)
  catch
    caught, reason ->
      result = worker_failed(opts, caught, reason, __STACKTRACE__)
      Store.complete_job(claim, Crawler.Execution.outcome(result), :local)
      result
  end

  defp run_checked_out(other), do: other

  defp run_safely(opts, callback) do
    callback.()
  catch
    kind, reason ->
      worker_failed(opts, kind, reason, __STACKTRACE__)
  end

  defp worker_failed(opts, kind, reason, stacktrace) do
    Logger.error(
      "Worker failed for #{Diagnostics.url(opts[:url])}: " <>
        Diagnostics.failure(kind, reason, stacktrace)
    )

    {:error, {kind, reason}}
  end

  defp run_admitted(:fetch, opts) do
    case Fetcher.fetch(opts) do
      %Page{} = page ->
        parse_page(page, opts)

      {:error, :representation_deferred} = deferred ->
        deferred

      other ->
        opts.parser.parse(other)
        other
    end
  end

  defp run_admitted(:sitemap, %{prepared_request: nil} = opts) do
    # The prepared control request is usually far below its worst case, so the
    # worst case is reserved up to what the Store can pay now; a request that
    # outgrows the reserved share fails with `{:limit, :max_retained_bytes}`.
    with {:ok, receipt, available} <-
           Store.reserve_resource_up_to(opts, :source, opts.max_frontier_bytes),
         {:ok, prepared} <- Crawler.Fetcher.Requester.prepare(opts),
         {:ok, bytes} <- Crawler.Store.Retained.bytes({opts, prepared}, available),
         :ok <- Store.commit_resource(receipt, bytes),
         :ok <- Store.retain_resource(receipt, Process.whereis(Store), opts),
         :ok <- Store.prepare_control(opts, prepared, receipt) do
      {:error, :control_prepared}
    end
  end

  defp run_admitted(:sitemap, opts) do
    with {:ok, true} <- Crawler.Robots.permitted_result(opts),
         :ok <- Store.account_control_document(opts) do
      Crawler.Sitemap.execute(opts, opts.prepared_request)
    else
      {:ok, false} -> {:warn, :robots_blocked}
      error -> error
    end
  end

  defp run_admitted(:css_settlement, opts),
    do: settle_css_group(opts, opts.css_group, opts.css_revision)

  @doc false
  # Settles one stylesheet group revision in its own funded execution, for the
  # Store's CSS runners. Such a direct execution has no queue, and what it finds is for
  # the crawl's.
  def settle_css(opts, group, revision) do
    queue = opts[:crawl_queue] || Map.take(opts, [:queue, :queue_owner, :queue_name])

    opts
    |> Crawler.Options.assign_defaults()
    |> Crawler.Execution.run_css(fn owned ->
      owned |> Map.put(:crawl_queue, queue) |> settle_css_group(group, revision)
    end)
  end

  defp settle_css_group(opts, group, revision) do
    with {:ok, _} = result <- Crawler.Parser.CssSheets.run_settlement(opts, group, revision),
         :ok <- Crawler.Export.Producer.refresh(opts),
         do: result
  end

  defp parse_page(page, opts) do
    case opts.parser.parse(page) do
      {:error, _} = error ->
        error

      result ->
        parsed =
          case result do
            {:ok, %Page{} = parsed} -> parsed
            %Page{} = parsed -> parsed
            _ -> page
          end

        case Store.complete_page(
               {page.url, opts.scope},
               opts.generation,
               opts.queue,
               page.opts[:alias_url],
               false
             ) do
          {:error, _} = error -> error
          _ -> parsed
        end
    end
  end
end

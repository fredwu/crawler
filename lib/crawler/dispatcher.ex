defmodule Crawler.Dispatcher do
  @moduledoc """
  Dispatches requests to a queue for crawling.
  """

  alias Crawler.DispatchPort
  alias Crawler.Options
  alias Crawler.Store

  @doc """
  Takes the `request` argument which is a tuple containing either:

  - `{_, link, _, url}` when it's a link that got transformed into a URL
  - `{_, url}` when it's a URL already

  Submits a reference under the existing run authority. Reference discovery
  does not repeat root commands such as `:force` or change the run's scope.
  Standalone options without a generation start an ordinary crawl.

  A reference that a limit or a deadline refuses is reported as the run's limit.

  Response data from the parent page is removed first. A linked page must not
  keep the parent's redirect target or response headers.
  """
  def dispatch(request, opts) do
    opts = opts |> Enum.into(%{}) |> Options.strip_dispatch()

    result =
      case request do
        {_, _link, _, url} -> DispatchPort.crawl_reference(url, opts)
        {_, url} -> DispatchPort.crawl_reference(url, opts)
      end

    report_limit(result)
    result
  end

  # A reference that a limit refuses is missing from the run.
  defp report_limit({:error, {kind, _} = reason}) when kind in [:limit, :deadline],
    do: Store.report_run_limit(reason)

  defp report_limit(_result), do: :ok
end

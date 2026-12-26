defmodule Crawler.HTTP.Failure do
  @moduledoc false

  # Req halts a step with an exception. `reason` is already the tagged reason
  # that the HTTP boundary returns as `{:error, reason}`. `origin: :control`
  # marks a control-accounting rejection, which is never charged again.

  @derive {Inspect, only: []}
  defexception [:reason, :origin]

  def new(reason, origin \\ nil), do: %__MODULE__{reason: tag(reason), origin: origin}

  @impl true
  def message(%{reason: :stale}), do: "request execution is stale"

  def message(%{reason: :representation_deferred}), do: "request runs again"

  def message(%{reason: {:redirect_rejected, url}}),
    do: "redirect rejected: #{Crawler.Diagnostics.url(url)}"

  def message(%{reason: {:request_preparation, _reason}}), do: "request preparation failed"
  def message(%{reason: {:deadline, kind}}), do: "#{kind} deadline exceeded"
  def message(%{reason: {:limit, key}}), do: "#{key} limit exceeded"
  def message(%{reason: {:ssrf_blocked, _host}}), do: "request blocked by network policy"
  def message(%{reason: {:unpinned_transport, _kind}}), do: "unpinned transport rejected"
  def message(%{reason: {:rejected, _reason}}), do: "response accounting rejected"

  # A port rejection keeps a limit, deadline, or stale reason, and that the job
  # runs again. Any other reason is private Store detail, so it is wrapped.
  defp tag(reason) when reason in [:stale, :representation_deferred], do: reason

  defp tag({kind, _detail} = reason)
       when kind in [
              :limit,
              :deadline,
              :redirect_rejected,
              :request_preparation,
              :ssrf_blocked,
              :unpinned_transport
            ],
       do: reason

  defp tag({:rejected, _reason} = reason), do: reason
  defp tag(reason), do: {:rejected, reason}
end

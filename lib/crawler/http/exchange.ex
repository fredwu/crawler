defmodule Crawler.HTTP.Exchange do
  @moduledoc false

  # The adapter, body callback, and body step installed on every prepared request.
  # An adapter that delivers the whole body at once has the body bound reserved
  # before its hop runs. Streamed chunks reach `Crawler.HTTP.Body` through the
  # body callback and are funded before they are kept. Each hop returns the
  # credit that its outcome does not need before the next step runs.

  alias Crawler.HTTP.Body
  alias Crawler.HTTP.Cleanup
  alias Crawler.HTTP.Control
  alias Crawler.HTTP.Execution
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.Redirect
  alias Crawler.HTTP.Transport

  @execution_private [
    :crawler_execution_context,
    :crawler_cleanup,
    :crawler_cookie_limits,
    :crawler_approved_url,
    :crawler_caller_parameters,
    :crawler_left_origin
  ]

  def stream(event, {request, _response} = acc) do
    case Body.stream(event, acc, &read?/2) do
      {:cont, {_request, %Req.Response{}} = next} ->
        Cleanup.track(request, next)
        continue(request, event, next)

      {action, next} ->
        Cleanup.track(request, next)
        {action, next}
    end
  end

  defp continue(request, event, next) do
    case Req.Request.get_private(request, :crawler_into) do
      callback when is_function(callback, 2) ->
        if callback == (&Body.stream/2), do: {:cont, next}, else: callback.(event, next)

      _ ->
        {:cont, next}
    end
  end

  # The adapter's part of the hop ends with its response: a failure from here on
  # comes from a step.
  def finish_body({request, response}) do
    result = Body.finish({Transport.mark(request, nil), response}, &read?/2)
    Cleanup.forget(request)
    result |> Body.narrow() |> Control.account()
  end

  # Nothing reads the body of a followed redirect, or of a status that the caller of
  # the send did not name.
  defp read?(request, response) do
    statuses = Execution.context(request)[:body_statuses]

    not Redirect.next_hop?(request, response) and
      (is_nil(statuses) or response.status in statuses)
  end

  def run(request) do
    request = request |> Redirect.restore_logging() |> Redirect.restore_userinfo()

    with :ok <- Execution.check(request),
         {:ok, request} <- Redirect.confine(request) |> granted(),
         :ok <- Body.reserve(request) |> granted(),
         :ok <- Control.start(request) do
      request = Execution.sent(request)
      {returned, response} = transport(request)
      received = Cleanup.received(request)

      kept = Map.take(request.private, @execution_private)
      returned = %{returned | adapter: __MODULE__, private: Map.merge(returned.private, kept)}

      Cleanup.failed_transport(request, returned, response)

      case Execution.check(returned) do
        :ok ->
          if match?(%Req.Response{}, response),
            do: {returned, response},
            else: {returned, response} |> Body.narrow() |> Control.account(received)

        {:error, reason} ->
          Body.release({returned, response})
          Cleanup.forget(returned)
          {returned, Failure.new(reason)} |> Body.narrow() |> Control.account(received)
      end
    else
      {:refused, reason} -> Req.Request.halt(request, Failure.new(reason))
      {:error, reason} -> Req.Request.halt(request, Control.error(reason))
    end
  end

  defp granted({:error, reason}), do: {:refused, reason}
  defp granted(granted), do: granted

  defp transport(request) do
    Transport.run(%{request | adapter: Transport})
  catch
    kind, reason ->
      failure = if Execution.failure?(reason), do: reason, else: :unknown_failure

      {_request, outcome} = result = Control.account({request, failure})

      if Control.rejected?(outcome),
        do: result,
        else: :erlang.raise(kind, reason, __STACKTRACE__)
  end
end

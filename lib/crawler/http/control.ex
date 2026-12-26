defmodule Crawler.HTTP.Control do
  @moduledoc false

  # Charges robots.txt and sitemap entities to the control budget, once per hop.

  alias Crawler.HTTP.Body
  alias Crawler.HTTP.Execution
  alias Crawler.HTTP.Failure

  def start(request) do
    context = Execution.context(request)

    if context[:control_accounting] == true do
      with :ok <- context.port.control_started(context) do
        # An exception can escape the transport before it returns a request,
        # so the active hop is kept where the send's `after` can still find it.
        Process.put(key(request), request)
        :ok
      end
    else
      :ok
    end
  end

  @doc "`received` is what a hop without a response is charged."
  def account({request, _outcome} = result, received \\ :unknown_failure) do
    try do
      finish(request, charge(result, received))
    after
      finish(request, result)
    end
  end

  @doc "Charges a hop that ended with an escaped exception."
  def abandon(cleanup) do
    if request = Process.get({cleanup, :control_transport}) do
      account({request, :unknown_failure})
    end
  end

  def rejected?(%Failure{origin: :control}), do: true
  def rejected?(_outcome), do: false

  def error(:stale), do: Failure.new(:stale)
  def error({:deadline, _kind} = reason), do: Failure.new(reason)
  def error(reason), do: Failure.new(reason, :control)

  defp charge({_request, %Failure{origin: :control}} = result, _received), do: result

  defp charge({request, outcome} = result, received) do
    context = Execution.context(request)

    if context[:control_accounting] == true do
      # Unique monotonic values keep each hop above the earlier sends of the
      # same lease without a per-process counter.
      sequence = System.unique_integer([:positive, :monotonic])

      bytes = if match?(%Req.Response{}, outcome), do: Body.size(outcome), else: received

      case context.port.account_control(context, sequence, bytes) do
        :ok ->
          if match?(%Req.Response{}, outcome),
            do: {request, Req.Response.put_private(outcome, :crawler_control_sequence, sequence)},
            else: result

        {:error, reason} ->
          if Execution.failure?(outcome),
            do: result,
            else: Req.Request.halt(request, Failure.new(reason, :control))
      end
    else
      result
    end
  end

  defp finish(request, {_returned, outcome} = result) do
    case Process.delete(key(request)) do
      nil -> result
      active -> finished(request, outcome, result, Execution.context(active))
    end
  end

  defp finished(request, outcome, result, context) do
    case context.port.control_finished(context) do
      :ok ->
        result

      {:error, reason} ->
        if Execution.failure?(outcome) or rejected?(outcome),
          do: result,
          else: Req.Request.halt(request, error(reason))
    end
  end

  defp key(request), do: {Req.Request.get_private(request, :crawler_cleanup), :control_transport}
end

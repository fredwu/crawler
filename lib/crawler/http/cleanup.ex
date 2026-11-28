defmodule Crawler.HTTP.Cleanup do
  @moduledoc false

  # Releases the decoder state of a body stream that never reached `Body.finish/1`.
  #
  # The stream callback runs inside the adapter. When the adapter raises, its
  # accumulator is lost, so the latest one is kept in the process dictionary
  # under the send's cleanup key. That is the only channel back to the send.

  alias Crawler.HTTP.Body

  def track(request, result) do
    if cleanup = Req.Request.get_private(request, :crawler_cleanup),
      do: Process.put(cleanup, result)
  end

  def forget(request) do
    if cleanup = Req.Request.get_private(request, :crawler_cleanup), do: Process.delete(cleanup)
  end

  def release(cleanup) do
    case Process.delete(cleanup) do
      nil -> :ok
      result -> Body.release(result)
    end
  end

  def failed_transport(_request, _returned, %Req.Response{}), do: :ok

  def failed_transport(request, returned, _response) do
    if cleanup = Req.Request.get_private(returned, :crawler_cleanup) do
      if released_by_stream?(request),
        do: Process.delete(cleanup),
        else: release(cleanup)
    end
  end

  defp released_by_stream?(request) do
    adapter = Req.Request.get_private(request, :crawler_transport_adapter)
    callback = request.options[:finch_request]

    adapter in [&Req.Steps.run_finch/1, {Req.Steps, :run_finch, []}] and
      (not is_function(callback, 4) or callback == (&Crawler.HTTP.Stream.stream/4))
  end
end

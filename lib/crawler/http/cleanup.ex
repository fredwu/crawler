defmodule Crawler.HTTP.Cleanup do
  @moduledoc false

  # Releases the decoder state of a body stream that never reached `Body.finish/1`.
  #
  # The stream callback runs inside the adapter. When the adapter raises, its
  # accumulator is lost, so the latest one is kept in the process dictionary
  # under the send's cleanup key. That is the only channel back to the send.

  alias Crawler.HTTP.Body
  alias Crawler.HTTP.Transport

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
      if Transport.streams?(request),
        do: Process.delete(cleanup),
        else: release(cleanup)
    end
  end
end

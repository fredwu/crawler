defmodule Crawler.HTTP.Context do
  @moduledoc false

  def get(request), do: Req.Request.get_private(request, :crawler_execution_context, %{})

  def put(request, context),
    do: Req.Request.put_private(request, :crawler_execution_context, context)

  def current_lease, do: Process.get(:crawler_execution_lease)

  def with_lease(lease, callback) when is_function(callback, 0) do
    previous = Process.get(:crawler_execution_lease)
    put_lease(lease)

    try do
      callback.()
    after
      put_lease(previous)
    end
  end

  defp put_lease(nil), do: Process.delete(:crawler_execution_lease)
  defp put_lease(lease), do: Process.put(:crawler_execution_lease, lease)
end

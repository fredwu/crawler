defmodule Crawler.QueueTicketHelpers do
  @moduledoc false

  alias Crawler.QueueTickets

  @no_tracked_limit 1_000_000

  @doc "Attaches a queue with only the tracked-queue limit of the service."
  def attach(queue, cap, server \\ QueueTickets),
    do: QueueTickets.attach(queue, cap, server, @no_tracked_limit)

  @doc "Asks for tickets as the Store does, and returns how many the service issued."
  def ensure(queue, desired, server \\ QueueTickets) do
    before = status(queue, server)
    :ok = QueueTickets.ensure_async(queue, desired, server)

    case status(queue, server) do
      %{status: :quarantined, reason: reason} -> {:error, {:queue_unusable, reason}}
      %{outstanding: outstanding} -> {:ok, outstanding - before.outstanding}
    end
  end

  def status(queue, server \\ QueueTickets) do
    case :sys.get_state(server).entries[queue] do
      nil ->
        :untracked

      entry ->
        entry |> Map.take([:status, :reason, :cap]) |> Map.put(:outstanding, outstanding(entry))
    end
  end

  def tracked(server \\ QueueTickets), do: map_size(:sys.get_state(server).entries)

  @doc "Waits until a started service has looked at each queue of its roster."
  def await_recovery(server) do
    if :queue.is_empty(:sys.get_state(server).recovery), do: :ok, else: await_recovery(server)
  end

  defp outstanding(%{reason: :ticket_authority_lost}), do: :unknown
  defp outstanding(entry), do: MapSet.size(entry.outstanding)
end

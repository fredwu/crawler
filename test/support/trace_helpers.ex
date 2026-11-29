defmodule Crawler.TraceHelpers do
  @moduledoc false

  import ExUnit.Assertions

  @doc "Counts the traced `:zlib.close/1` calls of `pid`, which has ended its work."
  def close_count(pid) do
    delivered = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^delivered}
    count_close_calls(pid)
  end

  defp count_close_calls(pid) do
    receive do
      {:trace, ^pid, :call, {:zlib, :close, _args}} -> 1 + count_close_calls(pid)
    after
      0 -> 0
    end
  end
end

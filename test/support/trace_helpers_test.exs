defmodule Crawler.TraceHelpersTest do
  # Sync because trace patterns belong to the whole VM.
  use ExUnit.Case, async: false

  alias Crawler.Frontier.Ring
  alias Crawler.TraceHelpers

  @call {Ring, :put, 2}

  test "only the calls of the caller and of the processes that it spawns are counted" do
    {:ok, other} = Agent.start_link(fn -> Ring.new() end)

    for _ <- 1..2 do
      TraceHelpers.count_calls(@call)
      Ring.put(Ring.new(), :own)
      Task.await(Task.async(fn -> Ring.put(Ring.new(), :spawned) end))
      Agent.update(other, &Ring.put(&1, :other))
      assert TraceHelpers.counted_calls(@call) == 2
      TraceHelpers.stop_counting(@call)
      Ring.put(Ring.new(), :not_counted)
    end
  end
end

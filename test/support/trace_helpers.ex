defmodule Crawler.TraceHelpers do
  @moduledoc false

  import ExUnit.Assertions

  @traced [:call, :arity, :set_on_spawn]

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

  @doc """
  Counts the calls of `call` that the caller and the processes that it spawns make,
  until `stop_counting/1`. A count of the VM would include the work of other tests.
  """
  def count_calls({module, _function, _arity} = call) do
    Code.ensure_loaded!(module)
    {tracer, calls} = Process.get(__MODULE__) || {start_tracer(), []}
    Process.put(__MODULE__, {tracer, [call | calls]})
    ask(tracer, {:reset, call})
    assert :erlang.trace_pattern(call, true, [:local]) == 1
  end

  @doc "The calls of `call` since `count_calls/1`."
  def counted_calls(call) do
    {tracer, calls} = Process.get(__MODULE__)
    assert call in calls
    ask(tracer, {:count, call})
  end

  def stop_counting(call) do
    {tracer, calls} = Process.get(__MODULE__)
    :erlang.trace_pattern(call, false, [:local])
    calls = List.delete(calls, call)
    Process.put(__MODULE__, {tracer, calls})
    if calls == [], do: stop_tracer(tracer)
  end

  @doc "Runs `fun`, and returns its result with the number of calls that it made to one function."
  def calls_to(module, function, arity, fun) do
    call = {module, function, arity}
    count_calls(call)

    try do
      result = fun.()
      {result, counted_calls(call)}
    after
      stop_counting(call)
    end
  end

  defp start_tracer do
    tracer = spawn_link(fn -> count_traces(%{}) end)
    assert :erlang.trace(self(), true, [{:tracer, tracer} | @traced]) == 1
    tracer
  end

  # The trace of a process that the caller spawned ends with its tracer.
  defp stop_tracer(tracer) do
    Process.delete(__MODULE__)
    :erlang.trace(self(), false, @traced)
    Process.unlink(tracer)
    Process.exit(tracer, :kill)
  end

  # Answers when all traces so far have arrived.
  defp ask(tracer, request) do
    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    send(tracer, {request, self(), ref})
    assert_receive {^ref, answer}
    answer
  end

  defp count_traces(counts) do
    receive do
      {:trace, _pid, :call, call} ->
        count_traces(Map.update(counts, call, 1, &(&1 + 1)))

      {{:count, call}, from, ref} ->
        send(from, {ref, Map.get(counts, call, 0)})
        count_traces(counts)

      {{:reset, call}, from, ref} ->
        send(from, {ref, :ok})
        count_traces(Map.delete(counts, call))
    end
  end
end

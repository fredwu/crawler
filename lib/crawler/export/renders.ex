defmodule Crawler.Export.Renders do
  @moduledoc false

  # Renders a sealed snapshot's artifacts with bounded concurrency inside the
  # finalizer execution.
  #
  # Each rewritten artifact renders in a linked helper process. The executor
  # reserves the helper's workspace with the helper as a second holder, so the
  # helper has its own hold and the receipt is charged once. The workspace is
  # sized by `Finalizer.workspace/2`; a render that reaches the sized limit
  # retries once under the full analysis budget. A second receipt, held the
  # same way, pays the helper's copy of its snapshot slice. Both are reserved
  # before the helper allocates and stay charged until the executor and the
  # helper have released them.
  #
  # Only the executor calls the Store and the filesystem: it narrows each
  # workspace to its output, stages the output, and links copied artifacts.
  # At most `:workers` renders run at once. When credit is short, the executor
  # first stages a finished render, which releases credit, and asks again; with
  # no render in flight it waits through the Store's credit back-off. Artifacts
  # start in snapshot order, and a failure reports the first failing artifact
  # in that order, as a serial render would.

  alias Crawler.Deadline
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Plan
  alias Crawler.Export.Runtime
  alias Crawler.Store

  @short [:credit_busy, {:limit, :arena_capacity}, {:limit, :max_retained_bytes}]
  @retry [{:limit, :analysis_bytes}, {:limit, :receipt_capacity}]
  # The helper's process, the funding token, and the render message.
  @slice_overhead 16_384

  defstruct [:owned, :runtime, :snapshot, :staged, :limit, queue: [], running: %{}, failure: nil]

  def run(owned, runtime, %{snapshot: snapshot, staged: staged}, workers) do
    queue =
      snapshot.artifacts
      |> Enum.with_index()
      |> Enum.map(fn {{target, artifact}, index} -> {index, target, artifact, :sized} end)

    loop(%__MODULE__{
      owned: owned,
      runtime: runtime,
      snapshot: snapshot,
      staged: staged,
      limit: max(workers, 1),
      queue: queue
    })
  end

  defp loop(state) do
    cond do
      launchable?(state) ->
        case launch(state) do
          {:short, state} -> state |> await() |> loop()
          state -> loop(state)
        end

      map_size(state.running) > 0 ->
        state |> await() |> loop()

      state.failure ->
        elem(state.failure, 1)

      true ->
        :ok
    end
  end

  defp launchable?(%{queue: []}), do: false
  defp launchable?(%{running: running, limit: limit}) when map_size(running) >= limit, do: false
  defp launchable?(%{failure: nil}), do: true
  defp launchable?(%{queue: [{index, _, _, _} | _], failure: {failed, _}}), do: index < failed

  defp launch(%{queue: [{index, _, _, _} = item | queue]} = state) do
    case start(state, item) do
      {:running, entry} ->
        %{state | queue: queue, running: Map.put(state.running, entry.helper, entry)}

      :done ->
        %{state | queue: queue}

      :short ->
        {:short, state}

      {:error, _} = error ->
        fail(%{state | queue: queue}, index, error)
    end
  end

  defp start(state, {_index, target, %{render_mode: :copy} = artifact, _attempt}) do
    ops = [
      {:reserve, :snapshot, state.staged[artifact.source_handle].bytes, self()},
      {:funding, %{retained: [], backing: [], overlap: {:op, 0}, unavailable: 0}}
    ]

    case reserve(state, ops) do
      {:ok, [receipt, funding]} ->
        rendered = {state.snapshot.seal_token, target}

        try do
          case Runtime.link(
                 state.runtime,
                 state.snapshot,
                 target,
                 state.staged,
                 rendered,
                 funding
               ) do
            {:ok, _operation} -> :done
            error -> error
          end
        after
          Store.release_resource(receipt)
        end

      other ->
        other
    end
  end

  defp start(state, {index, target, artifact, attempt}) do
    metadata = state.staged[artifact.analysis_handle]
    edges = Map.get(state.snapshot.edges, target, %{})

    with {:ok, sized, full} <- Finalizer.workspace(metadata, edges),
         {:ok, copy} <- slice_bytes(state, target, artifact, edges) do
      bytes = if attempt == :sized, do: sized, else: full
      executor = self()
      receipt = state.runtime.recovery_receipt
      helper = spawn_link(fn -> helper(executor, receipt, target) end)

      ops = [
        {:reserve, :snapshot, bytes, helper},
        {:reserve, :snapshot, copy, helper},
        {:funding,
         %{
           retained: [{:op, 1}],
           backing: [],
           overlap: {:op, 0},
           unavailable: metadata.unavailable
         }, helper}
      ]

      case reserve(state, ops) do
        {:ok, [workspace, slice, funding]} ->
          monitor = Process.monitor(helper)
          {snapshot, staged} = slice(state, target, artifact, edges)
          send(helper, {:render, self(), funding, snapshot, staged})

          {:running,
           %{
             index: index,
             target: target,
             artifact: artifact,
             retry?: bytes < full,
             helper: helper,
             monitor: monitor,
             workspace: workspace,
             slice: slice,
             unavailable: metadata.unavailable
           }}

        other ->
          send(helper, :cancel)
          other
      end
    end
  end

  defp reserve(%{running: running} = state, ops) when map_size(running) == 0,
    do: Store.resources(state.owned, ops)

  defp reserve(state, ops) do
    case Store.try_resources(state.owned, ops) do
      {:error, reason} when reason in @short -> :short
      reply -> reply
    end
  end

  # The helper renders, replies, and exits. It ends with the executor, which
  # it monitors while it waits for work and to which it is linked.
  defp helper(executor, receipt, target) do
    monitor = Process.monitor(executor)

    receive do
      {:render, ^executor, funding, snapshot, staged} ->
        result =
          try do
            Runtime.render_output(receipt, snapshot, target, staged, funding)
          catch
            kind, reason -> {:raised, kind, reason, __STACKTRACE__}
          end

        send(executor, {:crawler_rendered, self(), result})

      :cancel ->
        :ok

      {:DOWN, ^monitor, :process, ^executor, _reason} ->
        :ok
    end
  end

  defp await(state) do
    deadline = state.owned.crawler_deadline

    receive do
      {:crawler_rendered, helper, result} when is_map_key(state.running, helper) ->
        {entry, running} = Map.pop!(state.running, helper)
        state = %{state | running: running}

        case exited(entry, deadline) do
          :ok -> settle(state, entry, result)
          error -> state |> release([entry]) |> stop(error)
        end

      {:DOWN, _monitor, :process, helper, _reason} when is_map_key(state.running, helper) ->
        {entry, running} = Map.pop!(state.running, helper)

        %{state | running: running}
        |> release([entry])
        |> fail(entry.index, {:error, :render_exit})
    after
      Deadline.remaining(deadline) -> stop(state, {:error, {:deadline, deadline.kind}})
    end
  end

  # Ends the render at once with `error`, whatever failed before it.
  defp stop(state, error), do: %{cancel_all(state) | queue: [], failure: {-1, error}}

  defp exited(entry, deadline) do
    receive do
      {:DOWN, monitor, :process, _helper, _reason} when monitor == entry.monitor -> :ok
    after
      Deadline.remaining(deadline) -> {:error, {:deadline, deadline.kind}}
    end
  end

  defp settle(state, entry, {:ok, %Plan{} = plan, bytes, _stats}) do
    release = [{entry.slice, entry.helper}, entry.slice, {entry.workspace, entry.helper}]
    size = :binary.referenced_byte_size(bytes)

    result =
      try do
        with {:ok, [:ok]} <-
               Store.resources(state.owned, [{:commit, entry.workspace, size}], release) do
          credit = %{
            retained: [],
            backing: [],
            overlap: entry.workspace,
            unavailable: entry.unavailable
          }

          Runtime.stage_output(
            state.runtime,
            plan,
            bytes,
            credit,
            {state.snapshot.seal_token, entry.target}
          )
        end
      after
        Store.release_resource(entry.workspace)
      end

    case result do
      {:ok, _operation} -> state
      error -> fail(state, entry.index, error)
    end
  end

  defp settle(state, %{retry?: true} = entry, {:error, reason}) when reason in @retry do
    state = release(state, [entry])
    %{state | queue: [{entry.index, entry.target, entry.artifact, :full} | state.queue]}
  end

  defp settle(state, entry, {:raised, kind, reason, stacktrace}) do
    state |> release([entry]) |> cancel_all()
    :erlang.raise(kind, reason, stacktrace)
  end

  defp settle(state, entry, error), do: state |> release([entry]) |> fail(entry.index, error)

  # Keeps the first failure in snapshot order: later renders are cancelled and
  # never start, and earlier ones still finish.
  defp fail(%{failure: {failed, _}} = state, index, _error) when failed <= index, do: state

  defp fail(state, index, error) do
    {later, running} =
      Enum.split_with(state.running, fn {_helper, entry} -> entry.index > index end)

    state = %{
      state
      | failure: {index, error},
        running: Map.new(running),
        queue: Enum.filter(state.queue, fn {queued, _, _, _} -> queued < index end)
    }

    cancel(state, Enum.map(later, &elem(&1, 1)))
  end

  defp cancel_all(state), do: %{cancel(state, Map.values(state.running)) | running: %{}}

  defp cancel(state, entries) do
    Enum.each(entries, fn entry ->
      Process.unlink(entry.helper)
      Process.exit(entry.helper, :kill)

      receive do
        {:DOWN, monitor, :process, _helper, _reason} when monitor == entry.monitor -> :ok
      end

      receive do
        {:crawler_rendered, helper, _result} when helper == entry.helper -> :ok
      after
        0 -> :ok
      end
    end)

    release(state, entries)
  end

  defp release(state, []), do: state

  defp release(state, entries) do
    entries
    |> Enum.flat_map(fn entry ->
      [
        {entry.slice, entry.helper},
        entry.slice,
        {entry.workspace, entry.helper},
        entry.workspace
      ]
    end)
    |> then(&Store.release_resources(state.owned, &1))

    state
  end

  # The helper's copy holds only what its render reads: the target's artifact,
  # its edges, the artifacts those edges name, and its two staged plans.
  defp slice(state, target, artifact, edges) do
    artifacts =
      Enum.reduce(edges, %{target => artifact}, fn {_id, edge}, artifacts ->
        case Map.fetch(state.snapshot.artifacts, edge.target) do
          {:ok, child} -> Map.put(artifacts, edge.target, child)
          :error -> artifacts
        end
      end)

    snapshot = %{state.snapshot | artifacts: artifacts, targets: %{}, edges: %{target => edges}}
    {snapshot, Map.take(state.staged, [artifact.source_handle, artifact.analysis_handle])}
  end

  # Measures the slice before it exists, from the terms it will copy. An
  # artifact that several edges name counts once per edge.
  defp slice_bytes(state, target, artifact, edges) do
    limit = state.owned.max_retained_bytes

    terms = [
      target,
      artifact,
      edges,
      state.staged[artifact.source_handle],
      state.staged[artifact.analysis_handle]
    ]

    with {:ok, bytes} <- measure_all(terms, limit) do
      Enum.reduce_while(edges, {:ok, bytes + @slice_overhead}, fn {_id, edge}, {:ok, bytes} ->
        case Plan.measure(Map.get(state.snapshot.artifacts, edge.target), limit) do
          {:ok, more} -> {:cont, {:ok, bytes + more + 96}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp measure_all(terms, limit) do
    Enum.reduce_while(terms, {:ok, 0}, fn term, {:ok, bytes} ->
      case Plan.measure(term, limit) do
        {:ok, more} -> {:cont, {:ok, bytes + more}}
        error -> {:halt, error}
      end
    end)
  end
end

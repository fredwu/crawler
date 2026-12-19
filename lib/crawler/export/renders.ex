defmodule Crawler.Export.Renders do
  @moduledoc false

  # Renders one batch of a sealed export's artifacts with bounded concurrency
  # inside the finalizer execution.
  #
  # Each rewritten artifact renders in a linked helper process. The executor
  # reserves the helper's workspace with the helper as a second holder, so the
  # helper has its own hold and the receipt is charged once. The workspace is
  # sized by `Finalizer.workspace/2`; a render that reaches the sized limit
  # retries once under the full analysis budget. A render that runs alone, and that
  # the retained budget cannot pay even then, takes what it has. A second receipt, held the
  # same way, pays the helper's copy of its snapshot slice. Both are reserved
  # before the helper allocates and stay charged until the executor and the
  # helper have released them.
  #
  # Only the executor calls the Store and the filesystem: it narrows each
  # workspace to its output, stages the output, and links copied artifacts.
  # At most `:workers` renders run at once. When credit is short, for a start or
  # for a write that was not applied, the executor first drains a render in
  # flight, which releases credit, and asks again. A finished output whose write
  # is short stays parked under its narrowed workspace, and nothing new starts
  # until it is staged. When no render is left to drain, the executor gives the
  # other parked outputs up and renders them again later, so that the last
  # request waits alone through the Store's credit back-off, as a serial render
  # would. Artifacts start in batch order, and a failure reports the first
  # failing artifact in that order.

  alias Crawler.Deadline
  alias Crawler.Export.Filesystem
  alias Crawler.Export.Finalizer
  alias Crawler.Export.Plan
  alias Crawler.Export.Runtime
  alias Crawler.Store
  alias Crawler.Store.ResourceManager

  @short [:credit_busy, {:limit, :arena_capacity}, {:limit, :max_retained_bytes}]
  @retry [{:limit, :analysis_bytes}, {:limit, :receipt_capacity}]
  # The helper's process, the funding token, and the render message.
  @slice_overhead 16_384

  defstruct [
    :owned,
    :runtime,
    :snapshot,
    :staged,
    :limit,
    previous_trap: false,
    queue: [],
    running: %{},
    linking: nil,
    parked: [],
    failure: nil
  ]

  def run(owned, runtime, %{snapshot: snapshot, staged: staged, targets: targets}, workers) do
    queue =
      targets
      |> Enum.with_index()
      |> Enum.map(fn {target, index} -> {index, target, snapshot.artifacts[target], :sized} end)

    previous_trap = Process.flag(:trap_exit, true)

    try do
      loop(%__MODULE__{
        owned: owned,
        runtime: runtime,
        snapshot: snapshot,
        staged: staged,
        limit: max(workers, 1),
        previous_trap: previous_trap,
        queue: queue
      })
    after
      Process.flag(:trap_exit, previous_trap)
    end
  end

  defp loop(state) do
    cond do
      state.parked != [] and is_nil(state.linking) ->
        state |> stage_parked() |> loop()

      launchable?(state) ->
        case launch(state) do
          {:short, state} -> state |> await() |> loop()
          state -> loop(state)
        end

      in_flight?(state) ->
        state |> await() |> loop()

      state.failure ->
        elem(state.failure, 1)

      true ->
        :ok
    end
  end

  defp in_flight(%{running: running, linking: nil}), do: map_size(running)
  defp in_flight(%{running: running}), do: map_size(running) + 1
  defp in_flight?(state), do: in_flight(state) > 0

  defp launchable?(%{queue: []}), do: false
  defp launchable?(%{parked: [_ | _]}), do: false

  defp launchable?(state),
    do: in_flight(state) < state.limit and next_eligible?(state) and not link_blocked?(state)

  defp next_eligible?(%{failure: nil}), do: true
  defp next_eligible?(%{queue: [{index, _, _, _} | _], failure: {failed, _}}), do: index < failed

  defp link_blocked?(%{linking: nil}), do: false
  defp link_blocked?(%{queue: [{_, _, %{render_mode: :copy}, _} | _]}), do: true
  defp link_blocked?(_state), do: false

  defp launch(%{queue: [{index, _, _, _} = item | queue]} = state) do
    case start(state, item) do
      {:running, entry} ->
        %{state | queue: queue, running: Map.put(state.running, entry.helper, entry)}

      {:linking, entry} ->
        %{state | queue: queue, linking: entry}

      :short ->
        {:short, state}

      {:error, {:limit, :max_retained_bytes}} when elem(item, 3) != :rest ->
        launch(%{state | queue: [put_elem(item, 3, :rest) | queue]})

      {:error, _} = error ->
        fail(%{state | queue: queue}, index, error)
    end
  end

  defp start(state, {index, target, %{render_mode: :copy} = artifact, _attempt}) do
    ops = [
      {:reserve, :snapshot, state.staged[artifact.source_handle].bytes, self()},
      {:funding, %{retained: [], backing: [], overlap: {:op, 0}, unavailable: 0}}
    ]

    case reserve(state, ops) do
      {:ok, [receipt, funding]} ->
        start_link(state, index, target, receipt, funding)

      other ->
        other
    end
  end

  defp start(state, {index, target, artifact, attempt}) do
    metadata = state.staged[artifact.analysis_handle]
    edges = Map.get(state.snapshot.edges, target, %{})

    with {:ok, sized, full} <- Finalizer.workspace(metadata, edges),
         {:ok, copy} <- slice_bytes(state, target, artifact, edges) do
      full = max(sized, min(full, room(state, copy)))
      bytes = if attempt == :sized, do: sized, else: full
      executor = self()
      receipt = state.runtime.recovery_receipt
      helper = spawn_link(fn -> helper(executor, receipt, target) end)

      ops = [
        {:reserve, :snapshot, copy, helper},
        {if(attempt == :rest, do: :reserve_up_to, else: :reserve), :snapshot, bytes, helper},
        {:funding,
         %{
           retained: [{:op, 0}],
           backing: [],
           overlap: {:op, 1},
           unavailable: metadata.unavailable
         }, helper}
      ]

      case reserve(state, ops) do
        {:ok, [slice, workspace, funding]} ->
          workspace = receipt(workspace)
          monitor = Process.monitor(helper)
          {snapshot, staged} = slice(state, target, artifact, edges)
          send(helper, {:render, self(), funding, snapshot, staged})

          {:running,
           %{
             index: index,
             target: target,
             artifact: artifact,
             attempt: attempt,
             retry?: attempt == :sized and bytes < full,
             helper: helper,
             monitor: monitor,
             workspace: workspace,
             slice: slice,
             unavailable: metadata.unavailable
           }}

        other ->
          Process.unlink(helper)
          send(helper, :cancel)
          flush_exit(helper)
          other
      end
    end
  end

  defp receipt({receipt, _capacity}), do: receipt
  defp receipt(receipt), do: receipt

  # What the execution can hold for one render beside its slice and the
  # finalizer's own receipts.
  defp room(state, copy), do: div(7 * ResourceManager.envelope(state.owned), 8) - copy

  defp reserve(state, ops) do
    if in_flight(state) == 0,
      do: Store.resources(state.owned, ops),
      else: try_reserve(state.owned, ops)
  end

  defp try_reserve(owned, ops) do
    case Store.try_resources(owned, ops) do
      {:error, reason} when reason in @short -> :short
      reply -> reply
    end
  end

  # A copy beside renders in flight does not wait for credit that they hold.
  # Custody is taken in the executor; only the filesystem call runs in a linked
  # helper so concurrent renders can continue without waiting on disk verification.
  defp start_link(state, index, target, receipt, funding) do
    mode = if in_flight(state) == 0, do: :wait, else: :try
    rendered = {state.snapshot.seal_token, target}

    case Runtime.begin_link(
           state.runtime,
           state.snapshot,
           target,
           state.staged,
           rendered,
           funding,
           mode
         ) do
      {:ok, spec} ->
        spawn_link_helper(state, index, target, receipt, rendered, spec)

      {:unapplied, _error} ->
        Store.release_resource(receipt)
        :short

      error ->
        Store.release_resource(receipt)
        error
    end
  end

  defp spawn_link_helper(state, index, target, receipt, rendered, spec) do
    executor = self()
    filesystem = state.runtime.filesystem
    timeout = Deadline.remaining(state.owned.crawler_deadline)
    helper = spawn_link(fn -> run_link_helper(executor, filesystem, spec, timeout) end)
    monitor = Process.monitor(helper)

    {:linking,
     %{
       index: index,
       target: target,
       helper: helper,
       monitor: monitor,
       receipt: receipt,
       operation: spec.operation,
       rendered: rendered
     }}
  end

  defp run_link_helper(executor, filesystem, spec, timeout) do
    result =
      try do
        Filesystem.link(
          filesystem,
          spec.operation,
          {:source, spec.source_path},
          {:archive, spec.archive_path},
          spec.bytes,
          timeout
        )
      catch
        kind, reason -> {:raised, kind, reason, __STACKTRACE__}
      end

    send(executor, {:crawler_linked, self(), result})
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
    link_helper = if state.linking, do: state.linking.helper

    receive do
      {:crawler_rendered, helper, result} when is_map_key(state.running, helper) ->
        {entry, running} = Map.pop!(state.running, helper)
        handle_rendered(%{state | running: running}, entry, result, deadline)

      {:crawler_linked, ^link_helper, result} when is_pid(link_helper) ->
        handle_linked(%{state | linking: nil}, state.linking, result, deadline)

      {:DOWN, _monitor, :process, helper, _reason} when is_map_key(state.running, helper) ->
        {entry, running} = Map.pop!(state.running, helper)
        handle_render_down(%{state | running: running}, entry, deadline)

      {:DOWN, _monitor, :process, ^link_helper, _reason} when is_pid(link_helper) ->
        handle_link_down(%{state | linking: nil}, state.linking, deadline)

      {:EXIT, pid, reason}
      when not is_map_key(state.running, pid) and pid != link_helper and
             state.previous_trap == false and reason != :normal ->
        cancel_all(state)
        exit(reason)
    after
      Deadline.remaining(deadline) -> stop(state, {:error, {:deadline, deadline.kind}})
    end
  end

  defp handle_rendered(state, entry, result, deadline) do
    case exited(entry, deadline) do
      :ok -> settle(state, entry, result)
      {:down_timeout, error} -> state |> cancel([entry]) |> stop(error)
      error -> state |> release([entry]) |> stop(error)
    end
  end

  defp handle_render_down(state, entry, deadline) do
    case await_exit(entry, deadline) do
      :ok -> state |> release([entry]) |> stop({:error, :render_exit})
      error -> state |> release([entry]) |> stop(error)
    end
  end

  defp handle_linked(state, entry, result, deadline) do
    case exited(entry, deadline) do
      :ok -> settle_link(state, entry, result)
      {:down_timeout, error} -> state |> cancel_link(entry) |> stop(error)
      error -> state |> release_link(entry) |> stop(error)
    end
  end

  defp handle_link_down(state, entry, deadline) do
    case await_exit(entry, deadline) do
      :ok -> state |> release_link(entry) |> stop({:error, :render_exit})
      error -> state |> release_link(entry) |> stop(error)
    end
  end

  defp settle_link(state, entry, {:raised, kind, reason, stacktrace}) do
    state |> release_link(entry) |> cancel_all()
    :erlang.raise(kind, reason, stacktrace)
  end

  defp settle_link(state, entry, result) do
    finished =
      try do
        Runtime.finish_link(result, state.runtime, entry.operation, entry.rendered)
      after
        Store.release_resource(entry.receipt)
      end

    if match?({:ok, _operation}, finished), do: state, else: fail(state, entry.index, finished)
  end

  # Ends the render at once with `error`, whatever failed before it.
  defp stop(state, error), do: %{cancel_all(state) | queue: [], failure: {-1, error}}

  defp exited(entry, deadline) do
    case await_down(entry, deadline) do
      :ok -> await_exit(entry, deadline)
      error -> {:down_timeout, error}
    end
  end

  defp await_down(entry, deadline) do
    monitor = entry.monitor

    receive do
      {:DOWN, ^monitor, :process, _helper, _reason} -> :ok
    after
      Deadline.remaining(deadline) -> {:error, {:deadline, deadline.kind}}
    end
  end

  defp await_exit(entry, deadline) do
    helper = entry.helper

    receive do
      {:EXIT, ^helper, _reason} -> :ok
    after
      Deadline.remaining(deadline) -> {:error, {:deadline, deadline.kind}}
    end
  end

  defp flush_exit(helper) do
    receive do
      {:EXIT, ^helper, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp settle(state, entry, {:ok, %Plan{} = plan, bytes, _stats}) do
    release = [{entry.slice, entry.helper}, entry.slice, {entry.workspace, entry.helper}]
    commit = {:commit, entry.workspace, :binary.referenced_byte_size(bytes)}

    case Store.resources(state.owned, [commit], release) do
      {:ok, [:ok]} ->
        %{state | parked: state.parked ++ [{entry, plan, bytes}]}

      error ->
        Store.release_resource(entry.workspace)
        fail(state, entry.index, error)
    end
  end

  defp settle(state, %{retry?: true} = entry, {:error, reason}) when reason in @retry do
    state |> release([entry]) |> requeue(entry, :full)
  end

  # The rest of the credit was not enough.
  defp settle(state, %{attempt: :rest} = entry, {:error, reason}) when reason in @retry do
    error = {:error, {:limit, :max_retained_bytes}}
    state |> release([entry]) |> fail(entry.index, error)
  end

  defp settle(state, entry, {:raised, kind, reason, stacktrace}) do
    state |> release([entry]) |> cancel_all()
    :erlang.raise(kind, reason, stacktrace)
  end

  defp settle(state, entry, error), do: state |> release([entry]) |> fail(entry.index, error)

  # Stages the first parked output. It waits for credit only when nothing that
  # this executor holds can be released first.
  defp stage_parked(%{parked: [{entry, plan, bytes} | rest]} = state) do
    alone? = map_size(state.running) == 0 and rest == []

    credit = %{
      retained: [],
      backing: [],
      overlap: entry.workspace,
      unavailable: entry.unavailable
    }

    rendered = {state.snapshot.seal_token, entry.target}
    mode = if alone?, do: :wait, else: :try

    case Runtime.stage_output(state.runtime, plan, bytes, credit, rendered, mode) do
      {:unapplied, _error} when map_size(state.running) > 0 ->
        await(state)

      {:unapplied, _error} ->
        give_up_last(state)

      result ->
        Store.release_resource(entry.workspace)
        state = %{state | parked: rest}
        if match?({:ok, _operation}, result), do: state, else: fail(state, entry.index, result)
    end
  end

  defp give_up_last(state) do
    {{entry, _plan, _bytes}, parked} = List.pop_at(state.parked, -1)
    Store.release_resource(entry.workspace)
    requeue(%{state | parked: parked}, entry, entry.attempt)
  end

  defp requeue(state, entry, attempt) do
    item = {entry.index, entry.target, entry.artifact, attempt}
    %{state | queue: Enum.sort_by([item | state.queue], &elem(&1, 0))}
  end

  # Keeps the first failure in snapshot order: later renders are cancelled and
  # never start, and earlier ones still finish.
  defp fail(%{failure: {failed, _}} = state, index, _error) when failed <= index, do: state

  defp fail(state, index, error) do
    {later, running} =
      Enum.split_with(state.running, fn {_helper, entry} -> entry.index > index end)

    {late, parked} = Enum.split_with(state.parked, fn {entry, _, _} -> entry.index > index end)
    release_parked(late)

    state = %{
      state
      | failure: {index, error},
        running: Map.new(running),
        parked: parked,
        queue: Enum.filter(state.queue, fn {queued, _, _, _} -> queued < index end)
    }

    cancel(state, Enum.map(later, &elem(&1, 1)))
  end

  defp cancel_all(state) do
    release_parked(state.parked)
    state = cancel_link(state, state.linking)
    %{cancel(state, Map.values(state.running)) | running: %{}, linking: nil, parked: []}
  end

  defp cancel_link(state, nil), do: state

  defp cancel_link(state, entry) do
    Process.unlink(entry.helper)
    Process.exit(entry.helper, :kill)

    receive do
      {:DOWN, monitor, :process, _helper, _reason} when monitor == entry.monitor -> :ok
    end

    flush_exit(entry.helper)

    receive do
      {:crawler_linked, helper, _result} when helper == entry.helper -> :ok
    after
      0 -> :ok
    end

    release_link(state, entry)
  end

  defp release_link(state, entry) do
    Store.release_resource(entry.receipt)
    state
  end

  defp release_parked(parked),
    do: Enum.each(parked, fn {entry, _, _} -> Store.release_resource(entry.workspace) end)

  defp cancel(state, entries) do
    Enum.each(entries, fn entry ->
      Process.unlink(entry.helper)
      Process.exit(entry.helper, :kill)

      receive do
        {:DOWN, monitor, :process, _helper, _reason} when monitor == entry.monitor -> :ok
      end

      flush_exit(entry.helper)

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
      Enum.reduce(edges, %{target => artifact}, fn {{child, _url}, _indexes}, artifacts ->
        case Map.fetch(state.snapshot.artifacts, child) do
          {:ok, found} -> Map.put(artifacts, child, found)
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
      Enum.reduce_while(edges, {:ok, bytes + @slice_overhead}, fn {{child, _url}, _indexes},
                                                                  {:ok, bytes} ->
        case Plan.measure(Map.get(state.snapshot.artifacts, child), limit) do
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

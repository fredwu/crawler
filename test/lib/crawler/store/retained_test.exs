defmodule Crawler.Store.RetainedTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Crawler.Export.Manifest
  alias Crawler.Export.Plan
  alias Crawler.Job.Outcome
  alias Crawler.Store.Export
  alias Crawler.Store.Retained

  @limit 67_108_864
  @large 10_000
  # A walk's continuation, with the garbage that batches of entries leave and
  # the second heap that a collection needs.
  @heap 8 * 65_536

  test "a map of as many entries as an archive may hold is measured" do
    map = Map.new(1..@large, &{&1, :value})

    assert {:ok, copy} = Retained.copy_bytes(map, @limit)
    assert {:ok, retained} = Retained.bytes(map, @limit)
    assert {:ok, returned} = Retained.return_bytes(map, nil, @limit)

    flat = 8 * :erts_debug.flat_size(map)
    assert copy >= flat
    assert retained >= flat
    assert returned >= flat
    assert {:error, {:limit, :max_retained_bytes}} = Retained.copy_bytes(map, copy - 1)
  end

  test "two nested maps of several hundred entries are measured" do
    inner = Map.new(1..600, &{&1, :value})
    outer = Map.new(1..600, &{&1, :value}) |> Map.put(0, inner)

    assert {:ok, bytes} = Retained.copy_bytes(outer, @limit)
    assert bytes >= 8 * :erts_debug.flat_size(outer)
  end

  test "the Store visits fewer terms than another process" do
    test = self()
    list = Enum.to_list(1..150_000)
    :persistent_term.put(__MODULE__, list)
    on_exit(fn -> :persistent_term.erase(__MODULE__) end)

    measure = fn ->
      list = :persistent_term.get(__MODULE__)

      [
        Retained.bytes(list, @limit),
        Retained.copy_bytes(list, @limit),
        Retained.return_bytes(list, nil, @limit)
      ]
    end

    :sys.replace_state(Crawler.Store, fn state ->
      send(test, {:measured, measure.()})
      state
    end)

    limited = {:error, {:limit, :max_retained_bytes}}
    assert_receive {:measured, [^limited, ^limited, ^limited]}
    assert [{:ok, _bytes}, {:ok, _copy}, {:ok, _returned}] = measure.()
    assert Retained.bytes([list | Enum.to_list(1..2_000_000)], @limit) == limited
  end

  # The continuation tariff rests on the VM's iterator batch. A VM that returns
  # larger batches must fail here.
  test "a map iterator never holds more entries than the walk pays for" do
    for size <- [32, 33, 1_000, @large, 200_000] do
      map = Map.new(1..size, &{&1, &1})
      largest = largest_batch(:maps.iterator(map), 0)
      assert largest <= Retained.iterator_batch(), "#{size} entries: #{largest}"
    end
  end

  test "the walk's own memory does not grow with the map" do
    for size <- [@large, 20 * @large] do
      key = {__MODULE__, size}
      # A literal is not on the walking process's heap.
      :persistent_term.put(key, Map.new(1..size, &{&1, :value}))
      on_exit(fn -> :persistent_term.erase(key) end)

      {pid, monitor} =
        :erlang.spawn_opt(
          fn -> exit({:measured, Retained.copy_bytes(:persistent_term.get(key), @limit)}) end,
          [
            :monitor,
            fullsweep_after: 0,
            max_heap_size: %{size: div(@heap, 8), kill: true, error_logger: false}
          ]
        )

      assert_receive {:DOWN, ^monitor, :process, ^pid, {:measured, result}}, 5_000
      assert match?({:ok, _}, result) or result == {:error, {:limit, :max_retained_bytes}}
    end
  end

  test "a measure is never below what a copy of the term takes" do
    binary = :binary.copy("x", 64)

    terms =
      for size <- [0, 1, 4, 31, 32, 33, 34, 40, 63, 64, 65, 100, 257, 1_000],
          value <- [:atom, 1, -5, 3.5, 1 <<< 70, make_ref(), self(), binary, {}, [], %{}, {1, 2}],
          do: [Map.new(1..size//1, &{&1, value}), Map.new(1..size//1, &{{&1}, value})]

    for term <- List.flatten(terms) do
      flat = 8 * :erts_debug.flat_size(term)
      assert {:ok, copy} = Retained.copy_bytes(term, @limit)
      assert {:ok, retained} = Retained.bytes(term, @limit)
      assert {:ok, planned} = Plan.measure(term_without_pids(term), @limit)
      assert copy >= flat, inspect(term, limit: 3)
      assert retained >= flat, inspect(term, limit: 3)
      assert planned >= 8 * :erts_debug.flat_size(term_without_pids(term))
    end
  end

  # A plan holds no process.
  defp term_without_pids(term),
    do: Map.new(term, fn {key, value} -> {key, if(is_pid(value), do: nil, else: value)} end)

  test "a manifest of ten thousand targets measures what its snapshot takes" do
    state = manifest(@large)
    seal = make_ref()

    targets = Map.keys(state.targets)
    assert {:ok, bytes} = Manifest.snapshot_bytes(state, seal, @limit)

    bytes =
      Enum.reduce(targets, bytes, fn target, bytes ->
        {:ok, more} = Manifest.artifact_bytes(state, target, @limit)
        bytes + more
      end)

    assert {:ok, sealed} = Manifest.seal(state, state.epoch, seal)
    assert sealed.metadata_bytes < state.metadata_bytes
    snapshot = Manifest.snapshot(sealed, targets)
    assert map_size(snapshot.artifacts) == @large
    assert bytes >= 8 * :erts_debug.flat_size(snapshot)
  end

  test "an export of ten thousand settled targets measures its seal" do
    state = failed_export(@large)

    proof = %{
      close_token: make_ref(),
      seal_token: make_ref(),
      owner_css_epoch: 0,
      quiescent?: true
    }

    finalizer = %{job(state.run) | kind: :finalize}
    assert {:ok, token, state} = Export.close(state, state.epoch, proof, finalizer)
    assert {:ok, [], nil, bytes} = Export.batch(state, nil, @limit)
    assert {:ok, sealed} = Export.seal(state, token)
    assert bytes >= 8 * :erts_debug.flat_size(Export.payload(sealed, []))
    assert map_size(sealed.manifest.targets) == @large
  end

  # Entries the iterator already took out of the map, without the chain's tail.
  defp largest_batch(iterator, largest) do
    case :maps.next(iterator) do
      :none ->
        largest

      batch ->
        {count, rest} = drain(batch, 0)
        largest_batch(rest, max(largest, count))
    end
  end

  defp drain({_key, _value, next}, count), do: drain(next, count + 1)
  defp drain(rest, count), do: {count, rest}

  defp manifest(count) do
    {:ok, state} = Manifest.new(public_id(0), make_ref(), limits())

    Enum.reduce(1..count, state, fn n, state ->
      target = make_ref()
      representation = make_ref()
      source = make_ref()
      path = "sources/" <> public_id(n)

      {:ok, state} = Manifest.admit(state, target, representation, make_ref())
      {:ok, state} = Manifest.reserve(state, source, :source, path, 1)
      {:ok, state} = Manifest.written(state, source)

      {:ok, state} =
        Manifest.put_response(state, representation, %{
          source_handle: source,
          source_ticket: source,
          source_revision: source,
          content_type: "text/plain",
          final_url: "https://example.test/#{n}"
        })

      {:ok, state} =
        Manifest.put_interpretation(state, target, %{
          public_id: public_id(n),
          source_revision: source,
          render_mode: :copy
        })

      {:ok, state} = Manifest.put_edges(state, target, %{})
      {:ok, state} = Manifest.settle(state, target, Outcome.new(:succeeded))
      state
    end)
  end

  defp failed_export(count) do
    run = {make_ref(), {make_ref(), nil, make_ref()}}
    {:ok, state} = Export.new(public_id(0), run, make_ref(), limits())

    Enum.reduce(1..count, state, fn _n, state ->
      job = job(run)
      {:ok, state} = Export.admit(state, state.epoch, job)
      {:ok, state} = Export.settle(state, state.epoch, job.id, Outcome.new(:failed, :network))
      state
    end)
  end

  defp job({scope, generation}) do
    %Crawler.Job{
      id: make_ref(),
      kind: :fetch,
      authority: {scope, generation, nil},
      representation_id: make_ref(),
      interpretation_id: make_ref()
    }
  end

  defp limits do
    %{
      max_targets: 20_000,
      max_representations: 10_000,
      max_artifacts: 10_000,
      max_edges: 100_000,
      max_manifest_bytes: 1_000_000_000,
      max_staged_bytes: 268_435_456,
      max_staged_metadata_bytes: 134_217_728,
      max_file_bytes: 33_554_432,
      max_files: 10_000
    }
  end

  defp public_id(n), do: n |> Integer.to_string() |> String.pad_leading(24, "0")
end

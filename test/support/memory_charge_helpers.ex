defmodule Crawler.MemoryChargeHelpers do
  @moduledoc false

  import ExUnit.Assertions

  alias Crawler.Analysis
  alias Crawler.Parser.Callbacks

  # The charge is at least 2 % above the heap and the binaries. The lowest margin
  # that a sweep over 12 sizes per text found is 13 %, on x86.
  @margin 1.02
  # 99.5 % of the sweep need a factor of at most 1, and one of the texts below 1.2.
  @copying 1.25
  @unlimited %{
    max_bytes: 10_485_760,
    max_total_bytes: 2_000_000_000,
    max_output_bytes: 2_000_000_000,
    max_facts: 10_000_000,
    max_regions: 10_000_000,
    max_occurrences: 10_000_000,
    max_edits: 10_000_000,
    max_xml_tokens: 10_000_000
  }

  def margin, do: @margin

  def assert_covered(source, options) do
    options = options(options)

    for {phase, work} <- phases(options) do
      {{budget, held}, live, heap} =
        traced(fn -> measure(work, source, options) end)

      binaries = max(held, live - byte_size(source))

      assert @margin * (heap + binaries) <= budget.peak,
             "#{phase} of #{byte_size(source)} bytes holds #{heap} bytes of heap and #{binaries} " <>
               "of binaries, and is charged #{budget.peak}"

      words = trunc(@copying * (budget.peak - binaries) / 8)

      assert survives?(fn -> work.(source, options) end, words),
             "#{phase} of #{byte_size(source)} bytes is charged #{budget.peak} bytes, and needs " <>
               "#{@copying} times that to be collected"
    end
  end

  def prepared(source, options) do
    in_process(fn -> measure(&prepare/2, source, options(options)) end)
  end

  # The charge of a rendering, with the heap and the binaries that it holds.
  def rendered(source, options, target) do
    test = self()

    task =
      Task.async(fn ->
        {:ok, {analysis, _groups, _members, collection}, _budget} = prepare(source, options)
        {:ok, bound} = Analysis.bind(collection, & &1.region)
        # The phases before it were charged more at a time.
        analysis = %{analysis | budget: %{analysis.budget | peak: analysis.budget.retained}}
        bound = %{bound | budget: %{bound.budget | peak: bound.budget.retained}}
        before = binaries()
        {:garbage_collection_info, start} = Process.info(self(), :garbage_collection_info)
        :erlang.trace(self(), true, [:garbage_collection, {:tracer, test}])
        resolver = &resolve(&1, target)
        {:ok, body, stats} = Analysis.render_with_stats(analysis, bound, resolver)
        {:garbage_collection_info, stop} = Process.info(self(), :garbage_collection_info)
        :erlang.trace(self(), false, [:garbage_collection])
        held = Map.drop(binaries(), Map.keys(before))
        assert is_binary(body) and bound.budget.limit > stats.budget.peak
        heap = max(heap_bytes(start), heap_bytes(stop))
        {stats.budget.peak, heap, Enum.sum(Map.values(held))}
      end)

    {peak, heap, binaries} = Task.await(task, 60_000)
    delivered = :erlang.trace_delivered(task.pid)
    {_live, heap} = collected(task.pid, delivered, {0, heap})
    {peak, heap, binaries}
  end

  defp resolve(occurrence, :online), do: {:online, occurrence.url}
  defp resolve(occurrence, :local), do: {:local, "files/#{occurrence.region}/a&b.html"}

  defp binaries do
    {:binary, binaries} = Process.info(self(), :binary)
    for {id, bytes, _count} <- binaries, into: %{}, do: {id, bytes}
  end

  def cards(count) do
    card =
      ~s|<li class="card" data-id="~"><a href="/products/~"><img src="/i/~.jpg" | <>
        ~s|srcset="/i/~-1.jpg 1x, /i/~-2.jpg 2x" alt="Item"></a><h3><a href="/products/~">| <>
        ~s|Item ~</a></h3><p class="price">$12.00</p>#{fill("lorem ipsum ", 600)}</li>|

    repeat(card, count)
  end

  # Runs the work, and returns with its result the most bytes of binaries that were
  # alive after one of its collections, and the most bytes of its heap. The size of
  # the binaries before a collection counts one once for each reference, so it says
  # nothing. A binary that the work drops before it returns counts. The process that
  # first uses a module also loads it, and holds its code, so another process does
  # the work before.
  def traced(work) do
    in_process(work)

    task =
      Task.async(fn ->
        receive do: (:start -> :ok)
        result = work.()
        {:garbage_collection_info, info} = Process.info(self(), :garbage_collection_info)
        {result, info}
      end)

    :erlang.trace(task.pid, true, [:garbage_collection])
    send(task.pid, :start)
    {result, last} = Task.await(task, 60_000)
    delivered = :erlang.trace_delivered(task.pid)
    {live, heap} = collected(task.pid, delivered, {0, heap_bytes(last)})
    {result, live, heap}
  end

  defp collected(pid, delivered, {live, heap}) do
    receive do
      {:trace, ^pid, event, info} ->
        heap = max(heap, heap_bytes(info))

        live =
          if event in [:gc_minor_end, :gc_major_end],
            do: max(live, 8 * (info[:bin_vheap_size] + info[:bin_old_vheap_size])),
            else: live

        collected(pid, delivered, {live, heap})

      {:trace_delivered, ^pid, ^delivered} ->
        {live, heap}
    end
  end

  defp heap_bytes(info),
    do: 8 * (info[:heap_block_size] + info[:old_heap_block_size] + info[:mbuf_size])

  # The binaries that the process refers to, without the source.
  def measure(work, source, options) do
    case work.(source, options) do
      {:ok, _result, budget} ->
        {:binary, binaries} = Process.info(self(), :binary)
        bytes = for {id, bytes, _count} <- binaries, uniq: true, do: {id, bytes}
        sum = bytes |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        {budget, max(sum - byte_size(source), 0)}

      error ->
        error
    end
  end

  defp analyze(source, options) do
    with {:ok, analysis} <- Analysis.analyze(source, options),
         do: {:ok, analysis, analysis.budget}
  end

  # What follows needs more than the terms of a stylesheet, which the groups read.
  defp phases(%{content_type: "text/css"}),
    do: [analysis: &analyze/2, groups: &group/2, all: &prepare/2]

  defp phases(_options), do: [analysis: &analyze/2, all: &prepare/2]

  defp group(source, options) do
    with {:ok, analysis} <- Analysis.analyze(source, options),
         {:ok, groups} <- Analysis.css_groups_result(analysis, options),
         do: {:ok, {analysis, groups}, groups.budget}
  end

  def prepare(source, options) do
    with {:ok, analysis} <- Analysis.analyze(source, options),
         {:ok, groups} <- Analysis.css_groups_result(analysis, options),
         {:ok, collection} <- Analysis.occurrences_result(analysis, options, groups),
         {:ok, groups, members, collection} <- Callbacks.prepare(analysis, options, collection),
         do: {:ok, {analysis, groups, members, collection}, collection.budget}
  end

  def analyzed(source, options) do
    defaults = Crawler.Limits.validate!(%{})
    limits = Map.merge(defaults, Map.new(Crawler.Limits.analysis(defaults)))

    in_process(fn ->
      case prepare(source, Map.merge(options(options), limits)) do
        {:ok, {_analysis, _groups, _members, collection}, budget} ->
          {budget, length(collection.occurrences)}

        error ->
          error
      end
    end)
  end

  def options(options) do
    @unlimited
    |> Map.merge(%{
      url: "https://example.test/dir/page",
      referrer_url: "https://example.test/dir/page",
      assets: ["js", "css", "images"]
    })
    |> Map.merge(options)
  end

  def repeat(unit, size) do
    if String.contains?(unit, "~"),
      do: Enum.map_join(1..size, &String.replace(unit, "~", Integer.to_string(&1))),
      else: String.duplicate(unit, size)
  end

  def closing({unit, close}, size), do: String.duplicate(unit, size) <> close
  def closing(close, _size), do: close

  def fill(unit, bytes), do: String.duplicate(unit, div(bytes, byte_size(unit)) + 1)

  def in_process(work), do: work |> Task.async() |> Task.await(60_000)

  defp survives?(work, words) do
    limit = %{size: words, kill: true, error_logger: false}

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          {:ok, _result, _budget} = work.()
          exit(:survived)
        end,
        [:monitor, max_heap_size: limit]
      )

    receive do
      {:DOWN, ^monitor, :process, ^pid, :survived} -> true
      {:DOWN, ^monitor, :process, ^pid, :killed} -> false
      {:DOWN, ^monitor, :process, ^pid, reason} -> flunk("the work failed: #{inspect(reason)}")
    end
  end
end

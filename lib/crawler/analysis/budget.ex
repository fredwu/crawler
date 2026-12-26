defmodule Crawler.Analysis.Budget do
  @moduledoc false
  # Pure allocation authority for one analysis pipeline. The input body backing
  # is owned by the caller; additional retained values and overlapping scratch
  # share `max_total_bytes`. Counters are cumulative and are never refunded.
  #
  # Data on the process heap is charged by `grow/4`, in words, with the garbage
  # and the room that the heap has while work runs. `begin_work/2` and
  # `finish_work/1` enclose the work of one phase. After it, the retained bytes
  # are only those of the data, and the next phase pays the rest again.

  @enforce_keys [:limit, :caps]
  defstruct [
    :limit,
    :caps,
    retained: 0,
    scratch: 0,
    peak: 0,
    counts: %{facts: 0, regions: 0, occurrences: 0, edits: 0}
  ]

  @type t :: %__MODULE__{
          limit: non_neg_integer() | :infinity,
          caps: map(),
          retained: non_neg_integer(),
          scratch: non_neg_integer(),
          peak: non_neg_integer(),
          counts: map()
        }
  @type result :: {:ok, t()} | {:error, {:limit, atom()}} | {:error, :invalid_budget_charge}

  @errors %{
    facts: :lexical_facts,
    regions: :source_regions,
    occurrences: :occurrences,
    edits: :edits
  }
  @tariffs %{
    tag: 512,
    attribute: 320,
    token: 384,
    json_container: 128,
    context: 512,
    occurrence: 1024,
    edit: 192,
    list_cell: 16,
    map_entry: 96,
    frame: 256,
    binary: 64
  }

  @doc "Accepts already-normalized Analysis limits; applies no defaults."
  def new(limits) do
    %__MODULE__{
      limit: Map.fetch!(limits, :max_total_bytes),
      caps: %{
        facts: Map.fetch!(limits, :max_facts),
        regions: Map.fetch!(limits, :max_regions),
        occurrences: Map.fetch!(limits, :max_occurrences),
        edits: Map.fetch!(limits, :max_edits)
      }
    }
  end

  @doc "For existing standalone wrappers only; native parser limits still apply."
  def unlimited do
    %__MODULE__{limit: :infinity, caps: Map.new(@errors, fn {key, _} -> {key, :infinity} end)}
  end

  @doc "Structure tariff; variable payload backing bytes must be charged separately."
  def cost(kind, count \\ 1) when is_integer(count) and count >= 0,
    do: Map.fetch!(@tariffs, kind) * count

  # A heap holds garbage beside its live data, and a collection copies the live data
  # to a second heap. The VM makes a heap at most 1.62 times as large when more than
  # three quarters of it are live, so the heap has up to 2.16 times its live data. A
  # collection of a full heap can make the second heap 1.62 times as large as the
  # first, also when little of it is live, and leave it so. `collect/1` undoes that,
  # so a word of live data pays 2.62 times a heap of 2.19 words.
  @heap_word 46
  @copied 2.62
  @limit_divisor 8 * @copied
  @collect_threshold 65_536
  @collect_min_step 256

  # The growth that a phase may leave on the heap, and beside it.
  @slack_words 8_192
  @binary_slack 4_096

  # A heap that is not collected again has up to about twice its live data.
  @kept_word 2 * 8
  @work_word @heap_word - @kept_word

  @doc """
  Runs `work` with full sweeps only in this process. A process that keeps an old
  heap holds the garbage of that heap, and allocates a third heap beside it.
  Afterwards a heap that the work grew has no garbage, so its owner can give back
  what the work took, also when the work failed.
  """
  def sweeping(work) do
    previous = Process.flag(:fullsweep_after, 0)
    outer = Process.put(__MODULE__, {0, 0, nil, 0})
    heap = heap_words()
    binaries = binary_words()

    try do
      work.()
    after
      {_foreign, _last, kept, _work} = Process.get(__MODULE__)
      if outer, do: Process.put(__MODULE__, outer), else: Process.delete(__MODULE__)

      # A caller that keeps the results of many small phases has a large heap, which
      # each collection reads.
      if heap_words() > (kept || room(heap)) or
           binary_words() > binaries + max(@binary_slack, div(binaries, 2)),
         do: :erlang.garbage_collect()

      Process.flag(:fullsweep_after, previous)
    end
  end

  # One step of the VM makes a heap less than two thirds larger.
  defp room(words), do: words + max(@slack_words, div(2 * words, 3))

  # The binaries that the process refers to or dropped, beside its heap.
  defp binary_words do
    {_, info} = Process.info(self(), :garbage_collection_info)
    info[:bin_vheap_size] + info[:bin_old_vheap_size]
  end

  @doc "Wraps a function of the caller, which `sweeping/1` work calls without the sweeps."
  def unswept(fun) when is_function(fun, 1) do
    {:garbage_collection, options} = Process.info(self(), :garbage_collection)
    outer = Keyword.fetch!(options, :fullsweep_after)

    fn argument ->
      inner = Process.flag(:fullsweep_after, outer)

      try do
        fun.(argument)
      after
        Process.flag(:fullsweep_after, inner)
      end
    end
  end

  # What a process takes to analyze an empty source, with the smallest heaps.
  @phase_bytes 163_840

  # What rendering takes beside its edits. The live data that it begins with pays
  # no more: the owner of an export funds a rendering by its references.
  @render_bytes 81_920

  @doc "Starts a phase that begins with live heap data of `words` words."
  @spec begin_work(t(), non_neg_integer()) :: result()
  def begin_work(%__MODULE__{} = budget, words),
    do: begin_work(budget, words, @phase_bytes + @work_word * words)

  # A collection while a function of the caller runs can make an old heap beside the
  # heap of the work.
  @generation_word 30

  @doc "What a rendering that begins with `words` takes while it calls the resolver."
  def generation(words), do: @generation_word * words

  @doc "Starts a rendering, as `begin_work/2` starts a phase."
  @spec begin_render(t(), non_neg_integer()) :: result()
  def begin_render(%__MODULE__{} = budget, words), do: begin_work(budget, words, @render_bytes)

  defp begin_work(budget, words, bytes) do
    with {:ok, budget} <- charge(budget, bytes) do
      if Process.get(__MODULE__), do: Process.put(__MODULE__, {foreign(words), 0, nil, 0})
      {:ok, %{budget | counts: Map.put(budget.counts, :heap, words)}}
    end
  end

  # What the caller has on the heap is not a part of the work. Neither is the garbage
  # that it left beside the results of the phases before, so that is collected.
  defp foreign(words) do
    if words > 0 and heap_words() > div(@heap_word * words, 16) + @slack_words,
      do: :erlang.garbage_collect()

    max(heap_words() - div(@heap_word * words, 16), 0)
  end

  @doc """
  Collects a heap that is larger than its charge allows. `grow/4` and `reserve/2`
  also do this, for the work that charges as it goes.
  """
  def collect(%__MODULE__{counts: %{heap: words}} = budget) do
    with {foreign, last, _kept, _work} <- Process.get(__MODULE__) do
      limit = foreign + (@phase_bytes + heap(words) + budget.scratch) / @limit_divisor
      held = heap_words()
      if held > limit and held > last, do: shrink_process(foreign, limit)
    end

    budget
  end

  def collect(budget), do: budget

  # The first collection sizes the heap for the garbage too. A heap that stays too
  # large has more live data than its charge, such as data of the caller. The VM makes
  # it up to 1.62 times as large when little of it is free, and that must not collect
  # it again, or it is collected at each step.
  defp shrink_process(foreign, limit) do
    :erlang.garbage_collect()
    if heap_words() > limit, do: :erlang.garbage_collect()
    Process.put(__MODULE__, {foreign, div(5 * heap_words(), 3), nil, 0})
  end

  defp heap_words do
    {:total_heap_size, words} = Process.info(self(), :total_heap_size)
    words
  end

  @doc "Ends a phase. Returns the budget and the words of its live heap data."
  @spec finish_work(t()) :: {t(), non_neg_integer()}
  def finish_work(%__MODULE__{} = budget) do
    {words, counts} = Map.pop!(budget.counts, :heap)
    retained = budget.retained - @phase_bytes - @work_word * words

    keep(words)
    {%{budget | counts: counts, retained: retained}, words}
  end

  # The heap that the results need, with the room that a collection leaves.
  defp keep(words) do
    with {foreign, last, _kept, work} <- Process.get(__MODULE__),
         do: Process.put(__MODULE__, {foreign, last, room(foreign) + div(4 * words, 3), work})
  end

  @doc "Ends a rendering, which leaves only its output."
  @spec finish_render(t(), non_neg_integer()) :: t()
  def finish_render(%__MODULE__{} = budget, words) do
    {held, counts} = Map.pop!(budget.counts, :heap)
    retained = budget.retained - @render_bytes - heap(held - words)
    keep(words)
    %{budget | counts: counts, retained: retained}
  end

  @doc """
  Bytes of process heap for live data of `words` words, with its garbage and the
  room that the VM keeps. It includes no off-heap binary.
  """
  def heap(words, count \\ 1) when is_integer(words) and words >= 0,
    do: @heap_word * words * count

  @doc "Bytes for one new binary: up to 64 bytes are on the process heap."
  def heap_binary(bytes), do: heap(binary_words(bytes)) + binary_bytes(bytes)

  @doc "The heap words of one new binary."
  def binary_words(bytes) when bytes <= 64, do: 2 + div(bytes + 7, 8)
  def binary_words(_bytes), do: 6

  @doc "The bytes of one new binary that are not on the heap."
  def binary_bytes(bytes) when bytes <= 64, do: 0
  def binary_bytes(bytes), do: bytes

  @doc "Charge permanent heap data of `words` words, and `bytes` beside the heap."
  @spec grow(t(), non_neg_integer(), non_neg_integer(), keyword(non_neg_integer())) :: result()
  def grow(%__MODULE__{} = budget, words, bytes \\ 0, counters \\ [])
      when is_integer(words) and words >= 0 and is_integer(bytes) and bytes >= 0 do
    delta = @heap_word * words + bytes
    next_retained = budget.retained + delta
    total = next_retained + budget.scratch

    if budget.limit != :infinity and total > budget.limit do
      {:error, {:limit, :analysis_bytes}}
    else
      grow_counts(budget, words, delta, next_retained, max(budget.peak, total), counters)
    end
  end

  defp grow_counts(budget, words, delta, next_retained, next_peak, []) do
    counts =
      case budget.counts do
        %{heap: held} = c -> %{c | heap: held + words}
        c -> c
      end

    next = %{budget | retained: next_retained, peak: next_peak, counts: counts}
    {:ok, maybe_collect(next, delta)}
  end

  defp grow_counts(budget, words, delta, next_retained, next_peak, [{key, amount}])
       when is_map_key(@errors, key) and is_integer(amount) and amount >= 0 do
    counts = budget.counts
    next_count = Map.fetch!(counts, key) + amount
    cap = Map.fetch!(budget.caps, key)

    if cap == :infinity or next_count <= cap do
      counts =
        case counts do
          %{heap: held} -> %{counts | key => next_count, heap: held + words}
          _ -> Map.put(counts, key, next_count)
        end

      next = %{budget | retained: next_retained, peak: next_peak, counts: counts}
      {:ok, maybe_collect(next, delta)}
    else
      {:error, {:limit, Map.fetch!(@errors, key)}}
    end
  end

  defp grow_counts(budget, words, delta, next_retained, next_peak, counters) do
    with {:ok, counts} <- count_changes(budget, counters) do
      counts =
        case counts do
          %{heap: held} -> %{counts | heap: held + words}
          _ -> counts
        end

      next = %{budget | retained: next_retained, peak: next_peak, counts: counts}
      {:ok, maybe_collect(next, delta)}
    end
  end

  @doc "What `later` has charged beyond `budget`."
  def growth(%__MODULE__{} = later, %__MODULE__{} = budget),
    do: {later.retained - budget.retained, words(later) - words(budget)}

  @doc "Release a growth once its values cease to be live."
  def shrink(%__MODULE__{} = budget, {bytes, words}),
    do: refund(add_heap(budget, -words), bytes)

  @doc "Release heap data of `words` words once it ceases to be live."
  def shrink_heap(budget, words), do: shrink(budget, {heap(words), words})

  defp maybe_collect(%__MODULE__{counts: %{heap: _held}} = budget, delta) do
    case Process.get(__MODULE__) do
      {foreign, last, kept, work} ->
        next = work + max(delta, @collect_min_step)

        if next >= @collect_threshold do
          Process.put(__MODULE__, {foreign, last, kept, 0})
          collect(budget)
        else
          Process.put(__MODULE__, {foreign, last, kept, next})
          budget
        end

      _other ->
        budget
    end
  end

  defp maybe_collect(budget, _delta), do: budget

  defp add_heap(%{counts: %{heap: held}} = budget, words),
    do: %{budget | counts: %{budget.counts | heap: held + words}}

  defp add_heap(budget, _words), do: budget

  defp words(%{counts: counts}), do: Map.get(counts, :heap, 0)

  @doc "Reserve permanent allocation and cumulative counters before constructing it."
  @spec charge(t(), non_neg_integer(), keyword(non_neg_integer())) :: result()
  def charge(budget, bytes, counters \\ [])

  def charge(%__MODULE__{} = budget, bytes, []) when is_integer(bytes) and bytes >= 0 do
    with :ok <- capacity(budget, bytes) do
      next_retained = budget.retained + bytes

      {:ok,
       %{budget | retained: next_retained, peak: max(budget.peak, next_retained + budget.scratch)}}
    end
  end

  def charge(%__MODULE__{} = budget, bytes, counters) when is_integer(bytes) and bytes >= 0 do
    with {:ok, counts} <- count_changes(budget, counters),
         :ok <- capacity(budget, bytes) do
      next_retained = budget.retained + bytes

      {:ok,
       %{
         budget
         | retained: next_retained,
           peak: max(budget.peak, next_retained + budget.scratch),
           counts: counts
       }}
    end
  end

  def charge(_budget, _bytes, _counters), do: {:error, :invalid_budget_charge}

  def count(budget, key, amount \\ 1), do: charge(budget, 0, [{key, amount}])

  @doc "Reserve overlapping scratch before work. The caller retains its byte token."
  @spec reserve(t(), non_neg_integer()) :: result()
  def reserve(%__MODULE__{} = budget, 0), do: {:ok, budget}

  def reserve(%__MODULE__{} = budget, bytes) when is_integer(bytes) and bytes >= 0 do
    with :ok <- capacity(budget, bytes) do
      next_scratch = budget.scratch + bytes
      total = budget.retained + next_scratch

      {:ok,
       maybe_collect(%{budget | scratch: next_scratch, peak: max(budget.peak, total)}, bytes)}
    end
  end

  def reserve(_budget, _bytes), do: {:error, :invalid_budget_charge}

  @doc "Convert this reservation into retained bytes; unused capacity is released."
  @spec settle(t(), non_neg_integer(), non_neg_integer()) :: result()
  def settle(%__MODULE__{} = budget, 0, 0), do: {:ok, budget}

  def settle(%__MODULE__{} = budget, reserved, retained)
      when is_integer(reserved) and reserved >= 0 and is_integer(retained) and retained >= 0 do
    if reserved <= budget.scratch and retained <= reserved do
      {:ok, %{budget | scratch: budget.scratch - reserved, retained: budget.retained + retained}}
    else
      {:error, :invalid_budget_charge}
    end
  end

  def settle(_budget, _reserved, _retained), do: {:error, :invalid_budget_charge}

  def release(budget, 0), do: {:ok, budget}
  def release(budget, reserved), do: settle(budget, reserved, 0)

  @doc "Release retained authority only once the corresponding values cease to be live."
  def refund(%__MODULE__{} = budget, 0), do: {:ok, budget}

  def refund(%__MODULE__{} = budget, bytes) when is_integer(bytes) and bytes >= 0 do
    if bytes <= budget.retained,
      do: {:ok, %{budget | retained: budget.retained - bytes}},
      else: {:error, :invalid_budget_charge}
  end

  def refund(_budget, _bytes), do: {:error, :invalid_budget_charge}

  # Few documents need more than this for their bytes; one that does is analyzed
  # again with a larger share. A page is mostly text, so what it costs to collect its
  # references follows from what its tokens retain. The place in which a text names
  # its charset is read in a workspace of its own.
  @estimate_base 262_144
  @estimate_rates %{markup: 64, page: 16, style: 26, script: 16, text: 5, opaque: 0}
  @charset_workspace 327_680

  @doc """
  Runs `work` with a share of the budget that usually suffices for `bytes` of
  source, and again with four times as much while the share was too small. `work`
  must be safe to repeat. It receives the budget, with the rest held as if it were
  charged, the attempt, and a function that removes the held bytes from a budget that
  continues this one. The first attempt may make do with less than its share, and a
  later one waits for all of it, unless it is `:last`, for which no more can be had.
  """
  def with_estimate(budget, bytes, kind \\ :markup, work)

  def with_estimate(%__MODULE__{limit: :infinity} = budget, _bytes, _kind, work),
    do: work.(budget, 1, & &1)

  def with_estimate(%__MODULE__{} = budget, bytes, kind, work) do
    available = available(budget)
    attempt(budget, work, 1, estimate(available, bytes, kind), available)
  end

  # The limits that a larger share can change. A document that exceeds another one, such
  # as a count, does so in any share, and is not read again.
  @shared_limits [
    :analysis_bytes,
    :arena_capacity,
    :backing_capacity,
    :receipt_capacity,
    :retained_capacity
  ]

  defp attempt(budget, work, attempt, share, available) do
    held = available - share

    case work.(hold(budget, held), attempt, &unhold(&1, budget, held)) do
      {:error, {:limit, :max_retained_bytes}} = error when attempt == 1 ->
        error

      {:error, {:limit, :max_retained_bytes}} ->
        work.(budget, :last, & &1)

      {:error, {:limit, key}} when key in @shared_limits and held > 0 ->
        attempt(budget, work, attempt + 1, min(available, 4 * share), available)

      result ->
        result
    end
  end

  @doc """
  The share of `available` that usually suffices for `bytes` of source. `kind` is
  what the source is, or `{:collection, kind, retained}` for the references of one
  whose tokens retain `retained` bytes. `:text` and `:opaque` are for its decoding.
  """
  def estimate(available, bytes, kind \\ :markup),
    do: min(available, @estimate_base + share(kind, bytes))

  defp share({:collection, :page, retained}, bytes), do: min(40 * retained, 128 * bytes)
  defp share({:collection, :style, retained}, _bytes), do: 48 * retained
  defp share({:collection, :script, _retained}, bytes), do: 32 * bytes
  defp share({:collection, kind, _retained}, bytes), do: share(kind, bytes)
  defp share(:text, bytes), do: @charset_workspace + @estimate_rates.text * bytes
  defp share(kind, bytes), do: Map.fetch!(@estimate_rates, kind) * bytes

  defp hold(budget, held) do
    retained = budget.retained + held
    %{budget | retained: retained, peak: max(budget.peak, retained + budget.scratch)}
  end

  # The work's own peak is above the held bytes.
  defp unhold(%__MODULE__{} = budget, from, held) do
    retained = budget.retained - held

    %{
      budget
      | retained: retained,
        peak: max(from.peak, max(budget.peak - held, retained + budget.scratch))
    }
  end

  def available(%__MODULE__{limit: :infinity}), do: :infinity
  def available(%__MODULE__{} = budget), do: budget.limit - budget.retained - budget.scratch

  def snapshot(%__MODULE__{} = budget),
    do: Map.take(budget, [:limit, :retained, :scratch, :peak, :counts, :caps])

  @doc false
  def check_capacity(%__MODULE__{} = budget, bytes) when is_integer(bytes) and bytes >= 0,
    do: capacity(budget, bytes)

  defp capacity(%{limit: :infinity}, _bytes), do: :ok

  defp capacity(budget, bytes) do
    if budget.retained + budget.scratch + bytes <= budget.limit,
      do: :ok,
      else: {:error, {:limit, :analysis_bytes}}
  end

  defp count_changes(%{counts: counts}, []), do: {:ok, counts}

  defp count_changes(budget, [{key, amount}])
       when is_map_key(@errors, key) and is_integer(amount) and amount >= 0 do
    next = Map.fetch!(budget.counts, key) + amount
    cap = Map.fetch!(budget.caps, key)

    if cap == :infinity or next <= cap,
      do: {:ok, Map.put(budget.counts, key, next)},
      else: {:error, {:limit, Map.fetch!(@errors, key)}}
  end

  defp count_changes(budget, counters) do
    Enum.reduce_while(counters, {:ok, budget.counts}, fn
      {key, amount}, {:ok, counts}
      when is_map_key(@errors, key) and is_integer(amount) and amount >= 0 ->
        next = Map.fetch!(counts, key) + amount
        cap = Map.fetch!(budget.caps, key)

        if cap == :infinity or next <= cap,
          do: {:cont, {:ok, Map.put(counts, key, next)}},
          else: {:halt, {:error, {:limit, Map.fetch!(@errors, key)}}}

      _entry, _acc ->
        {:halt, {:error, :invalid_budget_charge}}
    end)
  end
end

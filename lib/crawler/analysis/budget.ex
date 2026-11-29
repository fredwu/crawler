defmodule Crawler.Analysis.Budget do
  @moduledoc """
  Pure allocation authority for one analysis pipeline. The input body backing is
  owned by the caller; additional retained values and overlapping scratch share
  `max_total_bytes`. Counters are cumulative and are never refunded.

  Data on the process heap is charged by `grow/4`, in words, with the garbage and
  the room that the heap has while work runs. `begin_work/2` and
  `finish_work/1` enclose the work of one phase. After it, the retained bytes are
  only those of the data, and the next phase pays the rest again.
  """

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

  # A heap holds garbage beside its live data until a collection, and the VM sizes
  # heaps ahead of their need. With full sweeps (see `sweeping/1`), the heap that a
  # scanner has stays below its charge. A collection copies the live data to a
  # second heap, and for that moment both can exceed the charge by about a half.
  # Both were measured over sizes of 10 to 1,400 units for each kind of text, on
  # ARM and on x86. The memory charge test holds the texts.
  @heap_word 80

  # The growth that a phase may leave on the heap, and beside it.
  @slack_words 4_096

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
    before = held_words()

    try do
      work.()
    after
      Process.flag(:fullsweep_after, previous)
      # A caller that keeps the results of many small phases has a large heap, which
      # each collection reads.
      if Enum.any?(Enum.zip(before, held_words()), &grown?/1), do: :erlang.garbage_collect()
    end
  end

  defp grown?({before, words}), do: words > before + max(@slack_words, div(before, 2))

  # The heap, and the binaries beside it that the process refers to or dropped.
  defp held_words do
    {_, info} = Process.info(self(), :garbage_collection_info)

    [
      info[:heap_block_size] + info[:old_heap_block_size],
      info[:bin_vheap_size] + info[:bin_old_vheap_size]
    ]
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
  @phase_bytes 81_920

  @doc "Starts a phase that begins with live heap data of `words` words."
  @spec begin_work(t(), non_neg_integer()) :: result()
  def begin_work(%__MODULE__{} = budget, words) do
    with {:ok, budget} <- charge(budget, @phase_bytes + @work_word * words),
         do: {:ok, %{budget | counts: Map.put(budget.counts, :heap, words)}}
  end

  @doc "Ends a phase. Returns the budget and the words of its live heap data."
  @spec finish_work(t()) :: {t(), non_neg_integer()}
  def finish_work(%__MODULE__{} = budget) do
    {words, counts} = Map.pop!(budget.counts, :heap)
    retained = budget.retained - @phase_bytes - @work_word * words
    {%{budget | counts: counts, retained: retained}, words}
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
  def grow(%__MODULE__{} = budget, words, bytes \\ 0, counters \\ []) do
    with {:ok, budget} <- charge(budget, heap(words) + bytes, counters),
         do: {:ok, add_heap(budget, words)}
  end

  @doc "What `later` has charged beyond `budget`."
  def growth(%__MODULE__{} = later, %__MODULE__{} = budget),
    do: {later.retained - budget.retained, words(later) - words(budget)}

  @doc "Release a growth once its values cease to be live."
  def shrink(%__MODULE__{} = budget, {bytes, words}),
    do: refund(add_heap(budget, -words), bytes)

  @doc "Release heap data of `words` words once it ceases to be live."
  def shrink_heap(budget, words), do: shrink(budget, {heap(words), words})

  defp add_heap(%{counts: %{heap: held}} = budget, words),
    do: %{budget | counts: %{budget.counts | heap: held + words}}

  defp add_heap(budget, _words), do: budget

  defp words(%{counts: counts}), do: Map.get(counts, :heap, 0)

  @doc "Reserve permanent allocation and cumulative counters before constructing it."
  @spec charge(t(), non_neg_integer(), keyword(non_neg_integer())) :: result()
  def charge(budget, bytes, counters \\ [])

  def charge(%__MODULE__{} = budget, bytes, counters) when is_integer(bytes) and bytes >= 0 do
    with {:ok, counts} <- count_changes(budget, counters),
         :ok <- capacity(budget, bytes) do
      {:ok, peak(%{budget | retained: budget.retained + bytes, counts: counts})}
    end
  end

  def charge(_budget, _bytes, _counters), do: {:error, :invalid_budget_charge}

  def count(budget, key, amount \\ 1), do: charge(budget, 0, [{key, amount}])

  @doc "Reserve overlapping scratch before work. The caller retains its byte token."
  @spec reserve(t(), non_neg_integer()) :: result()
  def reserve(%__MODULE__{} = budget, bytes) when is_integer(bytes) and bytes >= 0 do
    with :ok <- capacity(budget, bytes),
         do: {:ok, peak(%{budget | scratch: budget.scratch + bytes})}
  end

  def reserve(_budget, _bytes), do: {:error, :invalid_budget_charge}

  @doc "Convert this reservation into retained bytes; unused capacity is released."
  @spec settle(t(), non_neg_integer(), non_neg_integer()) :: result()
  def settle(%__MODULE__{} = budget, reserved, retained)
      when is_integer(reserved) and reserved >= 0 and is_integer(retained) and retained >= 0 do
    if reserved <= budget.scratch and retained <= reserved do
      {:ok, %{budget | scratch: budget.scratch - reserved, retained: budget.retained + retained}}
    else
      {:error, :invalid_budget_charge}
    end
  end

  def settle(_budget, _reserved, _retained), do: {:error, :invalid_budget_charge}

  def release(budget, reserved), do: settle(budget, reserved, 0)

  @doc "Release retained authority only once the corresponding values cease to be live."
  def refund(%__MODULE__{} = budget, bytes) when is_integer(bytes) and bytes >= 0 do
    if bytes <= budget.retained,
      do: {:ok, %{budget | retained: budget.retained - bytes}},
      else: {:error, :invalid_budget_charge}
  end

  def refund(_budget, _bytes), do: {:error, :invalid_budget_charge}

  # Few documents need more than this for their bytes; one that does is analyzed
  # again with its whole budget. Markup is charged for each reference that it has.
  @estimate_base 262_144
  @estimate_rates %{markup: 64, script: 32}

  @doc """
  Runs `work` with a share of the budget that usually suffices for `bytes` of
  source, and again with the whole budget when the share was too small. `work`
  must be safe to repeat. It receives the budget, with the rest held as if it
  were charged, the attempt (1 or 2), and a function that removes the held bytes
  from a budget that continues this one.
  """
  def with_estimate(budget, bytes, kind \\ :markup, work)

  def with_estimate(%__MODULE__{limit: :infinity} = budget, _bytes, _kind, work),
    do: work.(budget, 1, & &1)

  def with_estimate(%__MODULE__{} = budget, bytes, kind, work) do
    available = available(budget)
    held = available - estimate(available, bytes, kind)
    restore = &unhold(&1, budget, held)

    case work.(hold(budget, held), 1, restore) do
      {:error, {:limit, _key}} when held > 0 -> work.(budget, 2, & &1)
      result -> result
    end
  end

  @doc "The share of `available` that usually suffices for `bytes` of source."
  def estimate(available, bytes, kind \\ :markup),
    do: min(available, @estimate_base + Map.fetch!(@estimate_rates, kind) * bytes)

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

  defp capacity(%{limit: :infinity}, _bytes), do: :ok

  defp capacity(budget, bytes) do
    if budget.retained + budget.scratch + bytes <= budget.limit,
      do: :ok,
      else: {:error, {:limit, :analysis_bytes}}
  end

  defp peak(budget), do: %{budget | peak: max(budget.peak, budget.retained + budget.scratch)}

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

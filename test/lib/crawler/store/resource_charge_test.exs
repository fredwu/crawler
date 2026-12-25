defmodule Crawler.Store.ResourceChargeTest do
  use ExUnit.Case, async: true

  alias Crawler.Execution
  alias Crawler.Frontier
  alias Crawler.Frontier.Core
  alias Crawler.Store
  alias Crawler.Store.Holds
  alias Crawler.Store.Page
  alias Crawler.Store.Resources

  # The ledger's charge of each kind of record is compared with what the record
  # takes: its terms in the ledger, the Store's indexes of monitors and holds, the
  # rows of the grant table, the monitors, and the messages about its grants.
  @counts [1, 100, 10_000]
  @word 8
  # A message has a header beside its term.
  @message 16 * @word
  # What a `Process.monitor/1` takes in both processes.
  @monitor 30 * @word

  setup_all do
    {:ok, monitor: monitor_bytes()}
  end

  test "a monitor takes no more than the records pay for it", %{monitor: bytes} do
    assert bytes <= @monitor
  end

  for count <- @counts do
    test "the charge of #{count} arenas bounds what they take" do
      count = unquote(count)
      before = open(new(), [run(0)])
      assert_paid(before, open(before, List.duplicate(run(0), count)), count)
    end

    test "the charge of #{count} runs bounds what they take" do
      count = unquote(count)
      before = open(new(), List.duplicate(run(0), count))
      other = open(new(), for(n <- 1..count, do: run(n)))
      root = div(charged(other) - charged(before), count)
      taken = div(taken(other) - taken(before), count)
      assert taken <= root, "a run takes #{taken} bytes and is charged #{root}"
    end

    # An executor has a receipt, shares it with the Store, and ends. The Store then
    # holds it for the rest of the run.
    test "the charge of #{count} receipts bounds what they take" do
      count = unquote(count)
      before = open(new(), List.duplicate(run(0), count))
      own = reserve(before, self())
      assert_paid(before, own, count)
      granted = reserve(before, owner())
      assert_paid(before, granted, count)
      held = granted |> adopt() |> close()
      assert_paid(new(), held, count)
      assert charged(held) < charged(granted)
    end
  end

  for count <- @counts, size <- [24, 60, 1_000] do
    test "the charge of #{count} pages with a URL of #{size} bytes bounds their rows" do
      rows = :ets.new(:pages, [:ordered_set])
      empty = :ets.info(rows, :memory)

      pages =
        for n <- 1..unquote(count), into: MapSet.new() do
          url = String.pad_leading("#{n}", unquote(size), "https://charge.test/page/")

          page = %Page{
            url: url,
            processed: true,
            target_handle: make_ref(),
            storage_revision: make_ref(),
            source_revision: make_ref(),
            fetch_tag: "a"
          }

          :ets.insert(rows, {{n, url}, page})
          {url, make_ref()}
        end

      binaries = unquote(if size > 64, do: size, else: 0)
      taken = @word * (:ets.info(rows, :memory) - empty + :erts_debug.size_shared(pages))
      paid = Core.page_bytes(%{logical_key: String.duplicate("u", unquote(size))})
      assert div(taken, unquote(count)) + binaries <= paid
    end
  end

  test "the charge of a claim bounds what the Store keeps for its execution" do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    test = self()

    opts =
      %{url: "https://charge.test/claim", scope: scope, respect_robots: false}
      |> Crawler.Options.assign_defaults()
      |> Store.bind_run()

    :ok =
      Execution.run_job(opts, fn owned ->
        :sys.replace_state(Store, fn state ->
          send(test, {:claim, claim_words(state, owned)})
          state
        end)

        :ok
      end)

    assert_received {:claim, words}
    # The worker, the claim, and the execution each have a monitor, and a timer.
    assert @word * words + 4 * @monitor <= Frontier.claim_bytes()
  end

  # The records of one claim, beside the terms that the frontier pays.
  defp claim_words(state, %{execution_lease: lease, scheduler_claim: claim}) do
    execution = state.executions[lease]

    row =
      {lease, execution.worker, execution.deadline, execution.opts[:scope],
       execution.opts[:generation], self()}

    records = [
      execution,
      state.scheduler_workers[claim],
      state.scheduler.claims[claim],
      state.scheduler.frontier.claims[claim]
    ]

    entries = 8 * 12
    paid = [state.resources, state.scheduler.frontier.jobs]

    :erts_debug.size_shared([records | paid]) - :erts_debug.size_shared(paid) + entries +
      :erts_debug.flat_size(row) + 8
  end

  defp assert_paid(before, state, count) do
    paid = div(charged(state) - charged(before), count)
    taken = div(taken(state) - taken(before), count)
    assert taken <= paid, "a record takes #{taken} bytes and is charged #{paid}"
  end

  defp new do
    ledger = Resources.new(max_retained_bytes: 1_000_000_000)

    %{
      ledger: ledger,
      owner: owner(),
      rows: :ets.new(:rows, [:set]),
      arenas: [],
      monitors: %{},
      refs: %{},
      holds: %Holds{},
      messages: 0,
      next: 1
    }
  end

  defp owner, do: :c.pid(0, 1, 1)
  defp run(n), do: {n, {make_ref(), n, make_ref()}}

  # The Store has each term from a message of its own.
  defp received(term), do: term |> :erlang.term_to_binary() |> :erlang.binary_to_term()

  defp open(state, runs) do
    state = own_rows(state)

    Enum.reduce(runs, state, fn run, state ->
      lease = make_ref()
      executor = :c.pid(0, state.next, 2)

      {{:ok, arena}, ledger, effects} =
        Resources.acquire(state.ledger, received(run), lease, executor, 8_192, %{})

      effects(
        %{
          state
          | ledger: ledger,
            next: state.next + 1,
            arenas: [{arena, lease, executor} | state.arenas]
        },
        effects
      )
    end)
  end

  # A receipt of nothing, so that only its bookkeeping is charged.
  defp reserve(state, holder) do
    Enum.reduce(state.arenas, own_rows(state), fn {arena, lease, executor}, state ->
      holder = if holder == self(), do: executor, else: holder
      result = Resources.reserve(state.ledger, received(arena), lease, :source, 0, holder)
      {{:ok, _receipt}, ledger, effects} = result
      # The grant's delivery, and the reply that names it.
      effects(%{state | ledger: ledger, messages: state.messages + 2}, effects)
    end)
  end

  defp adopt(state) do
    Enum.reduce(Map.keys(state.ledger.receipts), own_rows(state), fn receipt, state ->
      {:ok, ledger, effects} = Resources.adopt(state.ledger, receipt, owner())
      holds = Holds.put(state.holds, received(receipt), :source)
      effects(%{state | ledger: ledger, holds: holds, messages: 0}, effects)
    end)
  end

  defp close(state) do
    receipts = state.ledger.receipts

    state =
      Enum.reduce(receipts, own_rows(state), fn {receipt, %{executor: executor}}, state ->
        {:ok, ledger, effects} = Resources.release(state.ledger, receipt, executor)
        effects(%{state | ledger: ledger}, effects)
      end)

    Enum.reduce(state.arenas, state, fn {arena, _lease, _executor}, state ->
      {:ok, ledger, effects} = Resources.close(state.ledger, arena)
      effects(%{state | ledger: ledger}, effects)
    end)
  end

  defp own_rows(state) do
    rows = :ets.new(:rows, [:set])
    :ets.insert(rows, :ets.tab2list(state.rows))
    %{state | rows: rows}
  end

  # What the Store does with them.
  defp effects(state, effects), do: Enum.reduce(effects, state, &effect/2)

  defp effect({:monitor, pid}, state) do
    if Map.has_key?(state.monitors, pid) do
      state
    else
      ref = make_ref()
      refs = Map.put(state.refs, ref, pid)
      %{state | monitors: Map.put(state.monitors, pid, ref), refs: refs}
    end
  end

  defp effect({:demonitor, pid}, state) do
    {ref, monitors} = Map.pop(state.monitors, pid)
    %{state | monitors: monitors, refs: Map.delete(state.refs, ref)}
  end

  defp effect({:put_arena, arena, lease, executor, run}, state),
    do: insert(state, {{:arena, arena}, lease, executor, run, :open})

  defp effect({:put_grant, receipt, lease, pid, run, arena}, state),
    do: insert(state, {{:grant, receipt, pid}, lease, run, arena})

  defp effect({:delete_grant, receipt, pid}, state), do: delete(state, {:grant, receipt, pid})
  defp effect({:drop_arena, arena}, state), do: delete(state, {:arena, arena})
  defp effect(_effect, state), do: state

  defp insert(state, row) do
    :ets.insert(state.rows, row)
    state
  end

  defp delete(state, key) do
    :ets.delete(state.rows, key)
    state
  end

  # The records without the free credit of the open arenas.
  defp charged(%{ledger: ledger}),
    do: ledger.used - Enum.sum(for {_, %{open?: true, free: free}} <- ledger.arenas, do: free)

  defp taken(state) do
    terms = [state.ledger, state.monitors, state.refs, state.holds]

    @word * :erts_debug.size_shared(terms) + @word * :ets.info(state.rows, :memory) +
      @monitor * map_size(state.monitors) + (@message + 64) * state.messages
  end

  defp monitor_bytes do
    count = 1_000
    {:ok, target} = Agent.start_link(fn -> nil end)
    memory = fn -> for pid <- [self(), target], do: elem(Process.info(pid, :memory), 1) end
    :erlang.garbage_collect()
    before = memory.()
    Enum.each(1..count, fn _ -> Process.monitor(target) end)
    :erlang.garbage_collect()
    bytes = Enum.sum(memory.()) - Enum.sum(before)
    Agent.stop(target)
    div(bytes, count)
  end
end

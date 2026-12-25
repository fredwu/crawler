defmodule Crawler.QueueTicketsTest do
  use ExUnit.Case, async: true

  alias Crawler.QueueTicketHelpers
  alias Crawler.QueueTickets
  alias Crawler.QueueTickets.Ticket

  defmodule Transport do
    @behaviour Crawler.QueueTickets.Transport
    @impl true
    def enqueue(queue, ticket) do
      send(queue, {:enqueue, ticket})
      :ok
    end
  end

  defmodule UncertainTransport do
    @behaviour Crawler.QueueTickets.Transport
    @impl true
    def enqueue(queue, ticket) do
      send(queue, {:enqueue, ticket})
      {:error, :unknown_delivery}
    end
  end

  setup do
    roster_key = {QueueTickets, make_ref()}
    roster_table = :ets.new(:queue_tickets_test_roster, [:set, :public])

    on_exit(fn ->
      roster = QueueTickets.roster(roster_table)

      Enum.each(roster, fn {queue, _} ->
        if Process.alive?(queue), do: Process.exit(queue, :kill)
      end)

      :persistent_term.erase(roster_key)
    end)

    %{
      opts: [
        name: nil,
        roster_key: roster_key,
        roster_table: roster_table,
        transport: Transport
      ],
      roster_key: roster_key,
      roster_table: roster_table
    }
  end

  test "actual submitted events stay capped until acknowledgement", %{opts: opts} do
    {:ok, server} = QueueTickets.start_link(opts)
    queue = queue()
    assert QueueTicketHelpers.attach(queue, 3, server) == :ok

    for _ <- 1..500 do
      assert {:ok, _issued} = QueueTicketHelpers.ensure(queue, 100, server)
    end

    tickets = queued(queue)
    assert length(tickets) == 3
    assert Enum.all?(tickets, &match?(%Ticket{}, &1))
    assert Enum.all?(tickets, &(Map.keys(&1) -- [:__struct__, :queue, :ref, :issuer] == []))
    [first | _] = tickets
    assert take(queue) == first
    assert QueueTickets.ack(first, server) == :ok
    assert QueueTickets.ack(first, server) == {:error, :stale_ticket}
    assert QueueTicketHelpers.ensure(queue, 100, server) == {:ok, 1}
    assert length(queued(queue)) == 3
    assert QueueTicketHelpers.status(queue, server).outstanding == 3
    stop(server)
  end

  test "authority restart quarantines a live borrowed queue and new queues progress", %{
    opts: opts
  } do
    queue = queue()
    {:ok, server} = QueueTickets.start_link(opts)
    :ok = QueueTicketHelpers.attach(queue, 2, server)
    assert QueueTicketHelpers.ensure(queue, 2, server) == {:ok, 2}
    tickets = queued(queue)
    stop(server)

    for _ <- 1..5 do
      {:ok, restarted} = QueueTickets.start_link(opts)
      expected = {:error, {:queue_unusable, :ticket_authority_lost}}
      assert QueueTicketHelpers.attach(queue, 2, restarted) == expected
      assert QueueTicketHelpers.ensure(queue, 2, restarted) == expected
      assert QueueTicketHelpers.status(queue, restarted).outstanding == :unknown
      assert QueueTickets.ack(hd(tickets), restarted) == {:error, :stale_ticket}
      assert queued(queue) == tickets
      assert Process.alive?(queue)

      fresh_queue = queue()
      assert QueueTicketHelpers.attach(fresh_queue, 2, restarted) == :ok
      assert QueueTicketHelpers.ensure(fresh_queue, 2, restarted) == {:ok, 2}
      assert length(queued(fresh_queue)) == 2
      kill(fresh_queue)

      assert {:error, {:queue_unavailable, ^fresh_queue}} =
               QueueTicketHelpers.attach(fresh_queue, 2, restarted)

      stop(restarted)
    end
  end

  test "deaths while authority is down free the bounded ETS roster without touching persistent_term",
       %{
         opts: opts,
         roster_key: key,
         roster_table: table
       } do
    opts = Keyword.put(opts, :max_tracked_queues, 2)
    {:ok, server} = QueueTickets.start_link(opts)
    first = queue()
    second = queue()
    spare = queue()
    assert QueueTicketHelpers.attach(first, 1, server) == :ok
    assert QueueTicketHelpers.attach(second, 1, server) == :ok
    assert QueueTicketHelpers.attach(spare, 1, server) == {:error, {:limit, :max_tracked_queues}}
    assert map_size(QueueTickets.roster(table)) == 2
    assert :persistent_term.get(key, :absent) == :absent
    stop(server)
    kill(first)
    kill(second)
    {:ok, restarted} = QueueTickets.start_link(opts)
    assert QueueTicketHelpers.await_recovery(restarted) == :ok
    assert QueueTicketHelpers.tracked(restarted) == 0
    assert QueueTickets.roster(table) == %{}
    assert :persistent_term.get(key, :absent) == :absent
    assert QueueTicketHelpers.attach(spare, 1, restarted) == :ok
    assert QueueTicketHelpers.ensure(spare, 1, restarted) == {:ok, 1}
    stop(restarted)
  end

  test "uncertain delivery keeps credits and quarantines only that queue", %{opts: opts} do
    opts = Keyword.put(opts, :transport, UncertainTransport)
    {:ok, server} = QueueTickets.start_link(opts)
    queue = queue()
    assert QueueTicketHelpers.attach(queue, 2, server) == :ok

    assert {:error, {:queue_unusable, :transport_delivery_unknown}} =
             QueueTicketHelpers.ensure(queue, 2, server)

    assert QueueTicketHelpers.status(queue, server) == %{
             status: :quarantined,
             reason: :transport_delivery_unknown,
             cap: 2,
             outstanding: 2
           }

    assert length(queued(queue)) == 1
    assert {:error, {:queue_unusable, _}} = QueueTicketHelpers.ensure(queue, 2, server)
    assert length(queued(queue)) == 1
    stop(server)
  end

  test "queue limits cannot be raised by reenrollment and forged credits are rejected", %{
    opts: opts
  } do
    {:ok, server} = QueueTickets.start_link(opts)
    queue = queue()
    assert QueueTicketHelpers.attach(queue, 2, server) == :ok
    assert QueueTicketHelpers.attach(queue, 3, server) == {:error, {:queue_capacity_conflict, 2}}
    assert QueueTicketHelpers.attach(queue, 33, server) == {:error, {:limit, :max_queue_tickets}}
    assert QueueTicketHelpers.ensure(queue, 2, server) == {:ok, 2}
    [ticket | _] = queued(queue)
    assert QueueTickets.ack(%{ticket | ref: make_ref()}, server) == {:error, :stale_ticket}
    assert QueueTicketHelpers.status(queue, server).outstanding == 2
    stop(server)
  end

  test "abrupt issuer death cannot recreate credit and other authorities remain active", %{
    opts: opts
  } do
    queue = queue()
    {:ok, server} = QueueTickets.start_link(opts)
    Process.unlink(server)
    :ok = QueueTicketHelpers.attach(queue, 2, server)
    assert QueueTicketHelpers.ensure(queue, 2, server) == {:ok, 2}

    other_table = :ets.new(:queue_tickets_other_roster, [:set, :public])

    other_opts =
      opts
      |> Keyword.put(:roster_key, {QueueTickets, make_ref()})
      |> Keyword.put(:roster_table, other_table)

    {:ok, other} = QueueTickets.start_link(other_opts)
    other_queue = queue()
    :ok = QueueTicketHelpers.attach(other_queue, 1, other)
    kill(server)

    {:ok, restarted} = QueueTickets.start_link(opts)

    assert {:error, {:queue_unusable, :ticket_authority_lost}} =
             QueueTicketHelpers.ensure(queue, 2, restarted)

    assert length(queued(queue)) == 2
    assert QueueTicketHelpers.ensure(other_queue, 1, other) == {:ok, 1}
    assert length(queued(other_queue)) == 1
    kill(other_queue)

    assert {:error, {:queue_unavailable, ^other_queue}} =
             QueueTicketHelpers.attach(other_queue, 1, other)

    stop(other)
    stop(restarted)
  end

  test "multi-batch recovery removes dead enrollments without retaining tombstones", %{
    opts: opts,
    roster_table: table
  } do
    {:ok, server} = QueueTickets.start_link(Keyword.put(opts, :max_tracked_queues, 130))
    queues = for _ <- 1..130, do: queue()
    Enum.each(queues, &assert(QueueTicketHelpers.attach(&1, 1, server) == :ok))
    assert map_size(QueueTickets.roster(table)) == 130
    stop(server)
    Enum.each(queues, &kill/1)

    {:ok, restarted} = QueueTickets.start_link(Keyword.put(opts, :max_tracked_queues, 130))
    assert QueueTicketHelpers.await_recovery(restarted) == :ok
    assert QueueTicketHelpers.tracked(restarted) == 0
    assert QueueTickets.roster(table) == %{}
    stop(restarted)
  end

  test "full application stop and restart quarantines a surviving borrowed queue" do
    vm = Crawler.QuietVM.boot()
    on_exit(fn -> Crawler.QuietVM.stop(vm) end)

    {:ok, _} = :peer.call(vm, :application, :ensure_all_started, [:elixir], :infinity)

    result =
      :peer.call(
        vm,
        Code,
        :eval_string,
        [
          """
          Application.put_all_env(
            crawler: [allow_private_hosts: true, allow_unpinned_transport: true]
          )
          {:ok, _} = Application.ensure_all_started(:crawler)
          {:ok, borrowed} = OPQ.init(worker: Crawler.Dispatcher.Worker, workers: 1)
          :ok = Crawler.QueueTicketHelpers.attach(borrowed, 2)
          {:ok, 1} = Crawler.QueueTicketHelpers.ensure(borrowed, 1)
          before_stop = :persistent_term.get({Crawler.QueueTickets, :enrollments}, :absent)
          :ok = Application.stop(:crawler)
          after_stop = :persistent_term.get({Crawler.QueueTickets, :enrollments}, :absent)
          {:ok, _} = Application.ensure_all_started(:crawler)
          after_start = :persistent_term.get({Crawler.QueueTickets, :enrollments}, :absent)
          attach_result = Crawler.QueueTicketHelpers.attach(borrowed, 2)
          ensure_result = Crawler.QueueTicketHelpers.ensure(borrowed, 1)
          {before_stop, map_size(after_stop), after_start, attach_result, ensure_result}
          """,
          []
        ],
        :infinity
      )

    assert {{:absent, 1, :absent, {:error, {:queue_unusable, :ticket_authority_lost}},
             {:error, {:queue_unusable, :ticket_authority_lost}}}, _} = result
  end

  test "handoff survives a post-QueueTickets startup failure and clears on full startup" do
    vm = Crawler.QuietVM.boot()
    on_exit(fn -> Crawler.QuietVM.stop(vm) end)

    {:ok, _} = :peer.call(vm, :application, :ensure_all_started, [:elixir], :infinity)

    result =
      :peer.call(
        vm,
        Code,
        :eval_string,
        [
          """
          Application.put_all_env(
            crawler: [allow_private_hosts: true, allow_unpinned_transport: true]
          )
          {:ok, _} = Application.ensure_all_started(:crawler)
          {:ok, borrowed} = OPQ.init(worker: Crawler.Dispatcher.Worker, workers: 1)
          :ok = Crawler.QueueTicketHelpers.attach(borrowed, 2)
          {:ok, 1} = Crawler.QueueTicketHelpers.ensure(borrowed, 1)
          :ok = Application.stop(:crawler)
          blocker = spawn(fn -> receive do :stop -> :ok end end)
          Process.register(blocker, Crawler.Store)
          failed_start = Application.ensure_all_started(:crawler)
          after_failure = :persistent_term.get({Crawler.QueueTickets, :enrollments}, :absent)
          Process.unregister(Crawler.Store)
          send(blocker, :stop)
          {:ok, _} = Application.ensure_all_started(:crawler)
          after_success = :persistent_term.get({Crawler.QueueTickets, :enrollments}, :absent)
          attach_result = Crawler.QueueTicketHelpers.attach(borrowed, 2)
          ensure_result = Crawler.QueueTicketHelpers.ensure(borrowed, 1)
          {failed_start, map_size(after_failure), after_success, attach_result, ensure_result}
          """,
          []
        ],
        :infinity
      )

    assert {{{:error, {:crawler, _}}, 1, :absent,
             {:error, {:queue_unusable, :ticket_authority_lost}},
             {:error, {:queue_unusable, :ticket_authority_lost}}}, _} = result
  end

  test "frontier ready_count counts ready jobs in one run up to max_queue_tickets" do
    frontier = Crawler.Frontier.new(%{max_queue_tickets: 4})
    scope = make_ref()
    queue = self()
    authority = {scope, {make_ref(), scope, make_ref()}, queue}

    frontier =
      Enum.reduce(1..6, frontier, fn index, acc ->
        url = "https://tickets.test/#{index}"
        job = Crawler.Job.new(:fetch, authority, logical_key: url, opts: %{url: url})
        identity = %Crawler.Job.Identity{representation: url, interpretation: url}
        charge = %{metadata: 0, payload: 0}
        {:accepted, _job, next} = Crawler.Frontier.admit(acc, job, identity, charge)
        next
      end)

    assert Crawler.Frontier.ready_count(frontier, queue) == 4
    assert Crawler.Frontier.ready?(frontier, queue)

    {:ok, _claim, _job, frontier} = Crawler.Frontier.checkout(frontier, queue)
    {:ok, _claim, _job, frontier} = Crawler.Frontier.checkout(frontier, queue)
    {:ok, _claim, _job, frontier} = Crawler.Frontier.checkout(frontier, queue)
    assert Crawler.Frontier.ready_count(frontier, queue) == 3

    {:retired, frontier} = Crawler.Frontier.retire_run(frontier, {scope, elem(authority, 1)})
    assert Crawler.Frontier.ready_count(frontier, queue) == 0
    refute Crawler.Frontier.ready?(frontier, queue)
  end

  test "frontier ready_count respects max_pages across fresh groups while sharing variants" do
    frontier = Crawler.Frontier.new(%{max_queue_tickets: 10})
    scope = make_ref()
    queue = self()
    authority = {scope, {make_ref(), scope, make_ref()}, queue}
    charge = %{metadata: 0, payload: 0}

    # Four distinct fresh logical groups competing for max_pages: 1 -> only 1 is dispatchable
    capped =
      Enum.reduce(1..4, frontier, fn index, acc ->
        url = "https://cap.test/#{index}"

        job =
          Crawler.Job.new(:fetch, authority,
            logical_key: url,
            opts: %{url: url, max_pages: 1}
          )

        identity = %Crawler.Job.Identity{representation: url, interpretation: url}
        {:accepted, _job, next} = Crawler.Frontier.admit(acc, job, identity, charge)
        next
      end)

    assert Crawler.Frontier.ready_count(capped, queue) == 1

    # Three variants of one logical group share the single page reservation -> all 3 dispatchable
    shared =
      Enum.reduce(1..3, frontier, fn index, acc ->
        url = "https://shared.test/page"

        job =
          Crawler.Job.new(:fetch, authority,
            logical_key: url,
            opts: %{url: url, max_pages: 1}
          )

        identity = %Crawler.Job.Identity{
          representation: "#{url}#v#{index}",
          interpretation: "#{url}#v#{index}"
        }

        {:accepted, _job, next} = Crawler.Frontier.admit(acc, job, identity, charge)
        next
      end)

    assert Crawler.Frontier.ready_count(shared, queue) == 3
  end

  test "acknowledgement emits one coalesced credit signal until scheduling checks again", %{
    opts: opts
  } do
    {:ok, server} = QueueTickets.start_link(Keyword.put(opts, :credit_target, self()))
    queue = queue()
    assert QueueTicketHelpers.attach(queue, 3, server) == :ok
    assert QueueTicketHelpers.ensure(queue, 3, server) == {:ok, 3}
    assert QueueTickets.ack(take(queue), server) == :ok
    assert QueueTickets.ack(take(queue), server) == :ok
    assert_receive {:crawler_queue_credit, ^queue}
    refute_received {:crawler_queue_credit, ^queue}
    assert QueueTicketHelpers.ensure(queue, 3, server) == {:ok, 2}
    assert QueueTickets.ack(take(queue), server) == :ok
    assert_receive {:crawler_queue_credit, ^queue}
    assert length(queued(queue)) == 2
    stop(server)
  end

  defp queue do
    spawn(fn -> queue_loop([]) end)
  end

  defp queue_loop(events) do
    receive do
      {:enqueue, event} ->
        queue_loop([event | events])

      {:snapshot, from, ref} ->
        send(from, {ref, Enum.reverse(events)})
        queue_loop(events)

      {:take, from, ref} ->
        [first | rest] = Enum.reverse(events)
        send(from, {ref, first})
        queue_loop(Enum.reverse(rest))
    end
  end

  defp queued(queue) do
    ref = make_ref()
    send(queue, {:snapshot, self(), ref})
    assert_receive {^ref, events}
    events
  end

  defp take(queue) do
    ref = make_ref()
    send(queue, {:take, self(), ref})
    assert_receive {^ref, ticket}
    ticket
  end

  defp stop(server) do
    Process.unlink(server)
    GenServer.stop(server)
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end
end

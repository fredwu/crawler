defmodule Crawler.Store.SchedulerTest do
  use ExUnit.Case, async: true

  import Crawler.FrontierHelpers

  alias Crawler.Fetcher.Requester
  alias Crawler.Frontier
  alias Crawler.Frontier.Ring
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.Job
  alias Crawler.Job.Outcome
  alias Crawler.Store.Scheduler
  alias Crawler.Store.Server.Completion

  test "replacing the final pending intent does not retain obsolete representation records" do
    {opts, prepared} = request()
    state = Scheduler.new()
    state = %{state | frontier: Frontier.new(max_representations: 1)}
    {:accepted, target, state} = Scheduler.admit(state, opts, prepared, :fetch)

    state =
      Enum.reduce(1..100, state, fn _, state ->
        {:ok, claim, :fetch, job, state} = checkout(state, opts.queue)
        assert job.id == target
        state = Scheduler.park(state, claim)
        {:ok, ^target, state} = Scheduler.take_fork(state)
        state = Scheduler.reattempt(state, target, make_ref())
        assert map_size(state.representations) == 1
        assert map_size(state.frontier.representations) == 1
        assert Ring.size(state.run_representations[{opts.scope, opts.generation}]) == 1
        state
      end)

    assert map_size(state.frontier.jobs) == 1
  end

  test "terminal response replay is claimed for proof validation without settling a waiter" do
    {opts, prepared} = request()
    {:accepted, first, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)

    {:accepted, second, state} =
      Scheduler.admit(state, %{opts | javascript_goal: :module}, prepared, :fetch)

    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    reuse = %{disposition: :candidate, dependency: {:redirect_jar, opts.cookie_proof}}
    state = Scheduler.note_response(state, claim, reuse)
    outcome = Outcome.new(:failed, :unauthorized)
    state = Scheduler.note_request_result(state, claim, outcome)
    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    state = state |> Scheduler.release(claim) |> drain()
    assert Frontier.outcome(state.frontier, first) == outcome
    assert Frontier.outcome(state.frontier, second) == nil
    assert {:ok, _claim, :terminal, job, state} = checkout(state, opts.queue)
    assert job.id == second
    assert {:ok, ^outcome, ^reuse} = Scheduler.terminal(state, job.representation_id)
  end

  test "unknown failed attempts fork pending and late contexts but keep their own outcome" do
    {opts, prepared} = request()
    {:accepted, first, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)

    {:accepted, pending, state} =
      Scheduler.admit(state, %{opts | javascript_goal: :module}, prepared, :fetch)

    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    outcome = Outcome.new(:failed, :unauthorized)
    state = Scheduler.note_response(state, claim, nil)
    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    state = state |> Scheduler.release(claim) |> drain()
    assert Frontier.outcome(state.frontier, first) == outcome
    assert Frontier.outcome(state.frontier, pending) == nil
    assert {:ok, ^pending, state} = Scheduler.take_fork(state)

    {:accepted, late, state} =
      Scheduler.admit(state, Map.put(opts, :html_tag, "img"), prepared, :fetch)

    state = drain(state)
    assert {:ok, ^late, state} = Scheduler.take_fork(state)
    assert map_size(state.frontier.jobs) == 3
    assert {:existing, ^first, _} = Scheduler.admit(state, opts, prepared, :fetch)
  end

  describe "a shallower visit of a page" do
    test "takes a job that is still to run to its depth" do
      {opts, prepared} = request()

      visit = fn state, depth ->
        opts = Map.put(opts, :depth, depth)
        prepared = put_in(prepared.context.allow_redirect, {Requester, opts})
        Scheduler.admit(state, opts, prepared, :fetch)
      end

      {:accepted, target, state} = visit.(Scheduler.new(), 3)
      bytes = Frontier.bytes(state.frontier)

      assert {:existing, ^target, state} = visit.(state, 1)
      assert {:existing, ^target, ^state} = visit.(state, 2)
      assert map_size(state.frontier.jobs) == 1
      assert Frontier.bytes(state.frontier) == bytes
      assert {:ok, _claim, :fetch, %{id: ^target} = job, _state} = checkout(state, opts.queue)
      assert Job.options(job) == Map.put(opts, :depth, 1)
      assert {Requester, %{depth: 1}} = Job.prepared_request(job).context.allow_redirect
    end

    test "takes a job that waits for the response of another job to its depth" do
      {opts, prepared} = request()
      {:accepted, _owner, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
      {:ok, _claim, :fetch, _job, state} = checkout(state, opts.queue)

      visit =
        &Scheduler.admit(&1, Map.merge(opts, %{html_tag: "img", depth: &2}), prepared, :fetch)

      {:accepted, target, state} = visit.(state, 3)
      status = state.frontier.jobs[target].status
      assert {:existing, ^target, state} = visit.(state, 1)
      assert %{status: ^status, job: job} = state.frontier.jobs[target]
      assert Job.option(job, :depth) == 1
      assert map_size(state.frontier.jobs) == 2
    end

    test "has a job of its own when the earlier job has started" do
      {opts, prepared} = request()
      visit = &Scheduler.admit(&1, Map.put(opts, :depth, &2), prepared, :fetch)
      {:accepted, first, state} = visit.(Scheduler.new(), 3)
      {:ok, _claim, :fetch, _job, state} = checkout(state, opts.queue)
      assert {:accepted, second, state} = visit.(state, 1)
      assert second != first
      assert {:existing, ^second, state} = visit.(state, 2)
      assert Job.option(state.frontier.jobs[first].job, :depth) == 3
      assert frontier_counts(state.frontier, {opts.scope, opts.generation}).reserved == 1
    end
  end

  test "a new idle root retries a failed target without changing its retained outcome" do
    {opts, prepared} = request()
    {:accepted, failed, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    outcome = Outcome.new(:failed, :callback)
    state = Scheduler.note_response(state, claim, nil)

    {:accepted, other, state} =
      Scheduler.admit(
        state,
        %{opts | url: "https://scheduler.test/other"},
        %{prepared | equivalence: :other},
        :fetch
      )

    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    assert {:existing, ^failed, _} = Scheduler.admit(state, opts, prepared, :fetch, :root)
    {:ok, other_claim, :fetch, %{id: ^other}, state} = checkout(state, opts.queue)
    {:ok, state} = Scheduler.complete(state, other_claim, Outcome.new(:succeeded), :completion)
    assert {:existing, ^failed, _} = Scheduler.admit(state, opts, prepared, :fetch, :root)
    state = state |> Scheduler.release(claim) |> Scheduler.release(other_claim) |> drain()
    assert {:existing, ^failed, _} = Scheduler.admit(state, opts, prepared, :fetch, :root)
    state = acknowledge_notifications(state)
    before = state.frontier.jobs[failed]
    {:accepted, retry, state} = Scheduler.admit(state, opts, prepared, :fetch, :root)
    assert retry != failed
    assert state.frontier.jobs[failed] == before
    state = drain(state)
    {:ok, ^retry, state} = Scheduler.take_fork(state)
    state = Scheduler.reattempt(state, retry, opts.cookie_proof) |> drain()
    assert {:ok, _, :fetch, %{id: ^retry}, state} = checkout(state, opts.queue)
    assert Frontier.outcome(state.frontier, failed) == outcome
  end

  test "idle retry keeps failed target accounting within the interpretation limit" do
    {opts, prepared} = request()
    state = %{Scheduler.new() | frontier: Frontier.new(max_interpretations: 1)}
    {:accepted, target, state} = Scheduler.admit(state, opts, prepared, :fetch)
    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    state = Scheduler.note_response(state, claim, nil)
    outcome = Outcome.new(:failed, :callback)
    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    state = state |> Scheduler.release(claim) |> drain() |> acknowledge_notifications()

    assert {:limited, :max_interpretations, state} =
             Scheduler.admit(state, opts, prepared, :fetch, :root)

    assert map_size(state.frontier.jobs) == 1
    assert Frontier.outcome(state.frontier, target) == outcome
  end

  test "same-crawl admission preserves reusable terminal responses after idle" do
    for outcome <- [Outcome.new(:succeeded), Outcome.new(:failed, :status_503)] do
      {opts, prepared} = request()
      {:accepted, target, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
      {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)

      state =
        Scheduler.note_response(state, claim, %{disposition: :candidate, dependency: :initial})

      state = Scheduler.note_request_result(state, claim, outcome)
      {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
      state = state |> Scheduler.release(claim) |> drain() |> acknowledge_notifications()
      assert {:existing, ^target, _} = Scheduler.admit(state, opts, prepared, :fetch)

      if outcome.status == :succeeded,
        do:
          assert({:existing, ^target, _} = Scheduler.admit(state, opts, prepared, :fetch, :root))
    end
  end

  test "a new idle root forks a rejected HTTP response into a fresh attempt" do
    {opts, prepared} = request()
    {:accepted, target, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    outcome = Outcome.new(:rejected, :status_404)

    state =
      Scheduler.note_response(state, claim, %{disposition: :candidate, dependency: :initial})

    state = Scheduler.note_request_result(state, claim, outcome)
    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    state = state |> Scheduler.release(claim) |> drain() |> acknowledge_notifications()
    {:accepted, retry, state} = Scheduler.admit(state, opts, prepared, :fetch, :root)
    state = drain(state)
    {:ok, ^retry, state} = Scheduler.take_fork(state)
    state = Scheduler.reattempt(state, retry, opts.cookie_proof) |> drain()
    assert {:ok, _, :fetch, %{id: ^retry}, state} = checkout(state, opts.queue)
    assert retry != target
    assert Frontier.outcome(state.frontier, target) == outcome
  end

  test "a new idle root retries a failed representation after its interpretation changes" do
    {opts, prepared} = request()
    {:accepted, target, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    outcome = Outcome.new(:failed, :status_503)

    state =
      Scheduler.note_response(state, claim, %{disposition: :candidate, dependency: :initial})

    state = Scheduler.note_request_result(state, claim, outcome)
    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    state = state |> Scheduler.release(claim) |> drain() |> acknowledge_notifications()
    changed = Map.put(opts, :store, Crawler.Store)
    {:accepted, shared, sharing} = Scheduler.admit(state, changed, prepared, :fetch)
    assert {:ok, _, :terminal, %{id: ^shared}, _} = checkout(drain(sharing), opts.queue)
    old = state.frontier.jobs[target]
    {:accepted, retry, state} = Scheduler.admit(state, changed, prepared, :fetch, :root)
    assert state.frontier.jobs[target] == old
    assert state.frontier.identities[old.identity_key] == target
    state = drain(state)
    {:ok, ^retry, state} = Scheduler.take_fork(state)
    state = Scheduler.reattempt(state, retry, opts.cookie_proof) |> drain()
    assert {:ok, _, :fetch, %{id: ^retry}, state} = checkout(state, opts.queue)
    assert Frontier.outcome(state.frontier, target) == outcome
    assert state.frontier.representation_count == 2
  end

  test "a new idle root reinterprets a retained response after its earlier interpreter failed" do
    {opts, prepared} = request()
    opts = %{opts | scraper: __MODULE__}
    {:accepted, target, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    {:ok, claim, :fetch, job, state} = checkout(state, opts.queue)

    source = %{
      reuse: %{disposition: :candidate, dependency: :initial},
      receipt: make_ref(),
      value: :physical_response
    }

    {:ok, state} = Scheduler.publish(state, claim, source)
    outcome = Outcome.new(:failed, :interpreter_down)
    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    state = state |> Scheduler.release(claim) |> drain() |> acknowledge_notifications()
    changed = Map.put(opts, :scraper, Crawler.Scraper)
    {:accepted, retry, state} = Scheduler.admit(state, changed, prepared, :fetch, :root)

    assert {:ok, _, :interpret, %{id: ^retry, representation_id: representation}, state} =
             checkout(state, opts.queue)

    assert representation == job.representation_id
    assert Scheduler.response(state, nil, representation) == {:ok, source}
    assert Frontier.outcome(state.frontier, target) == outcome
    assert state.frontier.representation_count == 1
  end

  test "a late interpretation of a private response receives a new bounded attempt" do
    {opts, prepared} = request()
    {:accepted, first, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    state = private_response(state, claim)
    {:ok, state} = Scheduler.complete(state, claim, Outcome.new(:succeeded), :completion)
    state = state |> Scheduler.release(claim) |> drain()
    assert Ring.size(state.outcomes) == 0

    {:accepted, target, state} =
      Scheduler.admit(state, Map.put(opts, :javascript_goal, :module), prepared, :fetch)

    assert first != target
    assert Ring.size(state.outcomes) == 1
    state = drain(state)
    assert {:ok, ^target, state} = Scheduler.take_fork(state)
    state = Scheduler.reattempt(state, target, opts.cookie_proof) |> drain()
    assert {:ok, claim, :fetch, job, state} = checkout(state, opts.queue)
    assert job.id == target
    {:ok, state} = Scheduler.complete(state, claim, Outcome.new(:succeeded), :completion)
    state = state |> Scheduler.release(claim) |> drain()
    assert frontier_counts(state.frontier, {opts.scope, opts.generation}).completed == 1
    assert map_size(state.frontier.jobs) == 2
    assert Ring.size(state.forks) == 0
  end

  test "a reattempt that joins another private response wakes after its publication was drained" do
    {opts, prepared} = request()
    {:accepted, _, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    state = private_response(state, claim)
    {:ok, state} = Scheduler.complete(state, claim, Outcome.new(:succeeded), :completion)
    state = state |> Scheduler.release(claim) |> drain()

    other_opts = %{opts | cookie_proof: make_ref(), javascript_goal: :module}
    {:accepted, target, state} = Scheduler.admit(state, other_opts, prepared, :fetch)
    {:ok, other_claim, :fetch, _, state} = checkout(state, opts.queue)
    state = private_response(state, other_claim)
    {:ok, state} = Scheduler.complete(state, other_claim, Outcome.new(:succeeded), :completion)
    state = state |> Scheduler.release(other_claim) |> drain()

    # A waiting interpretation whose proof changes can join an older private identity.
    waiting_opts = Map.put(other_opts, :javascript_goal, :script)
    {:accepted, waiting, state} = Scheduler.admit(state, waiting_opts, prepared, :fetch)
    state = drain(state)
    {:ok, ^waiting, state} = Scheduler.take_fork(state)
    state = Scheduler.reattempt(state, waiting, opts.cookie_proof)
    assert Ring.size(state.outcomes) == 1
    state = drain(state)
    assert {:ok, ^waiting, _} = Scheduler.take_fork(state)
    assert waiting != target
  end

  test "page-limited owners yield the same representation to an eligible context" do
    {opts, prepared} = request()
    y_opts = %{opts | url: "https://scheduler.test/first", max_pages: 1}
    y_prepared = %{prepared | equivalence: :first}
    {:accepted, y, state} = Scheduler.admit(Scheduler.new(), y_opts, y_prepared, :fetch)
    {:ok, held, :fetch, %{id: ^y}, state} = checkout(state, opts.queue)
    {:accepted, owner, state} = Scheduler.admit(state, %{opts | max_pages: 1}, prepared, :fetch)

    {:accepted, waiter, state} =
      Scheduler.admit(state, %{opts | max_pages: 2, javascript_goal: :module}, prepared, :fetch)

    representation = state.frontier.jobs[owner].job.representation_id
    {:ok, state} = Scheduler.complete(state, held, Outcome.new(:succeeded), :completion)
    state = state |> Scheduler.release(held) |> drain()

    assert %{status: :limited, reason: {:limit, :max_pages}} =
             Frontier.outcome(state.frontier, owner)

    assert Frontier.outcome(state.frontier, waiter) == nil
    assert %{owner: ^waiter, status: :pending} = state.representations[representation]
    assert state.frontier.representation_count == 2
    assert state.frontier.claims == %{}
    assert Ring.size(state.forks) == 0
    assert Map.has_key?(state.notifications.members, owner)

    {:ok, claim, :fetch, %{id: ^waiter, representation_id: ^representation}, state} =
      checkout(state, opts.queue)

    {:ok, state} = Scheduler.complete(state, claim, Outcome.new(:succeeded), :completion)
    state = state |> Scheduler.release(claim) |> drain()

    assert %{completed: 2, reserved: 0} =
             frontier_counts(state.frontier, {opts.scope, opts.generation})

    assert state.claims == %{}
  end

  test "queue retirement transfers a response-less owner without another representation slot" do
    {opts, prepared} = request()
    state = %{Scheduler.new() | frontier: Frontier.new(max_representations: 1)}
    {:accepted, owner, state} = Scheduler.admit(state, opts, prepared, :fetch)
    sibling = %{opts | queue: nil, javascript_goal: :module}
    {:accepted, waiter, state} = Scheduler.admit(state, sibling, prepared, :fetch)
    representation = state.frontier.jobs[owner].job.representation_id
    {token, frontier} = Frontier.retire_queue(state.frontier, opts.queue)
    {:done, [], [^owner], frontier} = Frontier.retire_queue_batch(frontier, token)
    state = Scheduler.observe_terminal(%{state | frontier: frontier}, owner) |> drain()
    assert %{status: :cancelled, reason: :queue_retired} = Frontier.outcome(state.frontier, owner)

    assert %{owner: ^waiter, status: :pending, terminal_reuse: nil} =
             state.representations[representation]

    assert state.frontier.representation_count == 1
    {:ok, claim, :fetch, %{id: ^waiter}, state} = checkout(state, sibling.queue)
    {:ok, state} = Scheduler.complete(state, claim, Outcome.new(:succeeded), :completion)
    state = state |> Scheduler.release(claim) |> drain()
    assert %{status: :succeeded} = Frontier.outcome(state.frontier, waiter)
    assert state.frontier.claims == %{}
    assert Ring.size(state.forks) == 0
  end

  for ending <- [:queue_retired, :deadline] do
    test "#{ending} never replays an earlier response as its owner's cancellation" do
      {opts, prepared} = request()
      state = %{Scheduler.new() | frontier: Frontier.new(max_representations: 2)}
      {:accepted, owner, state} = Scheduler.admit(state, opts, prepared, :fetch)

      {:accepted, waiter, state} =
        Scheduler.admit(state, %{opts | javascript_goal: :module}, prepared, :fetch)

      {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)

      state =
        Scheduler.note_response(state, claim, %{disposition: :candidate, dependency: :initial})

      state = Scheduler.note_request_result(state, claim, Outcome.new(:failed, :unavailable))

      outcome =
        if unquote(ending) == :deadline,
          do: Outcome.new(:limited, {:deadline, :attempt}),
          else: Outcome.new(:cancelled, :queue_retired)

      {:ok, state} = Scheduler.complete(state, claim, outcome, :local)
      state = state |> Scheduler.release(claim) |> drain()
      assert Frontier.outcome(state.frontier, owner) == outcome
      assert Frontier.outcome(state.frontier, waiter) == nil
      assert {:ok, ^waiter, state} = Scheduler.take_fork(state)
      state = Scheduler.reattempt(state, waiter, opts.cookie_proof) |> drain()
      assert {:ok, next, :fetch, %{id: ^waiter}, state} = checkout(state, opts.queue)
      assert state.frontier.representation_count == 2
      {:ok, state} = Scheduler.complete(state, next, Outcome.new(:succeeded), :completion)
      assert state |> Scheduler.release(next) |> Map.fetch!(:claims) == %{}
    end
  end

  for ceiling <- [1, 2], ending <- [:local, :different_result, :next_attempt] do
    test "#{ending} cannot reuse earlier completed-response evidence at cap #{ceiling}" do
      {opts, prepared} = request()
      opts = %{opts | max_representations: unquote(ceiling)}
      state = %{Scheduler.new() | frontier: Frontier.new(max_representations: unquote(ceiling))}
      {:accepted, owner, state} = Scheduler.admit(state, opts, prepared, :fetch)

      {:accepted, waiter, state} =
        Scheduler.admit(state, %{opts | javascript_goal: :module}, prepared, :fetch)

      {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
      physical = Outcome.new(:failed, :status_503)

      state =
        Scheduler.note_response(state, claim, %{disposition: :candidate, dependency: :initial})

      state = Scheduler.note_request_result(state, claim, physical)

      state =
        if unquote(ending) == :next_attempt,
          do: Scheduler.note_response(state, claim, nil),
          else: state

      actual =
        if unquote(ending) == :different_result, do: Outcome.new(:failed, :other), else: physical

      origin = if unquote(ending) == :local, do: :local, else: :completion
      {:ok, state} = Scheduler.complete(state, claim, actual, origin)
      state = state |> Scheduler.release(claim) |> drain()
      assert Frontier.outcome(state.frontier, owner) == actual
      assert Frontier.outcome(state.frontier, waiter) == nil
      assert {:ok, ^waiter, state} = Scheduler.take_fork(state)
      state = Scheduler.reattempt(state, waiter, opts.cookie_proof) |> drain()

      if unquote(ceiling) == 1 do
        assert %{status: :limited, reason: {:limit, :max_representations}} =
                 Frontier.outcome(state.frontier, waiter)

        assert state.frontier.representation_count == 1
        assert Map.has_key?(state.notifications.members, waiter)
      else
        assert {:ok, _, :fetch, %{id: ^waiter}, state} = checkout(state, opts.queue)
        assert state.frontier.representation_count == 2
      end

      assert Ring.size(state.forks) == 0
    end
  end

  test "a policy rejection before any transport leaves a reusable vacant request slot" do
    {opts, prepared} = request()
    state = %{Scheduler.new() | frontier: Frontier.new(max_representations: 1)}
    {:accepted, owner, state} = Scheduler.admit(state, opts, prepared, :fetch)
    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    {:ok, state} = Scheduler.complete(state, claim, Outcome.new(:rejected, :robots), :completion)
    state = state |> Scheduler.release(claim) |> drain()

    {:accepted, waiter, state} =
      Scheduler.admit(state, %{opts | javascript_goal: :module}, prepared, :fetch)

    state = drain(state)
    assert {:ok, _, :fetch, %{id: ^waiter}, state} = checkout(state, opts.queue)
    assert state.frontier.representation_count == 1
    assert %{status: :rejected, reason: :robots} = Frontier.outcome(state.frontier, owner)
    assert Ring.size(state.forks) == 0
  end

  test "implicit executor death notifies its canonical target and preserves private attempt rules" do
    {opts, prepared} = request()
    {:accepted, owner, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)

    {:accepted, waiter, state} =
      Scheduler.admit(state, %{opts | javascript_goal: :module}, prepared, :fetch)

    {:ok, claim, :fetch, _, state} = checkout(state, opts.queue)
    state = state |> Scheduler.release(claim) |> drain()
    assert %{status: :cancelled, reason: :executor_down} = Frontier.outcome(state.frontier, owner)
    assert {:ok, ^waiter, state} = Scheduler.take_fork(state)
    assert {:ok, ^owner, state} = Scheduler.take_notification(state)
    assert :empty = Scheduler.take_notification(state)
    assert state.claims == %{}
  end

  test "retired terminal records stay funded until the canonical notification is consumed" do
    {opts, prepared} = request()
    {:accepted, owner, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    key = {opts.scope, opts.generation}
    state = Scheduler.retire(state, key)
    {:done, [^owner], frontier} = Frontier.settle_batch(state.frontier, key)
    state = Scheduler.observe_terminal(%{state | frontier: frontier}, owner)
    assert {:more, 0, frontier} = Frontier.dispose_batch(state.frontier, key, 1)
    assert %{status: :cancelled} = Frontier.outcome(frontier, owner)
    assert %Crawler.Job{id: ^owner, opts: %{}, prepared_request: nil} = frontier.jobs[owner].job
    assert {:ok, ^owner, state} = Scheduler.take_notification(%{state | frontier: frontier})
    assert {:done, 2, frontier} = Frontier.dispose_batch(state.frontier, key)
    assert frontier.jobs == %{}
    assert frontier.metadata_bytes == 0
  end

  describe "the source of a job that a limit ended" do
    setup do
      {opts, prepared} = request()
      {:accepted, owner, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
      {:ok, claim, :fetch, _job, state} = checkout(state, opts.queue)
      {:ok, state} = Scheduler.publish(state, claim, source())
      %{opts: opts, prepared: prepared, owner: owner, claim: claim, state: state}
    end

    test "is released when the execution has ended, and a later job requests it again", c do
      {:ok, state} = Scheduler.complete(c.state, c.claim, limit(), :completion)
      assert {nil, state} = unused(state)
      state = Scheduler.release(state, c.claim)
      assert {%{receipt: :body}, state} = unused(state)
      assert {nil, state} = unused(state)

      {:accepted, later, state} =
        Scheduler.admit(drain(state), %{c.opts | javascript_goal: :module}, c.prepared, :fetch)

      assert {:ok, claim, :fetch, %{id: ^later}, state} = checkout(drain(state), c.opts.queue)
      assert {:ok, state} = Scheduler.publish(state, claim, source())
      assert map_size(state.representations) == 1
    end

    for {name, join} <- [{"an earlier", :before}, {"a later", :after}] do
      test "stays for #{name} job until that has ended", c do
        {second, state} =
          if unquote(join) == :before do
            {:accepted, second, state} =
              Scheduler.admit(c.state, %{c.opts | javascript_goal: :module}, c.prepared, :fetch)

            {second, finish(state, c.claim, limit())}
          else
            state = finish(c.state, c.claim, limit())

            {:accepted, second, state} =
              Scheduler.admit(state, %{c.opts | javascript_goal: :module}, c.prepared, :fetch)

            {second, state}
          end

        assert {nil, state} = unused(state)

        assert {:ok, claim, :interpret, %{id: ^second}, state} =
                 checkout(drain(state), c.opts.queue)

        assert {nil, state} = unused(state)
        assert {%{receipt: :body}, _state} = state |> finish(claim, limit()) |> unused()
      end
    end

    for ending <- [:succeeded, :failed, :rejected] do
      test "stays when the limit of another job was no limit of one that #{ending}", c do
        ending = Outcome.new(unquote(ending), :parser)

        {:accepted, _second, state} =
          Scheduler.admit(c.state, %{c.opts | javascript_goal: :module}, c.prepared, :fetch)

        state = finish(state, c.claim, limit())
        {:ok, claim, :interpret, _job, state} = checkout(drain(state), c.opts.queue)
        state = finish(state, claim, ending)

        {:accepted, _third, state} =
          Scheduler.admit(state, %{c.opts | html_tag: "img"}, c.prepared, :fetch)

        {:ok, claim, :interpret, _job, state} = checkout(drain(state), c.opts.queue)
        assert {nil, _state} = state |> finish(claim, limit()) |> unused()
      end
    end

    # The sharer's cookies are no longer those that the response was sent for.
    test "goes when the job that could still use it requests its own response", c do
      {:accepted, second, state} =
        Scheduler.admit(c.state, %{c.opts | javascript_goal: :module}, c.prepared, :fetch)

      state = finish(state, c.claim, limit())
      assert {nil, state} = unused(state)
      {:ok, claim, :interpret, job, state} = checkout(drain(state), c.opts.queue)
      state = Scheduler.invalidate(state, job.representation_id)
      assert {nil, state} = unused(state)
      state = Scheduler.park(state, claim)
      {:ok, ^second, state} = Scheduler.take_fork(state)
      state = Scheduler.reattempt(state, second, make_ref())
      assert {%{receipt: :body}, state} = unused(state)
      assert {nil, _state} = unused(state)
    end

    test "goes when the job that could still use it leaves for another response", c do
      {:accepted, second, state} =
        Scheduler.admit(c.state, %{c.opts | javascript_goal: :module}, c.prepared, :fetch)

      state = finish(state, c.claim, limit())
      {:ok, claim, :interpret, _job, state} = checkout(drain(state), c.opts.queue)
      state = Scheduler.park(state, claim)
      assert {nil, state} = unused(state)
      state = Scheduler.reattempt(state, second, make_ref())
      assert {%{receipt: :body}, _state} = unused(state)
    end

    # The unused entry is taken while the first one still reads it.
    test "goes with its last reader, which succeeds after another one invalidated it", c do
      other = %{c.opts | javascript_goal: :module}
      {:accepted, second, state} = Scheduler.admit(c.state, other, c.prepared, :fetch)
      {:ok, claim, :interpret, job, state} = checkout(drain(state), c.opts.queue)
      state = state |> Scheduler.invalidate(job.representation_id) |> Scheduler.park(claim)
      {:ok, ^second, state} = Scheduler.take_fork(state)
      state = Scheduler.reattempt(state, second, make_ref())
      assert {nil, state} = unused(state)
      {:ok, state} = Scheduler.complete(state, c.claim, Outcome.new(:succeeded), :completion)
      assert {nil, state} = unused(state)
      assert {%{receipt: :body}, _state} = unused(Scheduler.release(state, c.claim))
    end

    # A new root crawl interprets the kept response of a failed job again.
    for ending <- [:failed, :rejected, :succeeded] do
      test "stays after a job that #{ending}", c do
        state = finish(c.state, c.claim, Outcome.new(unquote(ending), :parser))
        assert {nil, _state} = unused(state)
      end
    end
  end

  describe "a source that gave way" do
    setup do
      {opts, prepared} = request()
      {:accepted, owner, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
      {:ok, claim, :fetch, _job, state} = checkout(state, opts.queue)
      {:ok, state} = Scheduler.publish(state, claim, source())
      state = finish(state, claim, Outcome.new(:failed, :parser))
      {:ok, id, state} = Scheduler.take_oldest_source(state)
      assert Scheduler.idle_source?(state, id)
      {_source, state} = Scheduler.evict_source(state, id)
      %{opts: opts, prepared: prepared, owner: owner, id: id, state: state}
    end

    test "is requested again by a new root, under the same representation", c do
      assert {:existing, owner, _} = Scheduler.admit(c.state, c.opts, c.prepared, :fetch)
      assert owner == c.owner
      state = %{c.state | notifications: Ring.new(), notification_runs: %{}}
      {:accepted, root, state} = Scheduler.admit(state, c.opts, c.prepared, :fetch, :root)
      assert root != c.owner
      assert {:ok, claim, :fetch, %{id: ^root}, state} = checkout(drain(state), c.opts.queue)
      assert {:ok, state} = Scheduler.publish(state, claim, source())
      assert Map.keys(state.representations) == [c.id]
    end

    test "keeps its identity when the cookies change, also while it is requested again", c do
      opts = %{c.opts | cookie_proof: make_ref()}
      assert {:existing, owner, _} = Scheduler.admit(c.state, opts, c.prepared, :fetch)
      assert owner == c.owner
      other = %{opts | javascript_goal: :module}
      {:accepted, second, state} = Scheduler.admit(c.state, other, c.prepared, :fetch)
      assert {:ok, _claim, :fetch, %{id: ^second}, state} = checkout(drain(state), opts.queue)
      assert {:existing, ^owner, _} = Scheduler.admit(state, opts, c.prepared, :fetch)
      assert {:existing, ^second, _} = Scheduler.admit(state, other, c.prepared, :fetch)
    end
  end

  describe "the source of a job that gave way" do
    setup do
      {opts, prepared} = request()
      {:accepted, owner, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
      {:ok, claim, :fetch, job, state} = checkout(state, opts.queue)
      {:ok, state} = Scheduler.publish(state, claim, source())
      id = job.representation_id
      %{opts: opts, prepared: prepared, owner: owner, claim: claim, id: id, state: state}
    end

    test "can as well, and is requested again by that job", c do
      refute Scheduler.idle_source?(c.state, c.id)
      assert restart_source(c.state, c.claim, :response) == :yield
      {:ok, state} = restart(c.state, c.claim, :yield)
      assert Scheduler.idle_source?(state, c.id)
      assert {:ok, id, state} = Scheduler.take_oldest_source(state)
      assert id == c.id
      {_source, state} = Scheduler.evict_source(state, c.id)

      # Another job for the same response waits for it.
      other = %{c.opts | javascript_goal: :module}
      {:accepted, second, state} = Scheduler.admit(state, other, c.prepared, :fetch)
      assert %{status: {:waiting, _}} = state.frontier.jobs[second]
      owner = c.owner
      assert {:ok, claim, :fetch, %{id: ^owner}, state} = checkout(drain(state), c.opts.queue)
      assert {:ok, state} = Scheduler.publish(state, claim, source())
      refute Scheduler.idle_source?(state, c.id)
      assert {:ok, _claim, :interpret, %{id: ^second}, _} = checkout(drain(state), c.opts.queue)
    end

    test "can until the job begins again", c do
      {:ok, state} = restart(c.state, c.claim, :yield)
      {:ok, claim, :interpret, _job, state} = checkout(drain(state), c.opts.queue)
      assert Scheduler.idle_source?(state, c.id)
      refute Scheduler.idle_source?(Scheduler.begun(state, claim), c.id)

      {_source, state} = Scheduler.evict_source(state, c.id)
      assert Scheduler.lost_source?(state, claim)
      refute Scheduler.lost_source?(c.state, c.claim)
      {:ok, state} = restart(state, claim, :yield)
      owner = c.owner
      assert {:ok, _claim, :fetch, %{id: ^owner}, _} = checkout(drain(state), c.opts.queue)
    end

    test "stays when the job runs again from it", c do
      assert restart_source(c.state, c.claim, :source) == :keep
      {:ok, state} = restart(c.state, c.claim, :keep)
      refute Scheduler.idle_source?(state, c.id)
      assert {:ok, _claim, :interpret, _job, _state} = checkout(drain(state), c.opts.queue)
    end

    test "stays when another job has it", c do
      other = %{c.opts | javascript_goal: :module}
      {:accepted, _second, state} = Scheduler.admit(c.state, other, c.prepared, :fetch)
      {:ok, state} = restart(state, c.claim, :yield)
      refute Scheduler.idle_source?(state, c.id)
    end

    test "stays when several jobs that gave way have it", c do
      other = %{c.opts | javascript_goal: :module}
      {:accepted, _second, state} = Scheduler.admit(c.state, other, c.prepared, :fetch)
      {:ok, second, :interpret, _job, state} = checkout(drain(state), c.opts.queue)
      {:ok, state} = restart(state, second, :yield)
      {:ok, state} = restart(state, c.claim, :yield)
      refute Scheduler.idle_source?(state, c.id)
    end

    test "a job cannot run again from what it has not got, or when it has ended", c do
      private = Scheduler.invalidate(c.state, c.id)
      for point <- [:response, :source], do: refute(restart_source(private, c.claim, point))
      {:ok, state} = Scheduler.complete(c.state, c.claim, limit(), :completion)
      for point <- [:start, :response], do: refute(restart_source(state, c.claim, point))
      refute restart_source(c.state, make_ref(), :start)
    end

    test "a request is not sent again when its response set cookies", c do
      assert restart_source(c.state, c.claim, :start, true) == :none
      assert restart_source(c.state, c.claim, :transport, false) == :none
      refute restart_source(c.state, c.claim, :transport, true)

      state = put_in(c.state, [Access.key(:representations), c.id, :source, :cookies?], true)
      assert restart_source(state, c.claim, :response) == :keep
      {:ok, state} = restart(state, c.claim, :keep)
      refute Scheduler.idle_source?(state, c.id)
    end

    test "a response that no other job can use stays for the one that requested it", c do
      {:accepted, owner, state} = Scheduler.admit(Scheduler.new(), c.opts, c.prepared, :fetch)
      {:ok, claim, :fetch, _job, state} = checkout(state, c.opts.queue)
      own = put_in(source().reuse.disposition, :private)
      {:ok, state} = Scheduler.publish(state, claim, own)
      refute restart_source(state, claim, :response)
      assert restart_source(state, claim, :response, false, own) == :yield
      assert restart_source(state, claim, :source, false, own) == :keep
      {:ok, state} = restart(state, claim, :keep, own)
      assert {nil, state} = unused(state)
      assert {:ok, claim, :interpret, %{id: ^owner}, state} = checkout(drain(state), c.opts.queue)
      assert {:own, ^own} = Scheduler.response(state, claim, state.claims[claim].representation)

      # It goes with the job.
      state = finish(state, claim, Outcome.new(:succeeded))
      assert {%{receipt: :body}, state} = unused(state)
      assert {state.kept, state.resumed, state.first} == {MapSet.new(), %{}, %{}}
    end

    test "a response of its own that gave way is requested again", c do
      {:accepted, owner, state} = Scheduler.admit(Scheduler.new(), c.opts, c.prepared, :fetch)
      {:ok, claim, :fetch, job, state} = checkout(state, c.opts.queue)
      own = put_in(source().reuse.disposition, :private)
      {:ok, state} = Scheduler.publish(state, claim, own)
      {:ok, state} = restart(state, claim, :yield, own)
      assert Scheduler.yielded?(state, job.representation_id)
      {:ok, begun, :interpret, _job, state} = checkout(drain(state), c.opts.queue)
      {^own, state} = Scheduler.evict_source(state, job.representation_id)
      assert MapSet.size(state.kept) == 0
      assert Scheduler.lost_source?(state, begun)
      assert Scheduler.response(state, begun, job.representation_id) |> elem(0) == :error
      {:ok, state} = restart(state, begun, :none)
      assert {:ok, _claim, :fetch, %{id: ^owner}, _} = checkout(drain(state), c.opts.queue)
    end

    test "a job that is claimed on its own is not claimed again", c do
      {:ok, state} = restart(c.state, c.claim, :keep)
      {:ok, _claim, :interpret, _job, state} = Scheduler.claim_target(state, c.owner)
      assert state.first == %{}
    end

    test "a job whose response stays comes before those that gave way without one", c do
      {:accepted, second, state} = admit_other(c, c.state, :other)
      {:ok, claim, :fetch, _job, state} = checkout(state, c.opts.queue)
      run = {c.opts.scope, c.opts.generation}
      {:ok, state} = restart(state, claim, :none)
      refute Scheduler.pinned?(state, run)
      {:ok, state} = restart(state, c.claim, :keep)
      assert Scheduler.pinned?(state, run)

      owner = c.owner
      {:ok, first, :interpret, %{id: ^owner}, state} = checkout(state, c.opts.queue)
      assert Scheduler.pinned_claim?(state, first)
      {:ok, next, :fetch, %{id: ^second}, state} = checkout(state, c.opts.queue)
      refute Scheduler.pinned_claim?(state, next)
      refute Scheduler.behind?(state, next, c.opts.queue)
      refute Scheduler.pinned?(Scheduler.begun(state, first), run)
    end

    test "a claim comes after a job whose response stays, until that is claimed", c do
      {:accepted, _second, state} = admit_other(c, c.state, :other)
      {:ok, claim, :fetch, _job, state} = checkout(state, c.opts.queue)
      {:ok, state} = restart(state, c.claim, :keep)
      assert Scheduler.behind?(state, claim, c.opts.queue)
      refute Scheduler.behind?(state, claim, make_ref())
      {:ok, first, _mode, _job, state} = checkout(state, c.opts.queue)
      refute Scheduler.behind?(state, claim, c.opts.queue)
      state = finish(state, first, limit())
      refute Scheduler.pinned?(state, {c.opts.scope, c.opts.generation})
    end

    test "a job that gave way comes before others, with what it has left", c do
      {:accepted, second, state} = admit_other(c, c.state, :other)
      {:ok, state} = restart(state, c.claim, :yield)
      owner = c.owner
      assert {:ok, _claim, _mode, %{id: ^owner} = job, state} = checkout(state, c.opts.queue)
      opts = Completion.claimed_options(state, job, make_ref(), :interpret)
      assert %{credit_resumed: %{retries: 2, order: 7}, crawler_deadline: :rest} = opts
      assert {:ok, _claim, :fetch, %{id: ^second} = job, state} = checkout(state, c.opts.queue)
      opts = Completion.claimed_options(state, job, make_ref(), :fetch)
      refute Map.has_key?(opts, :credit_resumed)
      assert state.first == %{}
    end

    test "nothing is left of a job that gave way and has ended", c do
      {:ok, state} = restart(c.state, c.claim, :yield)
      {:ok, claim, _mode, _job, state} = checkout(drain(state), c.opts.queue)
      assert MapSet.size(finish(state, claim, limit()).yielded) == 0
    end
  end

  defp admit_other(c, state, name) do
    opts = %{c.opts | url: "https://scheduler.test/#{name}"}
    Scheduler.admit(state, opts, %{c.prepared | equivalence: name}, :fetch)
  end

  defp restart_source(state, claim, point, cookies? \\ false, own \\ nil),
    do: Scheduler.restart_source(state, claim, point, cookies?, own)

  defp restart(state, claim, source, own \\ nil) do
    resumed = %{deadline: :rest, retries: 2, order: 7}
    state |> Scheduler.gave_way(claim, source, own, resumed) |> Scheduler.restart(claim)
  end

  defp limit, do: Outcome.new(:limited, {:limit, :max_retained_bytes})

  defp source,
    do: %{
      value: :response,
      receipt: :body,
      cookies?: false,
      reuse: %{disposition: :candidate, dependency: :initial}
    }

  defp finish(state, claim, outcome) do
    {:ok, state} = Scheduler.complete(state, claim, outcome, :completion)
    Scheduler.release(state, claim)
  end

  # The source that goes, as the Store takes it.
  defp unused(state) do
    case Scheduler.take_unused(state) do
      :empty -> {nil, state}
      {:ok, _id, false, state} -> unused(state)
      {:ok, id, true, state} -> Scheduler.evict_source(state, id)
    end
  end

  defp private_response(state, claim) do
    {:ok, state} =
      Scheduler.publish(state, claim, %{
        reuse: %{disposition: :private, dependency: :initial},
        value: nil,
        receipt: make_ref()
      })

    state
  end

  defp request do
    scope = make_ref()

    opts =
      Crawler.Options.assign_defaults(%{
        scope: scope,
        generation: {make_ref(), scope, make_ref()},
        queue: self(),
        url: "https://scheduler.test/script",
        javascript_goal: :script,
        cookie_proof: make_ref()
      })

    prepared = %PreparedRequest{
      request: nil,
      equivalence: :frozen,
      context: %PreparedRequest.Context{allow_redirect: true, policy: %{}, cookie_partition: nil}
    }

    {opts, prepared}
  end

  defp checkout(state, queue) do
    case Scheduler.checkout(state, queue) do
      {:maintenance, state} -> checkout(drain(state), queue)
      result -> result
    end
  end

  defp drain(state) do
    case Scheduler.maintenance(state, 32) do
      {:more, _, state} -> drain(state)
      {:done, _, state} -> state
    end
  end

  defp acknowledge_notifications(state) do
    case Scheduler.take_notification(state) do
      {:ok, _, state} -> acknowledge_notifications(state)
      :empty -> state
    end
  end
end

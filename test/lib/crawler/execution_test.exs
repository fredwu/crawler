defmodule Crawler.ExecutionTest do
  use ExUnit.Case, async: true

  # Long enough for the gated setup to finish while other async modules
  # compete for the schedulers; waiting it out overlaps their work.
  @expiry 1_000

  alias Crawler.Deadline
  alias Crawler.Execution
  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.StoreInspection

  test "a stale run returns before starting a nested executor" do
    scope = make_ref()
    generation = Store.generation(scope)
    Store.dispose_scope(scope)
    parent = self()

    assert Execution.run(%{scope: scope, generation: generation}, fn _ ->
             send(parent, :stale_callback)
           end) == {:error, :stale}

    refute_received :stale_callback
  end

  test "a nested execution of another scope without a run is refused" do
    store = Process.whereis(Store)
    scope = make_ref()
    other = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    assert Execution.run(%{scope: scope}, fn _ ->
             Execution.run(%{scope: other}, fn _ -> :ran end)
           end) == {:error, :stale}

    assert Process.whereis(Store) == store
    refute is_map_key(:sys.get_state(Store).scopes, other)

    opts = Crawler.Options.assign_defaults(%{scope: scope, generation: nil})
    assert Store.begin_execution(opts, Deadline.after_ms(5_000), nil, []) == {:error, :stale}
  end

  test "intentional retirement returns typed stale without leaking its revocation signal" do
    scope = make_ref()
    generation = Store.generation(scope)

    assert Execution.run(%{scope: scope, generation: generation}, fn _ ->
             Store.dispose_scope(scope)

             receive do
               :never -> :ok
             end
           end) == {:error, :stale}

    refute_received {:crawler_execution_revoked, _, _, _}
  end

  test "a manually acquired lease revokes without terminating its caller" do
    scope = make_ref()
    generation = Store.generation(scope)
    deadline = Deadline.after_ms(5_000)
    opts = Crawler.Options.assign_defaults(%{scope: scope, generation: generation})
    {:ok, lease, _reserved} = Store.begin_execution(opts, deadline, nil, [])
    send(Process.whereis(Store), {:expire_execution, lease})
    :sys.get_state(Store)
    refute Authority.execution_current?(lease)
    assert :ok = Store.end_execution(lease)
    Store.dispose_scope(scope)
    assert Process.alive?(self())
  end

  test "an unexpected executor kill remains an exit" do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    assert catch_exit(Execution.run(%{scope: scope}, fn _ -> Process.exit(self(), :kill) end)) ==
             :killed

    refute_received {:crawler_execution_revoked, _, _, _}
  end

  test "expiry revokes only the executor lease and sibling work remains authorized" do
    scope = make_ref()
    generation = Store.generation(scope)
    opts = %{scope: scope, generation: generation, attempt_timeout: 500}
    on_exit(fn -> Store.dispose_scope(scope) end)
    parent = self()

    task =
      Task.async(fn ->
        Execution.run(opts, fn bound ->
          send(parent, {:sibling, bound})

          receive do
            :finish -> :ok
          end

          assert Store.add({"http://live-sibling/", scope}, generation) |> elem(0) == :ok
          :live
        end)
      end)

    assert_receive {:sibling, sibling}

    assert Execution.run(%{opts | attempt_timeout: 20}, fn _ ->
             receive do
               :never -> :ok
             end
           end) == {:error, {:deadline, :attempt}}

    assert Authority.current?(scope, generation, nil, sibling.execution_lease)
    send(task.pid, :finish)
    # The executor is distinct from the direct caller.
    [{_, executor, _, _, _, _}] =
      :ets.lookup(Crawler.Store.Authority.Executions, sibling.execution_lease)

    send(executor, :finish)
    assert Task.await(task) == :live
    assert Store.current?(scope, generation)
  end

  test "expiry charges only active control transports, including nested intervals" do
    runs =
      for active <- 0..2 do
        scope = make_ref()
        on_exit(fn -> Store.dispose_scope(scope) end)
        {active, scope, Task.async(fn -> expire_transports(scope, active) end)}
      end

    for {active, scope, task} <- runs do
      assert Task.await(task, :infinity) == {:error, {:deadline, :attempt}}
      assert :sys.get_state(Store).scopes[scope].control_bytes == 7 + 100 * active
    end
  end

  defp expire_transports(scope, active) do
    Execution.run(%{scope: scope, attempt_timeout: @expiry, max_body: 100}, fn bound ->
      assert :ok = Store.account_control_entity(bound, 1, 7)

      for _ <- 1..active//1 do
        assert :ok = Store.control_transport_started(bound)
      end

      receive do: (:never -> :ok)
    end)
  end

  test "a closed transport is not charged again during later executor work" do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    assert Execution.run(%{scope: scope, attempt_timeout: @expiry, max_body: 100}, fn bound ->
             assert :ok = Store.control_transport_started(bound)
             assert :ok = Store.account_control_entity(bound, 1, 7)
             assert :ok = Store.control_transport_finished(bound)
             receive do: (:never -> :ok)
           end) == {:error, {:deadline, :attempt}}

    assert :sys.get_state(Store).scopes[scope].control_bytes == 7
  end

  test "a live execution cannot borrow a sibling run's mutation authority" do
    scope = make_ref()
    sibling = make_ref()
    generation = Store.generation(sibling)

    on_exit(fn ->
      Store.dispose_scope(scope)
      Store.dispose_scope(sibling)
    end)

    assert :ok =
             Execution.run(%{scope: scope}, fn _owned ->
               assert {:error, :stale} =
                        Store.add({"https://execution.test/foreign", sibling}, generation)

               assert {:ok, _} = Store.add({"https://execution.test/own", scope})
               :ok
             end)

    assert Store.find({"https://execution.test/foreign", sibling}) == nil
    assert Store.find({"https://execution.test/own", scope}) != nil
    assert Store.current?(sibling, generation)
  end

  test "clear_execution removes :crawler_completion_result from the executor dictionary" do
    scope = make_ref()
    parent = self()
    on_exit(fn -> Store.dispose_scope(scope) end)

    opts = %{
      scope: scope,
      url: "https://execution.test/clear-completion",
      respect_robots: false
    }

    assert :ok =
             Execution.run_job(opts, fn owned ->
               send(parent, {:target, owned.target_handle})

               Process.put(
                 :crawler_completion_result,
                 {:ok, Crawler.Job.Outcome.new(:failed, :leaked)}
               )

               :ok
             end)

    assert_receive {:target, target}
    assert %{status: :succeeded} = StoreInspection.target_outcome(target)
  end

  test "Store.State removes empty scope maps from state.robots when deleting the last origin" do
    scope = make_ref()
    origin = "https://robots-cleanup.test"
    state = %Crawler.Store.State{incarnation: make_ref()}

    {{:reply, :owner}, state} =
      Crawler.Store.State.claim_robots(
        state,
        scope,
        origin,
        {self(), make_ref()},
        self(),
        nil,
        "*"
      )

    assert Map.has_key?(state.robots, scope)

    {[], state} = Crawler.Store.State.forget_robots(state, scope, origin, self(), nil)
    refute Map.has_key?(state.robots, scope)

    {{:reply, :owner}, state} =
      Crawler.Store.State.claim_robots(
        state,
        scope,
        origin,
        {self(), make_ref()},
        self(),
        nil,
        "*"
      )

    {:loading, ref, _, _, _} = state.robots[scope][origin]
    {[], state} = Crawler.Store.State.robots_down(state, ref)
    refute Map.has_key?(state.robots, scope)
  end

  test "Store.Scheduler prunes completed and rebound sharers while retaining succeeded sources" do
    alias Crawler.HTTP.PreparedRequest
    alias Crawler.Job.Outcome
    alias Crawler.Store.Scheduler

    scope = make_ref()
    generation = {make_ref(), scope, make_ref()}

    opts =
      Crawler.Options.assign_defaults(%{
        scope: scope,
        generation: generation,
        queue: self(),
        url: "https://sharers.test/script",
        javascript_goal: :script,
        cookie_proof: make_ref()
      })

    prepared = %PreparedRequest{
      request: nil,
      equivalence: :frozen,
      context: %PreparedRequest.Context{allow_redirect: true, policy: %{}, cookie_partition: nil}
    }

    other = %{opts | javascript_goal: :module}
    third = %{opts | javascript_goal: :worker}

    {:accepted, _owner, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
    {:accepted, second, state} = Scheduler.admit(state, other, prepared, :fetch)
    {:accepted, third_id, state} = Scheduler.admit(state, third, prepared, :fetch)

    {:ok, claim1, :fetch, job1, state} = checkout_scheduler(state, opts.queue)
    rep_id = job1.representation_id
    assert Enum.sort(state.representations[rep_id].sharers) == Enum.sort([second, third_id])

    source = %{
      value: :response,
      receipt: :body,
      cookies?: false,
      reuse: %{disposition: :candidate, dependency: :initial}
    }

    {:ok, state} = Scheduler.publish(state, claim1, source)

    {:ok, state} =
      Scheduler.complete(
        state,
        claim1,
        Outcome.new(:limited, {:limit, :max_retained_bytes}),
        :completion
      )

    state = Scheduler.release(state, claim1)

    state = drain_scheduler(state)
    {:ok, claim2, :interpret, %{id: ^second}, state} = checkout_scheduler(state, opts.queue)
    {:ok, state} = Scheduler.complete(state, claim2, Outcome.new(:succeeded), :completion)
    state = Scheduler.release(state, claim2)

    refute second in state.representations[rep_id].sharers
    assert third_id in state.representations[rep_id].sharers

    {:ok, claim3, :interpret, %{id: ^third_id}, state} = checkout_scheduler(state, opts.queue)
    state = Scheduler.park(state, claim3)
    state = Scheduler.reattempt(state, third_id, make_ref())

    assert state.representations[rep_id].sharers == []
    assert {:ok, ^rep_id, false, _state} = Scheduler.take_unused(state)
  end

  defp checkout_scheduler(state, queue) do
    case Crawler.Store.Scheduler.checkout(state, queue) do
      {:maintenance, state} -> checkout_scheduler(drain_scheduler(state), queue)
      result -> result
    end
  end

  defp drain_scheduler(state) do
    case Crawler.Store.Scheduler.maintenance(state, 64) do
      {:done, _count, state} -> state
      {:more, _count, state} -> drain_scheduler(state)
    end
  end
end

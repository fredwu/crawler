defmodule Crawler.ExecutionExpiryTest do
  # Sync because it suspends the Store that every crawl shares.
  use ExUnit.Case, async: false

  alias Crawler.Deadline
  alias Crawler.Execution
  alias Crawler.Store
  alias Crawler.Store.Authority

  test "an already queued mutation cannot commit after absolute expiry" do
    scope = make_ref()
    parent = self()
    opts = %{scope: scope, attempt_timeout: 150, respect_robots: false}
    on_exit(fn -> Store.dispose_scope(scope) end)

    caller =
      spawn(fn ->
        result =
          Execution.run(opts, fn bound ->
            send(parent, {:executor, self(), bound})

            receive do
              :mutate -> :ok
            end

            send(parent, :mutation_sent)
            Store.add({"http://queued-expiry/", scope}, bound.generation)
          end)

        send(parent, {:finished, result})
      end)

    assert_receive {:executor, executor, bound}
    :sys.suspend(Store)

    try do
      send(executor, :mutate)
      assert_receive :mutation_sent
      wait_until(bound.crawler_deadline.at + 5)
      refute Authority.current?(scope, bound.generation, nil, bound.execution_lease)
    after
      :sys.resume(Store)
    end

    assert_receive {:finished, {:error, {:deadline, :attempt}}}, 1_000
    assert Store.find({"http://queued-expiry/", scope}) == nil
    refute Process.alive?(executor)
    refute Process.alive?(caller)
  end

  defp wait_until(at) do
    reference = make_ref()
    Process.send_after(self(), reference, max(at - Deadline.now(), 0))

    receive do
      ^reference -> :ok
    end
  end
end

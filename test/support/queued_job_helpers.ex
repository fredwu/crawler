defmodule Crawler.QueuedJobHelpers do
  @moduledoc """
  Real queued jobs for tests that need work on a queue but no crawl.

  They use the Store calls of a queued crawl and its worker. No request is sent.
  """

  import Crawler.TestHelpers, only: [wait: 1]
  import ExUnit.Assertions

  alias Crawler.Fetcher.Requester
  alias Crawler.Store

  @finished Crawler.Job.Outcome.from_result({:warn, :fixture_finished})

  @doc "Admits one fetch to `queue`, which stays pending in the run until it ends."
  def admit_queued(scope, generation, queue) do
    opts =
      Crawler.Options.assign_defaults(%{
        url: "http://queued.example/#{System.unique_integer([:positive])}",
        scope: scope,
        generation: generation,
        queue: queue,
        max_pages: :infinity,
        max_body: 1_024,
        max_analysis_bytes: 2_097_152,
        respect_robots: false
      })

    # Only the admission reads the generation, so that its answer is the Store's.
    {:ok, prepared} = opts |> Map.delete(:generation) |> Requester.prepare()
    with {:ok, _admitted} <- Store.admit_job(opts, prepared, :fetch, :reference), do: :ok
  end

  @doc """
  Admits one fetch to `queue` and claims it in a worker, so that a later checkout
  of the queue does not get it. `finish_claim/1` ends the job.
  """
  def claim_queued(scope, generation, queue) do
    :ok = admit_queued(scope, generation, queue)
    claim_next(queue)
  end

  @doc "Claims the next job of `queue` and ends it, as a worker does."
  def finish_queued(queue), do: queue |> claim_next() |> finish_claim()

  def finish_claim({worker, claim}) do
    monitor = Process.monitor(worker)
    send(worker, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5_000
    # The Store releases the claim when it sees that the worker ended.
    wait(fn -> refute Map.has_key?(:sys.get_state(Store).scheduler_workers, claim) end)
    :ok
  end

  @doc """
  Enrolls `queues` in the scope's run with no job, by the state function that an
  admission uses. For an archive that its first job and a direct finalizer own: a
  queued job would give it to the Store's export driver.
  """
  def enroll_queues(scope, queues) do
    :sys.replace_state(Store, fn state ->
      queues
      |> Enum.reduce(state, &Store.State.register_queue(&2, scope, &1))
      |> Store.Authority.sync()
    end)

    :ok
  end

  # A retired claim kills its worker, so the test process cannot be one.
  defp claim_next(queue) do
    observer = self()

    worker =
      spawn(fn ->
        test = Process.monitor(observer)
        {:ok, claim, :fetch, _opts} = Store.checkout_job(queue)
        send(observer, {:claimed_queued, self(), claim})

        receive do
          :finish -> :ok = Store.complete_job(claim, @finished, :completion)
          {:DOWN, ^test, :process, ^observer, _reason} -> :ok
        end
      end)

    assert_receive {:claimed_queued, ^worker, claim}, 5_000
    {worker, claim}
  end
end

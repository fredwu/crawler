defmodule Crawler.Fetcher.RetrierTest do
  use Crawler.TestCase, async: true

  alias Crawler.Deadline
  alias Crawler.Fetcher.Retrier
  alias Crawler.Fetcher.Retryable

  doctest Retrier

  test "retries a transient failure the requested number of extra times" do
    attempts = :counters.new(1, [:atomics])

    result =
      Retrier.perform(
        fn ->
          :counters.add(attempts, 1, 1)

          if :counters.get(attempts, 1) < 3,
            do: {:error, %Retryable{result: {:error, :down}, status: 503}},
            else: :ok
        end,
        %{retries: 2, retry_base_delay: 0}
      )

    assert result == :ok
    assert :counters.get(attempts, 1) == 3
  end

  test "an exhausted retry keeps the final transient failure" do
    attempts = :counters.new(1, [:atomics])
    failure = %Retryable{result: {:error, :down}, status: 500}

    assert {:error, ^failure} =
             Retrier.perform(
               fn ->
                 :counters.add(attempts, 1, 1)
                 {:error, failure}
               end,
               %{retries: 2, retry_base_delay: 0}
             )

    assert :counters.get(attempts, 1) == 3
  end

  test "warnings and errors without retry evidence are final" do
    for result <- [
          {:warn, "skip"},
          {:error, :down},
          {:error, "Failed to fetch, status code: 404"},
          {:error, {:limit, :max_retained_bytes}},
          {:error, {:deadline, :attempt}},
          {:error, {:deadline, :run}},
          {:error, :stale},
          {:error, :cancelled},
          {:error, :closed_export},
          {:error, :representation_deferred},
          {:error, :control_prepared}
        ] do
      attempts = :counters.new(1, [:atomics])

      assert Retrier.perform(
               fn ->
                 :counters.add(attempts, 1, 1)
                 if :counters.get(attempts, 1) == 1, do: result, else: :ok
               end,
               %{retries: 2, retry_base_delay: 0}
             ) == result

      assert :counters.get(attempts, 1) == 1
    end
  end

  test "Retry-After sets the delay before the next attempt" do
    owner = self()
    attempts = :counters.new(1, [:atomics])

    assert :ok =
             Retrier.perform(
               fn ->
                 send(owner, {:attempt, Deadline.now()})
                 :counters.add(attempts, 1, 1)

                 if :counters.get(attempts, 1) == 1,
                   do:
                     {:error, %Retryable{result: {:error, :busy}, status: 429, retry_after: 50}},
                   else: :ok
               end,
               %{retries: 1, crawler_deadline: Deadline.after_ms(5_000)}
             )

    assert_received {:attempt, first}
    assert_received {:attempt, second}
    assert second - first >= 50
  end

  test "the delay goes on from the retries that a job made before it gave way" do
    failure = {:error, Retryable.new("failed", %Req.Response{status: 503})}
    test = self()

    perform = fn made ->
      opts = %{retries: 1, retry_base_delay: 10, crawler_deadline: Deadline.after_ms(1_000)}

      Retrier.perform(
        fn ->
          send(test, {:attempt, made})
          failure
        end,
        Map.put(opts, :retries_made, made)
      )
    end

    for made <- [0, 10], do: assert(perform.(made) == failure)
    for made <- [0, 0, 10], do: assert_received({:attempt, ^made})

    # That delay is at least 5 seconds.
    refute_received {:attempt, 10}
  end

  test "a delay that does not fit the attempt or run deadline fails without a retry" do
    for deadline <- [Deadline.after_ms(5_000), Deadline.after_ms(5_000, :run)],
        key <- [:crawler_deadline, :run_deadline] do
      attempts = :counters.new(1, [:atomics])
      failure = %Retryable{result: {:error, :busy}, status: 503, retry_after: 60_000}

      assert {:error, ^failure} =
               Retrier.perform(
                 fn ->
                   :counters.add(attempts, 1, 1)
                   {:error, failure}
                 end,
                 %{:retries => 3, key => deadline}
               )

      assert :counters.get(attempts, 1) == 1
    end
  end

  test "backoff grows from the base delay and is refused when it cannot fit" do
    attempts = :counters.new(1, [:atomics])

    assert {:error, %Retryable{}} =
             Retrier.perform(
               fn ->
                 :counters.add(attempts, 1, 1)
                 {:error, %Retryable{result: {:error, :down}}}
               end,
               %{retries: 3, retry_base_delay: 10_000, crawler_deadline: Deadline.after_ms(4_000)}
             )

    assert :counters.get(attempts, 1) == 1
  end

  test "a callback exception propagates immediately without consuming retry attempts" do
    attempts = :counters.new(1, [:atomics])

    assert_raise RuntimeError, "callback failed", fn ->
      Retrier.perform(
        fn ->
          :counters.add(attempts, 1, 1)
          raise "callback failed"
        end,
        %{retries: 3}
      )
    end

    assert :counters.get(attempts, 1) == 1
  end

  test "an advertised delay longer than a day is compared with the deadline unchanged" do
    two_days = 172_800
    date = DateTime.add(DateTime.utc_now(), two_days, :second)

    for value <- [
          Integer.to_string(two_days),
          Calendar.strftime(date, "%a, %d %b %Y %H:%M:%S GMT")
        ] do
      attempts = :counters.new(1, [:atomics])
      response = Req.Response.new(status: 503, headers: [{"retry-after", value}])
      failure = Retryable.new(:busy, response)
      assert_in_delta failure.retry_after, two_days * 1_000, 5_000

      # The deadline leaves room for a day, but not for the two days advertised.
      task =
        Task.async(fn ->
          Retrier.perform(
            fn ->
              :counters.add(attempts, 1, 1)
              {:error, failure}
            end,
            %{retries: 1, crawler_deadline: Deadline.after_ms(86_500_000)}
          )
        end)

      outcome = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
      assert outcome == {:ok, {:error, failure}}
      assert :counters.get(attempts, 1) == 1
    end
  end

  test "a delay that a timer cannot represent fails without a retry" do
    attempts = :counters.new(1, [:atomics])
    response = Req.Response.new(status: 503, headers: [{"retry-after", "9999999999"}])
    failure = Retryable.new(:busy, response)

    for opts <- [%{}, %{crawler_deadline: Deadline.after_ms(99_999_999_999_999)}] do
      assert Retrier.perform(
               fn ->
                 :counters.add(attempts, 1, 1)
                 {:error, failure}
               end,
               Map.put(opts, :retries, 1)
             ) == {:error, failure}
    end

    assert :counters.get(attempts, 1) == 2
  end

  test "Retry-After evidence is bounded and parsed from seconds or an HTTP date" do
    evidence = fn value ->
      Retryable.new(:busy, Req.Response.new(status: 503, headers: [{"retry-after", value}]))
    end

    assert %Retryable{status: 503, retry_after: 2_000} = evidence.("2")
    assert %Retryable{retry_after: 999_999_999_999_000} = evidence.("999999999999")
    assert %Retryable{retry_after: 0} = evidence.("Wed, 21 Oct 2015 07:28:00 GMT")
    assert %Retryable{retry_after: nil} = evidence.("-1")
    assert %Retryable{retry_after: nil} = evidence.("soon")
    assert %Retryable{retry_after: nil} = evidence.(String.duplicate("x", 65))
    assert %Retryable{retry_after: 5_000} = evidence.(String.duplicate("0", 64) <> "5")
    assert %Retryable{retry_after: 0} = evidence.(String.duplicate("0", 65))
    assert %Retryable{retry_after: delay} = evidence.(String.duplicate("1", 65))
    assert delay > 4_294_967_295
    assert %Retryable{status: nil, retry_after: nil} = Retryable.new(:down, :timeout)
  end
end

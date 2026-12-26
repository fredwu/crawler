defmodule Crawler.TestHelpers do
  import ExUnit.Assertions, only: [assert: 1, refute: 1]

  def start_crawl(url, opts \\ []) do
    result = Crawler.crawl(url, opts)

    case result do
      {:ok, crawl} ->
        owned_queue? = is_nil(Enum.into(opts, %{})[:queue])

        case Crawler.ReqTestSite.track_crawl(crawl, owned_queue?: owned_queue?) do
          :ok -> result
          {:error, _} = error -> error
        end

      _ ->
        result
    end
  end

  @doc """
  Drops what other tests left in the Store and waits until it is gone. Their idle
  source caches give way when memory is short, which changes what a test of the
  shared budget measures. Only a sync test may call it.
  """
  def empty_store do
    for {{scope, _generation}, _run} <- :sys.get_state(Crawler.Store).resources.runs,
        do: Crawler.Store.dispose_scope(scope)

    wait(fn -> assert :sys.get_state(Crawler.Store).resources.runs == %{} end)
  end

  # Retry sleeps can run late when the suite is loaded.
  def wait(fun), do: wait(15_000, fun)

  def wait(timeout, fun) when is_integer(timeout) and timeout >= 0 do
    wait_until(System.monotonic_time(:millisecond) + timeout, fun, 1)
  end

  defp wait_until(deadline, fun, pause) do
    fun.()
  rescue
    error in ExUnit.AssertionError ->
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        reraise error, __STACKTRACE__
      end

      receive do
      after
        min(pause, remaining) -> wait_until(deadline, fun, min(2 * pause, 10))
      end
  end

  @physical_tmp {__MODULE__, :physical_tmp}

  @doc """
  The system temporary directory with symlinks resolved, read once per VM.
  Export roots refuse symlinked ancestors, and macOS links `/tmp` and `/var`.
  """
  def physical_tmp do
    case :persistent_term.get(@physical_tmp, nil) do
      nil ->
        {path, 0} = System.cmd("pwd", ["-P"], cd: System.tmp_dir!())
        path = String.trim(path)
        :persistent_term.put(@physical_tmp, path)
        path

      path ->
        path
    end
  end

  def tmp(path \\ "", filename \\ "") do
    tmp_path = Path.join([File.cwd!(), "test", "tmp", path])

    File.mkdir_p(tmp_path)

    Path.join(tmp_path, filename)
  end

  @doc "Removes what a crawl saved. One that was stopped can still be writing there."
  def remove(directory) do
    wait(fn -> assert {:ok, _removed} = File.rm_rf(directory) end)
    :ok
  end

  @doc "Waits until the crawl ends. How long that takes depends on its work and the machine."
  def await_idle(opts) do
    wait(60_000, fn -> refute Crawler.running?(opts) end)
  end

  @doc "Waits until the crawl's job `target` ends and returns its outcome."
  def await_outcome(target) do
    wait(fn ->
      assert %Crawler.Job.Outcome{} = outcome = Crawler.StoreInspection.target_outcome(target)
      outcome
    end)
  end

  def unique_scope(name), do: "#{name}-#{System.unique_integer([:positive])}"

  def image_file do
    {:ok, file} = File.read("test/fixtures/introducing-elixir.jpg")
    file
  end
end

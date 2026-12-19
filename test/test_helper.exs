defmodule Crawler.TestCleanup do
  @moduledoc false

  def clean_all do
    clean_test_tmp(Path.join([File.cwd!(), "test", "tmp"]))

    [File.cwd!(), "tmp", "Crawler.*"]
    |> Path.join()
    |> Path.wildcard(match_dot: true)
    |> Enum.each(&File.rm_rf/1)

    File.rmdir(Path.join(File.cwd!(), "tmp"))
  end

  def clean_test_tmp(dir) do
    [dir, "*"]
    |> Path.join()
    |> Path.wildcard(match_dot: true)
    |> Enum.reject(&(Path.basename(&1) == ".gitkeep"))
    |> Enum.each(&File.rm_rf/1)
  end
end

# Tests write into test/tmp/ (including hidden `.crawler-fs-*` claim/stage dirs)
# and `@tag :tmp_dir` writes below the repository-root tmp/.
Crawler.TestCleanup.clean_all()
ExUnit.after_suite(fn _result -> Crawler.TestCleanup.clean_all() end)

# A dead permanent kernel child stops the whole VM (`Kernel pid terminated
# (application_controller) ({application_terminated,kernel,shutdown})`), and
# the logger is gone by then. Name the child on raw stderr first.
spawn(fn ->
  for {id, pid, _type, _modules} <- Supervisor.which_children(:kernel_sup), is_pid(pid) do
    Process.monitor(pid)
    {pid, id}
  end
  |> Map.new()
  |> then(fn children ->
    receive do
      {:DOWN, _ref, :process, pid, reason} ->
        :erlang.display({:crawler_test_kernel_child_down, Map.get(children, pid), pid, reason})
    end
  end)
end)

# Async tests start while the other test files still compile, which keeps the
# code server busy. A test that loads the modules it calls would queue behind
# that work, for seconds on a loaded machine, and its waits would expire.
for {app, _description, _version} <- Application.loaded_applications() do
  :code.ensure_modules_loaded(Application.spec(app, :modules) || [])
end

# An assert_receive without a timeout waits this long; a loaded runner can take
# seconds to schedule the sender. refute_receive keeps its short default.
#
# Async crawl tests share one Store and its 64 MiB budget; cap parallel cases at
# 12 (or 2x schedulers on smaller hosts) so pure async modules run concurrently
# without excessive Store contention or scheduler starvation.
ExUnit.start(
  capture_log: true,
  assert_receive_timeout: 5_000,
  max_cases: min(System.schedulers_online() * 2, 12)
)

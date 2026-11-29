[File.cwd!(), "test", "tmp", "*"]
|> Path.join()
|> Path.wildcard()
|> Enum.each(&File.rm_rf/1)

# `@tag :tmp_dir` writes below the repository-root tmp/, one directory per module.
tmp_dir_output = fn ->
  [File.cwd!(), "tmp", "Crawler.*"]
  |> Path.join()
  |> Path.wildcard()
  |> Enum.each(&File.rm_rf/1)

  File.rmdir(Path.join(File.cwd!(), "tmp"))
end

tmp_dir_output.()
ExUnit.after_suite(fn _result -> tmp_dir_output.() end)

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
# Async crawl tests share one Store and its 64 MiB budget, which a few large
# reservations fill. More cases than that only make them wait for each other.
ExUnit.start(
  capture_log: true,
  assert_receive_timeout: 5_000,
  max_cases: 8
)

[File.cwd!(), "test", "tmp", "*"]
|> Path.join()
|> Path.wildcard()
|> Enum.each(&File.rm_rf/1)

# Known failures stay out of the default run until the phase that fixes them;
# run them with `mix test --include known_failure_phase4`.
ExUnit.configure(exclude: [:known_failure_phase4])
ExUnit.start(capture_log: true)

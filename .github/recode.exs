# Runs `mix recode --dry` over every configured input, a few files at a time.
#
# A dry run that corrects a file reports success, so what it prints is read too.
# Without autocorrection, `SinglePipe` reports pipes that it allows.
#
# Recode's format pass copies the whole project into one task per file, so one
# run over all files takes time that grows with their square. Its checks read
# one file at a time, so the result does not depend on the grouping.
#
#     mix run --no-start .github/recode.exs

{config, _bindings} = Code.eval_file(".recode.exs")

files =
  config
  |> Keyword.fetch!(:inputs)
  |> Enum.flat_map(fn input -> input |> GlobEx.compile!(match_dot: true) |> GlobEx.ls() end)
  |> Enum.uniq()

if files == [], do: Mix.raise("Recode has no inputs")

# Recode reads each argument as a glob, so a path that does not match itself
# would be skipped.
for file <- files, GlobEx.ls(GlobEx.compile!(file, match_dot: true)) != [file] do
  Mix.raise("Recode cannot read #{file} by its path")
end

passes? = fn chunk ->
  leader = Process.group_leader()
  {:ok, device} = StringIO.open("")
  Process.group_leader(self(), device)

  finished? =
    try do
      Mix.Task.rerun("recode", ["--dry", "--force", "--no-color", "--no-manifest" | chunk])
    catch
      :exit, reason -> reason == :normal
    after
      Process.group_leader(self(), leader)
    end

  {:ok, {_input, output}} = StringIO.close(device)
  IO.write(output)
  finished? and output =~ "Files processed: " and not (output =~ ~r/^Updated \d+ file/m)
end

failed = files |> Enum.chunk_every(16) |> Enum.reject(passes?)

if failed != [], do: Mix.raise("Recode reported issues")

Mix.shell().info("Recode checked #{length(files)} files")

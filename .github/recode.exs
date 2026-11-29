# Runs `mix recode --dry` over every configured input, a few files at a time.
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

failed =
  files
  |> Enum.chunk_every(16)
  |> Enum.reject(fn chunk ->
    try do
      Mix.Task.rerun("recode", ["--dry", "--force", "--no-color", "--no-manifest" | chunk])
    catch
      :exit, reason -> reason == :normal
    end
  end)

if failed != [], do: Mix.raise("Recode reported issues")

Mix.shell().info("Recode checked #{length(files)} files")

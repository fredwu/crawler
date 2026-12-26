defmodule Crawler.SearchPattern do
  @moduledoc false

  # Each `:binary.compile_pattern/1` result adds an off-heap binary to the process
  # that builds it, and enough of them start a collection. A module attribute cannot
  # hold one, so the VM keeps one for each list of words. Use it for constant lists.
  def get(words) do
    key = {__MODULE__, words}

    case :persistent_term.get(key, nil) do
      nil ->
        pattern = :binary.compile_pattern(words)
        :persistent_term.put(key, pattern)
        pattern

      pattern ->
        pattern
    end
  end
end

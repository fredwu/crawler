defmodule Crawler.FrontierHelpers do
  @moduledoc false

  alias Crawler.Frontier.Core

  @doc "The page and control-document counts of one run."
  def frontier_counts(state, key),
    do: Map.take(Map.get(state.runs, key, Core.new_run()), [:completed, :reserved, :controls])
end

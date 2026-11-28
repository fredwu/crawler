defmodule Crawler.Analysis.JavascriptScalingTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis

  @url "https://example.test/app.js"
  @opts %{
    url: @url,
    referrer_url: @url,
    content_type: "text/javascript",
    javascript_goal: :module,
    assets: ["js"],
    max_total_bytes: 2_000_000_000
  }

  @moduletag :known_failure_phase4

  # Reductions of the calling process measure the work deterministically, so the
  # bound does not depend on machine load. A linear scan gives a ratio below 4,
  # and an n log n scan stays below 5; the quadratic scan gives about 14.
  test "JavaScript URL extraction work grows about linearly with the call count" do
    small = extraction_reductions(2_000)
    large = extraction_reductions(8_000)

    assert large < 6 * small,
           "8k calls used #{large} reductions, #{Float.round(large / small, 1)}x the 2k calls"
  end

  defp extraction_reductions(count) do
    source = Enum.map_join(1..count, "\n", &~s|import("./m#{&1}.js");|)
    assert {:ok, analysis} = Analysis.analyze(source, @opts)
    {:reductions, before} = Process.info(self(), :reductions)
    assert {:ok, refs} = Analysis.occurrences(analysis, @opts)
    {:reductions, after_scan} = Process.info(self(), :reductions)
    assert length(refs) == count
    after_scan - before
  end
end

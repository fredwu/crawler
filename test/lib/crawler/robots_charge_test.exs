defmodule Crawler.RobotsChargeTest do
  use ExUnit.Case, async: true

  import Crawler.MemoryChargeHelpers, only: [repeat: 2, traced: 1]

  alias Crawler.Execution
  alias Crawler.Options
  alias Crawler.Robots
  alias Crawler.Robots.Rules
  alias Crawler.Store

  @size 512_000

  setup do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{opts: Options.assign_defaults(%{scope: scope, url: "https://robots-charge.test/page"})}
  end

  for {name, head, unit} <- [
        {"very many short lines", "User-agent: *\n", "Allow:/\n"},
        {"blank lines", "User-agent: *\n", "\n"},
        {"one very long rule", "User-agent: *\nDisallow: /", "a"},
        {"one very long rule of encoded characters", "User-agent: *\nDisallow: /", "%e4"},
        {"one very long rule of wildcards", "User-agent: *\nDisallow: /", "*a"},
        {"one very long name", "User-agent: ", "a"},
        {"a very long name with the start of a URL", "User-agent: ", "a: ://"},
        {"very many groups", "", "User-agent: a~\nAllow: /\n"},
        {"very many names", "", "User-agent: a~\n"},
        {"very many sitemaps", "", "Sitemap: /~\n"}
      ] do
    test "a 500 KiB file with #{name} is accepted, and uses less than its charge", %{opts: opts} do
      body = body(unquote(head), unquote(unit), @size)
      assert byte_size(body) == @size
      assert parse(body, opts) == :ok

      {_rules, binaries, heap} =
        traced(fn -> body |> Rules.parse() |> Rules.compile(opts.user_agent) end)

      # A limit of what the parse used is below its charge.
      assert parse(body, %{opts | max_analysis_bytes: binaries + heap}) ==
               {:error, {:limit, :max_analysis_bytes}}
    end
  end

  test "a small file uses less than its charge", %{opts: opts} do
    for size <- [0, 100, 1_000, 5_000] do
      body = body("User-agent: *\n", "Allow:/\n", size)

      {_rules, binaries, heap} =
        traced(fn -> body |> Rules.parse() |> Rules.compile(opts.user_agent) end)

      assert parse(body, %{opts | max_analysis_bytes: binaries + heap}) ==
               {:error, {:limit, :max_analysis_bytes}}
    end
  end

  test "the rules of a file with very many lines are those of each line", %{opts: opts} do
    lines = Enum.map_join(1..30_000, &"Disallow: /p#{&1}$\n")
    rules = ("User-agent: *\n" <> lines) |> Rules.parse() |> Rules.compile(opts.user_agent)

    for path <- ["p1", "p17000", "p30000"] do
      refute Rules.allowed?(rules, "https://robots-charge.test/#{path}", opts.user_agent)
      assert Rules.allowed?(rules, "https://robots-charge.test/#{path}/a", opts.user_agent)
    end

    assert Rules.allowed?(rules, "https://robots-charge.test/p30001", opts.user_agent)
  end

  defp body(head, unit, size) do
    count = div(size, byte_size(unit)) + 1
    binary_part(head <> repeat(unit, count), 0, size)
  end

  defp parse(body, opts) do
    Execution.run(opts, fn owned ->
      with {:ok, _rules, _receipt} <- Robots.parse_result(body, owned), do: :ok
    end)
  end
end

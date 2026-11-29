defmodule Crawler.URLPlainTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis.Budget
  alias Crawler.URL
  alias Crawler.URL.Plain

  @names ["a", "b.js", "", ".", "..", "...", ".x", "a:b", "%2e", "%41", "é", "~u", "x;y=1", "@"]
  @tails ["", "", "", "?", "?x=1", "?a/../b:c", "#f", "?q#f", "?x'", "?é"]
  @bases [
    "https://example.test",
    "https://example.test/",
    "https://example.test/a/b/c.js?q/../r#f",
    "http://example.test:8080//a//b/",
    "https://example.test?x/y",
    "http://example.test:443/a/b",
    "https://a.b-c.example.test/%41/b",
    "https://example.test/a/../b/c"
  ]
  @hosts ["h.test", "H.test", "h", "1.2", "a.0x1", "h.", "a..b", "a_b.test", "é.test", "u@h.test"]
  @ports ["", "", ":1", ":80", ":443", ":0", ":080", ":65535", ":65536", ":"]

  # A leading space on the link is dropped, but is not plain. Full resolution
  # answers for the same link, with the reservation for one more byte.
  test "plain joins equal full resolution and its budget" do
    plain =
      for seed <- 1..5_000, reduce: 0 do
        plain ->
          :rand.seed(:exsss, seed * 1_000_003)
          {link, base} = {link(), Enum.random(@bases)}

          assert summary(URL.resolve_result(link, base, budget())) ==
                   summary(URL.resolve_result(" " <> link, base, budget()), 256),
                 inspect({link, base})

          if match?({:ok, _url, _size}, Plain.join(link, base)), do: plain + 1, else: plain
      end

    assert plain > 500
  end

  test "a join needs a canonical base and reference" do
    assert {:ok, "https://h.test/a/c", 15} = Plain.join("./c", "https://h.test/a/b")
    assert {:ok, "https://h.test/c?x", 14} = Plain.join("../../c?x#f", "https://h.test/a/b")

    for {link, base} <- [
          {"c", "https://127.1/a"},
          {"c", "https://H.test/a"},
          {"c", "https://h.test:443/a"},
          {"c", "https://h.test/./a"},
          {"c d", "https://h.test/a"},
          {"c/../d", "https://h.test/a"},
          {"..", "https://h.test/a"},
          {"//c", "https://h.test/a"},
          {"c", nil},
          {"", "https://h.test/a"}
        ] do
      assert Plain.join(link, base) == :error
    end
  end

  test "a join keeps the resolution reservation and the formatting reservation" do
    {:ok, _url, budget} = URL.resolve_result("c.js", "https://h.test/a", budget())

    for {limit, result} <- [{budget.peak, :ok}, {budget.peak - 1, :error}, {16_384, :error}] do
      assert elem(URL.resolve_result("c.js", "https://h.test/a", budget(limit)), 0) == result
    end
  end

  defp summary(result, excess \\ 0)

  defp summary({:ok, url, budget}, excess),
    do: {url, budget.retained, budget.scratch, budget.peak - excess, budget.counts}

  defp summary({:skip, budget}, excess), do: {:skip, budget.retained, budget.peak - excess}

  defp link do
    path = Enum.map_join(1..Enum.random(1..4), "/", fn _ -> Enum.random(@names) end)
    prefix = Enum.random(["", "", "./", "../", "../../", "/", "//", "/./", ".//"])

    case Enum.random(1..5) do
      1 ->
        Enum.random(["http", "https", "HTTPS"]) <>
          "://" <>
          Enum.random(@hosts) <>
          Enum.random(@ports) <> Enum.random(["", "/", "/" <> path]) <> Enum.random(@tails)

      _relative ->
        prefix <> path <> Enum.random(@tails)
    end
  end

  defp budget(limit \\ 100_000_000) do
    Budget.new(%{
      max_total_bytes: limit,
      max_facts: 10,
      max_regions: 10,
      max_occurrences: 10,
      max_edits: 10
    })
  end
end

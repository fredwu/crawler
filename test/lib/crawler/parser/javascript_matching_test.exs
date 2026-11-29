defmodule Crawler.Parser.JavascriptMatchingTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.JsParser.CallSites
  alias Crawler.Parser.JsParser.Specifiers
  alias Crawler.Parser.JsParser.StringSpans

  # The byte matchers implement these patterns without a regex pass per form.
  # The patterns stay here as the reference for the generated texts below.
  @gap "(?:[\\t\\n\\r\\f\\x0B ]|\\xC2\\xA0|\\xE1\\x9A\\x80|\\xE2\\x80[\\x80-\\x8A\\xA8\\xA9\\xAF]|\\xE2\\x81\\x9F|\\xE3\\x80\\x80|\\xEF\\xBB\\xBF)"
  @name "[A-Za-z_$][A-Za-z0-9_$]*"
  @sites [
    worker: "(?<![\\w$.])new#{@gap}+(?:SharedWorker|Worker)#{@gap}*(\\()",
    url: "(?<![\\w$.])new#{@gap}+URL#{@gap}*(\\()",
    import: "(?<![\\w$.])import#{@gap}*(\\()",
    scripts: "(?<![\\w$.])importScripts#{@gap}*(\\()",
    register:
      "(?<![\\w$.])(?:window#{@gap}*\\.#{@gap}*)?navigator#{@gap}*\\.#{@gap}*serviceWorker#{@gap}*\\.#{@gap}*register#{@gap}*(\\()",
    worklet:
      "(?<![\\w$])(?:(?:#{@name}#{@gap}*\\.#{@gap}*)?CSS#{@gap}*\\.#{@gap}*paintWorklet|(?:#{@name}#{@gap}*\\.#{@gap}*)+audioWorklet)#{@gap}*\\.#{@gap}*addModule#{@gap}*(\\()"
  ]
  @specifiers [
    static: ~r/(?:^|[\n\r;}])\s*(?:import|export)\b[^;]*?\bfrom\s*(["'`])([^"'`]+)\1/,
    static: ~r/(?:^|[\n\r;}])\s*import\s*(["'`])([^"'`]+)\1/,
    dynamic: ~r/\bimport\s*\(\s*(["'`])([^"'`]+)\1\s*[,)]/
  ]

  @words ~w(new Worker SharedWorker URL import importScripts navigator serviceWorker register
    window CSS paintWorklet audioWorklet addModule export from a x9 $ _ 9)
  @marks [
    ".",
    ".",
    ".",
    "(",
    "(",
    ")",
    ",",
    ";",
    "}",
    "\"",
    "'",
    "`",
    "\"  \"",
    "'  '",
    "`    `"
  ]
  @gaps [
    "",
    "",
    " ",
    " ",
    "\n",
    "\r",
    "\t",
    "\v",
    "\f",
    " ",
    " ",
    " ",
    " ",
    " ",
    "　",
    "﻿"
  ]
  @bytes [
    <<0xA0>>,
    <<0x85>>,
    <<0xAA>>,
    <<0xB5>>,
    <<0xC2>>,
    <<0xD7>>,
    <<0xE2, 0x80>>,
    <<0xF7>>,
    "é"
  ]
  @lines [
    "new Worker(",
    "new　SharedWorker (",
    "new URL(",
    "import (",
    "importScripts(",
    "navigator.serviceWorker.register(",
    "window . navigator\n.serviceWorker. register (",
    "CSS.paintWorklet.addModule(",
    "a.CSS . paintWorklet.addModule(",
    "a.b . audioWorklet.addModule(",
    "audioWorklet.audioWorklet.addModule(",
    "import ' '",
    "import a from ' '",
    "export * from\"   \"",
    "import(' ')",
    "import(' ',",
    "import(' ';",
    "import('')",
    "import ''",
    "newWorker(",
    "newURL(",
    "import ` ${\nimport ` `"
  ]

  test "call sites equal their patterns in generated texts" do
    found =
      for text <- texts(1), reduce: 0 do
        found ->
          sites = sites(text)
          assert Enum.sort(sites) == text |> expected_sites() |> Enum.sort(), inspect(text)
          found + length(sites)
      end

    assert found > 1_000
  end

  test "specifiers equal their patterns in generated texts" do
    found =
      for text <- texts(2), reduce: 0 do
        found ->
          specifiers = specifiers(text)
          assert specifiers == expected_specifiers(text), inspect(text)
          found + length(specifiers)
      end

    assert found > 500
  end

  test "a form does not match inside its own last match" do
    for text <- ["import ` ${\nimport ` `", "\nimport a from ` ${\nexport b from ` `"] do
      assert [{:static, _at, _length}] = specifiers(text)
      assert specifiers(text) == expected_specifiers(text)
    end
  end

  test "string spans answer membership and containment at their bounds" do
    spans = StringSpans.new([{1, 1}, {4, 6}, {9, 12}])

    for at <- 0..13 do
      assert StringSpans.inside?(spans, at) == (at in 4..5 or at in 9..11)

      for stop <- 0..13,
          do:
            assert(
              StringSpans.member?(spans, at, stop) == {at, stop} in [{1, 1}, {4, 6}, {9, 12}]
            )
    end

    refute StringSpans.inside?(StringSpans.new([]), 0)
  end

  defp expected_sites(text) do
    for {kind, pattern} <- @sites,
        [{start, _length}, {paren, 1}] <- matches(Regex.compile!(pattern), text),
        do: {kind, start, paren}
  end

  defp expected_specifiers(text) do
    for {kind, regex} <- @specifiers, [_whole, _quote, {at, length}] <- matches(regex, text) do
      {kind, at, length}
    end
  end

  defp matches(regex, text), do: Regex.scan(regex, text, return: :index)

  defp texts(salt) do
    for seed <- 1..3_000 do
      :rand.seed(:exsss, seed * 1_000_003 + salt)
      Enum.map_join(1..Enum.random(1..12), fn _ -> piece() end)
    end
  end

  defp piece do
    case Enum.random(1..8) do
      n when n in 1..3 -> Enum.random(@gaps) <> Enum.random(@words) <> Enum.random(@gaps)
      n when n in 4..5 -> Enum.random(@marks) <> Enum.random(@gaps)
      6 -> Enum.random(@bytes)
      n when n in 7..8 -> Enum.random(["", "\n", ";", "x", "$", "."]) <> Enum.random(@lines)
    end
  end

  defp sites(text), do: text |> CallSites.reduce([], &[&1 | &2]) |> Enum.reverse()

  defp specifiers(text) do
    {:ok, specifiers, _budget, _held} = Specifiers.find_result(text, Budget.unlimited())
    specifiers
  end
end

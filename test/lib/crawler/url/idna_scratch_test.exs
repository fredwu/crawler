defmodule Crawler.URL.IDNAScratchTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis.Budget
  alias Crawler.URL.Host

  # Codepoints with the largest mappings, and labels that each processing step
  # treats in its own way.
  @labels [
    fdfa: [0xFDFA],
    fdfb: [0xFDFB],
    square: [0x3300],
    telephone: [0x33FE],
    parenthesized: [0x321D],
    ligature: [0xFB03],
    han: [0x4E2D],
    compatibility: [0x2F800],
    emoji: [0x1F600],
    latin: [0xE9],
    decomposed: [0x65, 0x301],
    marks: [0x65, 0x301, 0x302, 0x327],
    hangul: [0xAC00],
    jamo: [0x1100, 0x1161, 0x11A8],
    arabic: [0x627, 0x628],
    hebrew: [0x5D0],
    joiner: [0x915, 0x94D, 0x200D],
    ignored: [0xAD, 0xE9],
    mixed: [0x61, 0xE9]
  ]

  # A module that the measured process would load is not part of the processing.
  setup_all do
    for {_name, label} <- @labels,
        do: Host.domain_result(host(label, ".", 2), Budget.unlimited())

    :ok
  end

  for {name, label} <- @labels, separator <- ["none", ".", "。"] do
    test "the reserve covers #{name} labels with separator #{separator}", _c do
      label = unquote(label)
      separator = unquote(separator)

      for count <- [1, 2, 7, 64, 400, 2_000], count * length(label) <= 2_000 do
        host = host(label, separator, count)
        assert fits?(host), "#{byte_size(host)} bytes"
      end
    end
  end

  test "no codepoint maps to more than six codepoints for each of its bytes" do
    codepoints = Enum.concat(0x80..0xD7FF, 0xE000..0x10FFFF)

    largest =
      Enum.reduce(codepoints, 0, fn codepoint, largest ->
        case Unicode.IDNA.Mapping.lookup(codepoint) do
          {:mapped, target} ->
            mapped = target |> List.to_string() |> :unicode.characters_to_nfc_list()
            max(largest, max(length(target), length(mapped)) / byte_size(<<codepoint::utf8>>))

          _ ->
            largest
        end
      end)

    assert largest == 6.0
  end

  test "a budget of the reserve is enough for a host, and one byte less is not" do
    host = String.duplicate("中", 80) <> ".test"
    scratch = Host.idna_scratch(byte_size(host))
    assert scratch < 1_000_000

    assert {:ok, "xn--" <> _, left} = Host.domain_result(host, budget(scratch))
    assert Budget.snapshot(left).peak == scratch
    assert Budget.snapshot(left).scratch == 0
    assert {:error, {:limit, _}} = Host.domain_result(host, budget(scratch - 1))
  end

  test "a long internationalized host fits the default analysis budget" do
    host = Enum.map_join(1..60, ".", fn _ -> String.duplicate("中", 20) end)
    assert {:ok, _host, _budget} = Host.domain_result(host, budget(20_000_000))
  end

  defp host(label, "none", count), do: label |> List.duplicate(count) |> List.to_string()

  defp host(label, separator, count),
    do: Enum.map_join(1..count, separator, fn _ -> List.to_string(label) end)

  # The processing runs on a heap that is ended when its two generations take
  # more than the reserve.
  defp fits?(host) do
    reserve = Host.idna_scratch(byte_size(host))

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          Host.domain_result(host, Budget.unlimited())
          exit(:processed)
        end,
        [
          :monitor,
          fullsweep_after: 0,
          max_heap_size: %{size: div(reserve, 8), kill: true, error_logger: false}
        ]
      )

    receive do
      {:DOWN, ^monitor, :process, ^pid, reason} -> reason == :processed
    end
  end

  defp budget(limit),
    do:
      Budget.new(%{
        max_total_bytes: limit,
        max_facts: 1,
        max_regions: 1,
        max_occurrences: 1,
        max_edits: 1
      })
end

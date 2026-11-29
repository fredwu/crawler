defmodule Crawler.ImportMap.JSONBudgetTest do
  use ExUnit.Case, async: false

  import Crawler.ParseHelpers

  alias Crawler.Analysis.Budget
  alias Crawler.ImportMap.JSON

  test "the shared fact quota covers array roots and every child" do
    source = "[" <> Enum.map_join(1..128, ",", fn _ -> "0" end) <> "]"

    assert {:error, {:limit, :lexical_facts}, %Budget{}} =
             JSON.decode_located_result(source, budget(max_facts: 2))
  end

  test "fields and string segments consume facts even when duplicate keys collapse" do
    for source <- [~S({"a":0,"a":1}), ~S("a\nb\tc")] do
      assert {:error, {:limit, :lexical_facts}, %Budget{}} =
               JSON.decode_located_result(source, budget(max_facts: 3))
    end
  end

  test "fact exhaustion stops before the remaining malformed string is read" do
    assert {:error, {:limit, :lexical_facts}, %Budget{}} =
             JSON.decode_located_result(~S([0,"unterminated), budget(max_facts: 2))
  end

  test "members that nothing reads are not charged" do
    assert {:ok, tree, plain} = JSON.decode_located_result("{}", budget(), :read)

    for source <- [
          ~S({"skip":0,"other":{"start_url":["x"]}}),
          ~S({"s\u006bip":"a\u0062c"}),
          "{" <> Enum.map_join(1..100, ",", &~s("key#{&1}":[#{&1}])) <> "}"
        ] do
      assert {:ok, ^tree, read} = JSON.decode_located_result(source, budget(), :read)
      assert read.retained == plain.retained
      assert read.scratch == plain.scratch
      assert read.counts.facts > plain.counts.facts
    end
  end

  test "the key of a member that nothing reads is dropped before its value is read" do
    key = "\\u0061" <> String.duplicate("x", 80_000)
    source = ~s({"#{key}":[#{Enum.map_join(1..20_000, ",", &"[#{&1}]")}]})
    budget = budget(max_total_bytes: 100_000_000, max_facts: 1_000_000)

    read = fn ->
      receive do: (:go -> :ok)
      assert {:ok, {:object, []}, _budget} = JSON.decode_located_result(source, budget, :read)
    end

    pid = :erlang.spawn_opt(read, [:link, fullsweep_after: 0])
    monitor = Process.monitor(pid)
    :erlang.trace(pid, true, [:garbage_collection])
    send(pid, :go)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
    delivered = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^delivered}

    # Most collections are of the value.
    live = pid |> live([]) |> Enum.sort()
    assert Enum.at(live, div(length(live), 2)) < byte_size(source) + 50_000
  end

  # The bytes of the binaries that are alive after each collection.
  defp live(pid, all) do
    receive do
      {:trace, ^pid, :gc_major_end, info} ->
        live(pid, [8 * (info[:bin_vheap_size] + info[:bin_old_vheap_size]) | all])

      {:trace, ^pid, _event, _info} ->
        live(pid, all)
    after
      0 -> all
    end
  end

  test "a returned budget remains shared across subsequent reads" do
    assert {:ok, 0, residual} = JSON.decode_located_result("0", budget(max_facts: 1))

    assert {:error, {:limit, :lexical_facts}, %Budget{}} =
             JSON.decode_located_result("0", residual)
  end

  test "strings and collection scratch stop at the byte allowance" do
    budget = budget(max_total_bytes: 4096)

    for {small, large} <- [
          {~S("\u0061"), "\"" <> String.duplicate(~S(\u0061), 1024) <> "\""},
          {"[]", "[" <> Enum.map_join(1..128, ",", fn _ -> "0" end) <> "]"},
          {"{}", "{" <> Enum.map_join(1..128, ",", fn i -> "\"k#{i}\":0" end) <> "}"}
        ] do
      assert {:ok, _decoded, %Budget{}} = JSON.decode_located_result(small, budget)

      assert {:error, {:limit, :analysis_bytes}, %Budget{}} =
               JSON.decode_located_result(large, budget)
    end
  end

  test "bounded success retains the exact located AST and standalone shapes" do
    source = "\uFEFF " <> ~S({"a":"old","b":false,"\u0061":["é","\u0061"]})
    assert {:ok, located} = json_decode_located_result(source)
    assert {:ok, ^located, _residual} = JSON.decode_located_result(source, budget())
    assert json_decode_located(source) == {:ok, located}
    assert json_decode(source) == {:ok, {:object, [{"a", ["é", "a"]}, {"b", false}]}}
    assert {:object, [{"a", [{:str, "é", 35, 4}, {:str, "a", 40, 8}]}, {"b", false}]} = located
  end

  test "native limits keep their reasons with a sufficient shared allowance" do
    fixtures = [
      max_depth: String.duplicate("[", 129) <> "?",
      max_string_bytes: "\"" <> String.duplicate("x", 1_048_577) <> "\"",
      max_tokens: "[" <> Enum.map_join(1..100_000, ",", fn _ -> "0" end) <> "]",
      max_number_bytes: String.duplicate("9", 1025),
      max_input_bytes: String.duplicate(" ", 10_485_761)
    ]

    for {key, source} <- fixtures do
      assert {:ok, initial} = Budget.charge(budget(), 4096, facts: 2)
      assert {:ok, initial} = Budget.reserve(initial, 700)
      assert {:error, {:limit, ^key}, residual} = JSON.decode_located_result(source, initial)
      assert residual.retained == initial.retained
      assert residual.scratch == initial.scratch
      assert residual.peak >= initial.peak
      assert residual.counts.facts >= initial.counts.facts
    end
  end

  test "bounded grammar failures remain distinct" do
    for source <- [nil, "{", "[1,]", ~S("\q"), ~S("\uD800"), "01", "1e"] do
      assert {:error, :invalid_json, %Budget{}} = JSON.decode_located_result(source, budget())
    end
  end

  test "completed containers preserve parent scratch and expose string overlap" do
    initial = budget()
    assert {:ok, initial} = Budget.reserve(initial, 700)
    source = ~S({"key":["raw\nescaped",123]})
    assert {:ok, _located, residual} = JSON.decode_located_result(source, initial)
    assert residual.scratch == 700
    assert residual.retained > initial.retained + byte_size(source)
    assert residual.peak > residual.retained + residual.scratch
    assert residual.counts.facts == 9
  end

  test "numeric temporary storage uses the same allowance before conversion" do
    assert {:error, {:limit, :analysis_bytes}, %Budget{}} =
             JSON.decode_located_result(
               String.duplicate("9", 1024),
               budget(max_total_bytes: 1024)
             )

    assert {:ok, :non_finite, residual} = JSON.decode_located_result("1e309", budget())
    assert residual.scratch == 0
    assert residual.peak > residual.retained
  end

  test "every grammar failure returns the latest ledger after local values cease to be live" do
    assert {:ok, initial} = Budget.charge(budget(), 4096, facts: 2)
    assert {:ok, initial} = Budget.reserve(initial, 700)

    fixtures = [
      nil,
      "",
      "?",
      "{",
      ~S({"key"),
      ~S({"key" 0}),
      ~S({"key":0 ?}),
      "[0 ?]",
      "[0,]",
      ~S("\q"),
      ~S("\uD800"),
      ~S("\uDC00"),
      ~S("\uZZZZ"),
      ~S("\uD800\uZZZZ"),
      ~S("\uD800\u0041"),
      "\"unterminated",
      "\"a\n",
      "\"a" <> <<255>>,
      "01",
      "1e",
      ~S({"key":[true,false]} trailing),
      ~S("raw\nescaped\t\q")
    ]

    for source <- fixtures do
      assert {:error, :invalid_json, residual} = JSON.decode_located_result(source, initial)
      assert residual.retained == initial.retained
      assert residual.scratch == initial.scratch
      assert residual.caps == initial.caps
      assert residual.limit == initial.limit
      assert residual.peak >= initial.peak
      assert residual.counts.facts >= initial.counts.facts
      if is_binary(source), do: assert(residual.counts.facts > initial.counts.facts)
      assert json_decode_located_result(source) == {:error, :invalid_json}
      assert json_decode_located(source) == :error
      assert json_decode(source) == :error
    end
  end

  test "recovered syntax errors accumulate facts and retain prior peaks across reads" do
    assert {:ok, initial} = Budget.charge(budget(max_facts: 9), 4096, facts: 1)
    assert {:ok, initial} = Budget.reserve(initial, 700)
    assert {:error, :invalid_json, first} = JSON.decode_located_result("[0,0,]", initial)
    assert first.counts.facts == 5
    assert {:error, :invalid_json, second} = JSON.decode_located_result("[0,0,]", first)
    assert second.counts.facts == 9
    assert {:error, {:limit, :lexical_facts}, exhausted} = JSON.decode_located_result("?", second)
    assert exhausted.counts == second.counts
    assert exhausted.peak >= second.peak
    assert exhausted.retained == initial.retained
    assert exhausted.scratch == initial.scratch

    source = "[\"" <> String.duplicate("\\\\", 5_000) <> "\",]"
    assert {:error, :invalid_json, high} = JSON.decode_located_result(source, budget())
    assert high.retained == 0
    assert high.scratch == 0
    assert high.peak > 10_000
    assert {:ok, false, resumed} = JSON.decode_located_result("false", high)
    assert resumed.peak == high.peak
    assert resumed.counts.facts == high.counts.facts + 1
  end

  test "terminal failures clean local allocations without changing first-error priority" do
    assert {:ok, initial} = Budget.charge(budget(max_facts: 4), 4096, facts: 2)
    assert {:ok, initial} = Budget.reserve(initial, 700)

    assert {:error, {:limit, :lexical_facts}, residual} =
             JSON.decode_located_result(~S([0,"unterminated), initial)

    assert residual.counts.facts == 4
    assert residual.retained == initial.retained
    assert residual.scratch == initial.scratch
    assert residual.peak > initial.peak

    assert {:error, :invalid_json, syntax} =
             JSON.decode_located_result("?" <> String.duplicate("x", 100), initial)

    assert syntax.counts.facts == 3

    assert {:error, {:limit, :max_input_bytes}, unchanged} =
             JSON.decode_located_result(String.duplicate(" ", 10_485_761), residual)

    assert unchanged == residual
  end

  defp budget(opts \\ []) do
    limits = [
      max_total_bytes: 100_000_000,
      max_facts: 1_000_000,
      max_regions: 1000,
      max_occurrences: 1000,
      max_edits: 1000
    ]

    Budget.new(Map.new(Keyword.merge(limits, opts)))
  end
end

defmodule Crawler.ImportMap.JSONBudgetStopTest do
  use ExUnit.Case, async: false

  alias Crawler.Analysis.Budget
  alias Crawler.ImportMap.JSON

  test "the parser constructs no next value after the aggregate fact cap" do
    call = {JSON, :parse_value, 6}
    :erlang.trace_pattern(call, true, [:local, :call_count])

    try do
      budget =
        Budget.new(%{
          max_total_bytes: 100_000,
          max_facts: 2,
          max_regions: 1,
          max_occurrences: 1,
          max_edits: 1
        })

      source = "[0," <> String.duplicate("\"x\",", 128) <> "?]"

      assert {:error, {:limit, :lexical_facts}, %Budget{}} =
               JSON.decode_located_result(source, budget)

      assert {:call_count, 2} = :erlang.trace_info(call, :call_count)
    after
      :erlang.trace_pattern(call, false, [:local, :call_count])
    end
  end

  test "the scopes are indexed only after their index is reserved" do
    scope = fn i -> {"https://example.test/#{i}/", %{"x" => "https://example.test/x"}} end
    old = %{imports: %{}, scopes: Enum.map(1..1_000, scope)}
    new = %{imports: %{}, scopes: [scope.(1)]}
    parent = self()

    run = fn bytes ->
      pid =
        spawn_link(fn ->
          receive do: (:go -> send(parent, {:merged, merge(new, old, bytes)}))
        end)

      :erlang.trace(pid, true, [:call])
      send(pid, :go)
      assert_receive {:merged, result}
      result
    end

    :erlang.trace_pattern({Map, :new, 2}, true, [])

    try do
      assert {:error, {:limit, :analysis_bytes}} = run.(100_000)
      refute_received {:trace, _pid, :call, _mfa}
      assert {:ok, _map, %Budget{scratch: 0}} = run.(10_000_000)
      assert_receive {:trace, _pid, :call, {Map, :new, _arguments}}
    after
      :erlang.trace_pattern({Map, :new, 2}, false, [])
    end
  end

  defp merge(new, old, bytes) do
    limits = %{max_facts: 1, max_regions: 1, max_occurrences: 1, max_edits: 1}
    Crawler.ImportMap.merge_result(new, old, Budget.new(Map.put(limits, :max_total_bytes, bytes)))
  end

  test "a string with escapes is not decoded before its bytes are reserved" do
    call = {JSON, :unescape, 2}
    :erlang.trace_pattern(call, true, [:local, :call_count])

    try do
      budget =
        Budget.new(%{
          max_total_bytes: 16_384,
          max_facts: 10_000,
          max_regions: 1,
          max_occurrences: 1,
          max_edits: 1
        })

      source = "\"" <> String.duplicate("a", 8192) <> "\\n\""

      assert {:error, {:limit, :analysis_bytes}, %Budget{}} =
               JSON.decode_located_result(source, budget)

      assert {:call_count, 0} = :erlang.trace_info(call, :call_count)
    after
      :erlang.trace_pattern(call, false, [:local, :call_count])
    end
  end
end

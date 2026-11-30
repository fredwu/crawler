defmodule Crawler.Frontier.CopiesTest do
  use ExUnit.Case, async: true

  alias Crawler.Frontier.Copies
  alias Crawler.Job.Options

  def held do
    %{
      list: ["one", {"two", 2}],
      map: Map.new(1..20, &{&1, "value #{&1}"}),
      large: Map.new(1..60, &{&1, "value #{&1}"}),
      tuple: {:ok, "text", {1.5, 1_180_591_620_717_411_303_424}, self()},
      uri: URI.parse("https://copies.test/held?query"),
      function: &__MODULE__.held/0
    }
  end

  terms = [
    {"an equal term", quote(do: & &1)},
    {"a changed map value", quote(do: &put_in(&1.map[3], "changed"))},
    {"a removed key", quote(do: &%{&1 | map: Map.delete(&1.map, 3)})},
    {"an added key", quote(do: &put_in(&1.map[:new], "added"))},
    {"a changed large map", quote(do: &put_in(&1.large[3], "changed"))},
    {"a changed struct", quote(do: &%{&1 | uri: %{&1.uri | path: "/own"}})},
    {"a changed tuple", quote(do: &%{&1 | tuple: put_elem(&1.tuple, 1, "changed")})},
    {"another tuple size", quote(do: &%{&1 | tuple: {:ok, "text"}})},
    {"another type", quote(do: &%{&1 | tuple: &1.map, map: nil})},
    {"a longer list", quote(do: &%{&1 | list: ["zero" | &1.list]})},
    {"another number type", quote(do: &%{&1 | tuple: put_elem(&1.tuple, 2, {1, 2.0})})},
    {"a repeated part",
     quote(do: &%{&1 | tuple: put_elem(&1.tuple, 1, "again"), list: ["again"]})}
  ]

  for {name, change} <- terms do
    test "shares with #{name}" do
      held = copy(held())
      term = copy(unquote(change).(held()))
      assert {shared, bytes, _seen} = Copies.share(term, held, %{})
      assert shared === term
      own = size({held, shared}) - size(held) - 24
      assert bytes >= own
      if term === held(), do: assert(bytes == 0 and :erts_debug.same(shared, held))
    end

    test "keeps the options of #{name}" do
      held = copy(held())
      term = copy(unquote(change).(held()))
      assert {opts, bytes, _seen} = Copies.share_options(term, held, %{})
      assert Options.all(opts) === term
      assert bytes >= options_size(opts, held)
    end
  end

  test "removes and adds options" do
    held = held()
    term = held |> Map.delete(:list) |> Map.delete(:map) |> Map.merge(%{new: 1, other: "two"})
    assert {opts, bytes, _seen} = Copies.share_options(copy(term), held, %{})
    assert Options.all(opts) === term
    assert bytes >= options_size(opts, held)
  end

  test "keeps a part that the job already has only once" do
    part = {"a", "b", "c"}
    assert {^part, first, seen} = Copies.share(copy(part), nil, %{})
    assert first > 0
    assert {^part, 0, _seen} = Copies.share(copy(part), {"a", "b", "d"}, seen)
  end

  test "a part of a larger binary is charged with all of it" do
    large = String.duplicate("x", 100_000)
    part = binary_part(large, 10, 100)
    assert {_part, bytes, _seen} = Copies.share(%{url: part}, %{url: "held"}, %{})
    assert bytes >= 100_000
  end

  test "an equal part of a larger binary gives way to that of the copy" do
    large = String.duplicate("x", 100_000)
    held = :binary.copy(binary_part(large, 10, 100))
    term = %{url: binary_part(large, 10, 100), depth: 1}
    assert {shared, bytes, _seen} = Copies.share(term, %{url: held, depth: 2}, %{})
    assert bytes < 1_024
    assert :binary.referenced_byte_size(shared.url) == 100
  end

  test "counts the jobs of a copy" do
    term = Map.new(1..20, &{&1, "value #{&1}"})
    place = &Copies.place(&1, copy(term), 2_000, %{}, fn a, b, c -> Copies.share(a, b, c) end)

    assert {id, _term, 0, 2_000, _seen, copies} = place.(Copies.new())
    assert {copies, 2_000} = Copies.join(copies, id)
    assert {^id, _term, 0, 0, _seen, copies} = place.(copies)
    assert {copies, 0} = Copies.join(copies, id)
    assert {copies, 0} = Copies.leave(copies, id)
    assert Copies.drop_unused(copies) == copies
    assert {copies, 2_000} = Copies.leave(copies, id)
    assert Copies.drop_unused(copies) == []
  end

  test "terms that have little in common get a bounded number of copies" do
    copies =
      Enum.reduce(1..50, Copies.new(), fn n, copies ->
        term = Map.new(1..20, &{&1, "value #{n} #{&1}"})
        elem(Copies.place(copies, term, 1_100, %{}, &Copies.share/3), 5)
      end)

    assert length(copies) == 8
  end

  # All the structs share their keys.
  defp options_size(opts, held) do
    other = Options.new(held, %{}, [])
    size({held, other, opts}) - size({held, other, nil})
  end

  defp size(term), do: 8 * :erts_debug.size(term)

  defp copy(term) do
    send(self(), {:copied, term})
    assert_receive {:copied, copied}
    copied
  end
end

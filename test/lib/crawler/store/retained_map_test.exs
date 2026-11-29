defmodule Crawler.Store.RetainedMapTest do
  use ExUnit.Case, async: true

  alias Crawler.Store.Retained

  @word :erlang.system_info(:wordsize)

  # Integers, atoms, and tuples spread differently over the tree of a large map.
  for {name, key} <- [
        integer: quote(do: &(&1 * 7_919)),
        offset: quote(do: &(42_000 + &1)),
        sparse: quote(do: &(&1 * &1 * 65_537))
      ] do
    test "the charge of a map covers its heap, from flat to large (#{name})" do
      key = unquote(key)

      for size <- Enum.concat([1..140, [255, 256, 1_000, 4_096, 20_000]]) do
        map = Map.new(1..size, &{rem(key.(&1), 100_000_000) + &1 / 1 * 0, &1})
        map = Map.new(map, fn {key, value} -> {trunc(key), value} end)
        heap = :erts_debug.flat_size(map) * @word

        assert {:ok, bytes} = Retained.bytes(map, 100_000_000)
        assert bytes >= heap, "#{map_size(map)} entries take #{heap}, charged #{bytes}"
        assert {:ok, copy} = Retained.copy_bytes(map, 100_000_000)
        assert copy >= heap
      end
    end
  end

  test "the charge covers maps whose keys are references and binaries" do
    for size <- [33, 64, 100, 1_000], key <- [fn _ -> make_ref() end, &"key-#{&1}"] do
      map = Map.new(1..size, &{key.(&1), &1})
      assert {:ok, bytes} = Retained.bytes(map, 100_000_000)
      assert bytes >= :erts_debug.flat_size(map) * @word
    end
  end
end

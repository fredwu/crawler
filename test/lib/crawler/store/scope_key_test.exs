defmodule Crawler.Store.ScopeKeyTest do
  # Sync because the scopes are fixed values that any test could use.
  use ExUnit.Case, async: false

  alias Crawler.Store
  alias Crawler.Store.DB
  alias Crawler.StoreInspection

  @scopes Module.concat(DB, Scopes)

  # Read at run time, so that the compiler does not fold the two zeros.
  defp zero(text), do: text |> String.to_charlist() |> :erlang.list_to_float()

  defp wrap(term), do: [term, [term], {:a, term}, %{k: [term]}, %{term => 1}, [:x | term]]

  defp closure(value), do: fn -> value end

  defp close(scope), do: on_exit(fn -> Store.dispose_scope(scope) end)

  test "the table tells scopes apart as the Store's maps do" do
    negative = wrap(zero("-0.0")) ++ [closure(zero("-0.0"))]
    positive = wrap(zero("0.0")) ++ [closure(zero("0.0"))]

    for {left, right} <- Enum.zip(negative, positive) do
      Enum.each([left, right], &close/1)
      url = "https://zero.test/#{System.unique_integer([:positive])}"
      same? = map_size(%{left => 1, right => 1}) == 1

      assert {:ok, _} = Store.add({url, left})
      assert not is_nil(Store.find({url, right})) == same?
      assert StoreInspection.pages(right) == if(same?, do: StoreInspection.pages(left), else: [])

      assert match?({:ok, _}, Store.add({url, right})) == not same?
      Store.drop_scope(left)
      assert is_nil(Store.find({url, left}))
      assert is_nil(Store.find({url, right})) == same?
      Store.drop_scope(right)
    end
  end

  test "terms that only compare equal, and match variables, stay apart" do
    scopes =
      [1, 1.0, :_, :"$1", "1", ~c"1", nil, {}, %{}] ++
        [[1], [1.0], {1}, {1.0}, %{1 => 1}, %{1.0 => 1}, {:_}, {:"$1"}, {:_, :_}]

    url = "https://apart.test/#{System.unique_integer([:positive])}"
    Enum.each(scopes, &close/1)
    for scope <- scopes, do: assert({:ok, _} = Store.add({url, scope}))

    Enum.reduce(scopes, scopes, fn scope, [scope | rest] ->
      Store.drop_scope(scope)
      refute Store.find({url, scope})

      for kept <- rest,
          do: assert(Enum.count(StoreInspection.pages(kept), &match?({^url, _}, &1)) == 1)

      rest
    end)
  end

  test "a scope without pages leaves nothing in the tables" do
    for end_scope <- [&Store.drop_scope(elem(&1, 1)), &Store.delete/1] do
      scope = {:numbered, make_ref()}
      key = {"https://left.test/1", scope}
      close(scope)
      assert {:ok, _} = Store.add(key)
      assert [{^scope, id}] = :ets.lookup(@scopes, scope)

      end_scope.(key)
      assert :ets.lookup(@scopes, scope) == []
      assert :ets.match(DB, {{id, :"$1"}, :_}) == []
    end
  end

  test "deleting one page keeps the scope's other pages" do
    scope = {:kept, make_ref()}
    close(scope)
    for n <- 1..2, do: assert({:ok, _} = Store.add({"https://kept.test/#{n}", scope}))

    Store.delete({"https://kept.test/2", scope})
    assert Store.find({"https://kept.test/1", scope})
    refute Store.find({"https://kept.test/2", scope})
  end
end

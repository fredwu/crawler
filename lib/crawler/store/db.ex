defmodule Crawler.Store.DB do
  @moduledoc """
  The page table: one ETS row per `{url, scope}` page.

  The Store owns and writes the table; any process reads it. Rows are keyed
  by scope first, so dropping a scope deletes one key range. A scope key that
  is not a binary, reference, or pid is replaced by its encoding: the table is
  ordered, and ordered comparison treats the different scopes `1` and `1.0` as
  equal; a match pattern treats the atoms `:_` and `:"$1"` as variables, which
  would match every scope.
  """

  alias Crawler.Store.Page

  @table __MODULE__

  @doc false
  def init, do: :ets.new(@table, [:named_table, :ordered_set, :protected, read_concurrency: true])

  @doc "Returns the page for `{url, scope}`, or `nil`."
  def get({url, scope}) do
    case :ets.lookup(@table, row_key(url, scope)) do
      [{_key, page}] -> page
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc false
  def lookup(key) do
    case get(key) do
      nil -> []
      page -> [{self(), page}]
    end
  end

  @doc false
  def register(key, %Page{} = page) do
    if :ets.insert_new(@table, {row_key(key), page}),
      do: {:ok, self()},
      else: {:error, {:already_registered, self()}}
  end

  @doc false
  def update(key, fun) do
    row = row_key(key)

    case :ets.lookup(@table, row) do
      [{^row, page}] ->
        updated = fun.(page)
        :ets.insert(@table, {row, updated})
        {updated, page}

      [] ->
        :error
    end
  end

  @doc false
  def delete(key), do: :ets.delete(@table, row_key(key))

  @doc false
  def drop_scope(scope), do: :ets.match_delete(@table, {{scope_key(scope), :_}, :_})

  @doc "Returns `{url, page}` for every page of `scope`."
  def pages(scope),
    do: :ets.select(@table, [{{{scope_key(scope), :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])

  @doc false
  def urls, do: :ets.select(@table, [{{{:_, :"$1"}, :_}, [], [:"$1"]}])

  defp row_key({url, scope}), do: row_key(url, scope)
  defp row_key(url, scope), do: {scope_key(scope), url}

  defp scope_key(scope) when is_binary(scope) or is_reference(scope) or is_pid(scope), do: scope

  defp scope_key(scope), do: {:term, :erlang.term_to_binary(scope, [:deterministic])}
end

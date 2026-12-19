defmodule Crawler.Store.DB do
  @moduledoc false
  # The page table: one ETS row per `{url, scope}` page.
  #
  # The Store owns and writes the table; any process reads it. Rows are keyed by
  # a number for the scope first, so dropping a scope deletes one key range. A
  # second table gives each scope its number. Its keys compare by exact term
  # equality, as in the Store's maps, so the two agree for every scope on every
  # OTP version: `1` and `1.0` are two scopes, and `0.0` and `-0.0` are one where
  # that OTP version says so. A scope never takes part in a match pattern or an
  # ordered comparison.

  alias Crawler.Store.Page

  @table __MODULE__
  @scopes Module.concat(__MODULE__, Scopes)

  @doc false
  def init do
    :ets.new(@scopes, [:named_table, :set, :protected, read_concurrency: true])
    :ets.new(@table, [:named_table, :ordered_set, :protected, read_concurrency: true])
  end

  @doc "Returns the page for `{url, scope}`, or `nil`."
  def get({url, scope}) do
    with id when is_integer(id) <- id(scope),
         [{_key, page}] <- :ets.lookup(@table, {id, url}) do
      page
    else
      _ -> nil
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
  def register({url, scope}, %Page{} = page) do
    if :ets.insert_new(@table, {{ensure_id(scope), url}, page}),
      do: {:ok, self()},
      else: {:error, {:already_registered, self()}}
  end

  @doc false
  def update({url, scope}, fun) do
    row = {id(scope), url}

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
  def delete({url, scope}) do
    id = id(scope)
    :ets.delete(@table, {id, url})
    if is_integer(id) and empty?(id), do: :ets.delete(@scopes, scope)
    true
  end

  @doc false
  def drop_scope(scope) do
    if id = id(scope) do
      :ets.match_delete(@table, {{id, :_}, :_})
      :ets.delete(@scopes, scope)
    end

    true
  end

  @doc "Returns `{url, page}` for every page of `scope`."
  def pages(scope) do
    case id(scope) do
      nil -> []
      id -> :ets.select(@table, [{{{id, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    end
  end

  @doc false
  def urls, do: :ets.select(@table, [{{{:_, :"$1"}, :_}, [], [:"$1"]}])

  defp id(scope) do
    case :ets.lookup(@scopes, scope) do
      [{_scope, id}] -> id
      [] -> nil
    end
  end

  defp ensure_id(scope) do
    case id(scope) do
      nil ->
        id = System.unique_integer([:positive, :monotonic])
        :ets.insert(@scopes, {scope, id})
        id

      id ->
        id
    end
  end

  defp empty?(id),
    do: :ets.select(@table, [{{{id, :_}, :_}, [], [true]}], 1) == :"$end_of_table"
end

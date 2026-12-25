defmodule Crawler.CookieHelpers do
  @moduledoc false

  alias Crawler.Cookies
  alias Crawler.Cookies.Jar

  def store_cookies(jar, url, headers, context \\ %{}) do
    {jar, _outcome} = Cookies.store_result(jar, url, headers, context)
    jar
  end

  def cookie_header(jar, url, context \\ %{}) do
    {header, _jar, _work} = Cookies.header_result(jar, url, context)
    header
  end

  @doc "The cookies of a jar in creation order."
  def cookie_entries(jar) do
    jar = Jar.new(jar, %{})
    Enum.map(:gb_trees.values(jar.order), &Map.fetch!(jar.entries, &1))
  end

  @doc "The jar with each expiry moved by `seconds`."
  def shift_expiry(%Jar{} = jar, seconds) do
    {entries, expiry} =
      Enum.reduce(jar.entries, {%{}, :gb_trees.empty()}, &shift_entry(&1, &2, seconds))

    %{jar | entries: entries, expiry: expiry}
  end

  defp shift_entry({identity, %{expires_at: nil} = cookie}, {entries, expiry}, _seconds),
    do: {Map.put(entries, identity, cookie), expiry}

  defp shift_entry({identity, cookie}, {entries, expiry}, seconds) do
    expires_at = DateTime.add(cookie.expires_at, seconds, :second)
    key = {DateTime.to_unix(expires_at, :microsecond), cookie.seq}

    {Map.put(entries, identity, %{cookie | expires_at: expires_at}),
     :gb_trees.insert(key, identity, expiry)}
  end
end

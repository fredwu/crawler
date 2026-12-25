defmodule Crawler.StoreCookieHelpers do
  @moduledoc """
  Reads and writes of a scope's cookie jar, by the calls that a request makes.
  """

  alias Crawler.Store

  @doc "Stores `Set-Cookie` headers of a response from `url`."
  def save_cookies(scope, url, headers, generation \\ nil, context \\ %{}) do
    with {:ok, _observation} <-
           Store.save_cookies_with_proof(scope, url, headers, generation, context, :unbound),
         do: :ok
  end

  @doc "The `Cookie` header that a request to `url` gets, or `nil`."
  def cookie_header(scope, url, generation \\ nil, context \\ %{}) do
    case Store.cookie_snapshot(scope, url, generation, context, :unbound) do
      {:ok, header, _observation} -> header
      {:error, :stale} -> nil
    end
  end
end

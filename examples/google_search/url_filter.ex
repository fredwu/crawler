defmodule Crawler.Example.GoogleSearch.UrlFilter do
  @moduledoc """
  Allows HTTPS pages on Google Search and GitHub without URL credentials.
  """

  @behaviour Crawler.Fetcher.UrlFilter.Spec

  alias Crawler.Analysis.Budget
  alias Crawler.URL.Host

  def filter(url, _opts) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}} when is_binary(host) ->
        {:ok,
         match?(
           {:ok, domain, _budget} when domain in ["www.google.com", "github.com"],
           Host.domain_result(host, Budget.unlimited())
         )}

      _ ->
        {:ok, false}
    end
  end

  def filter(_url, _opts), do: {:ok, false}
end

defmodule Crawler.Example.GoogleSearch.UrlFilter do
  @moduledoc false

  @behaviour Crawler.Fetcher.UrlFilter.Spec

  alias Crawler.Analysis.Budget
  alias Crawler.URL.Host

  @default_domains ["www.google.com", "github.com"]

  def filter(url, opts) when is_binary(url) do
    allowed_domains = allowed_domains(opts)

    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}} when is_binary(host) ->
        {:ok, allowed_host?(host, allowed_domains)}

      _ ->
        {:ok, false}
    end
  end

  def filter(_url, _opts), do: {:ok, false}

  defp allowed_domains(%{allowed_domains: domains}) when is_list(domains), do: domains
  defp allowed_domains(_opts), do: @default_domains

  defp allowed_host?(host, allowed_domains) do
    case Host.domain_result(host, Budget.unlimited()) do
      {:ok, domain, _budget} -> domain in allowed_domains
      _ -> false
    end
  end
end

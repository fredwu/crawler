defmodule Crawler.Example.GoogleSearch.UrlFilter do
  @moduledoc false

  @behaviour Crawler.Fetcher.UrlFilter.Spec

  alias Crawler.Linker

  @default_domains ["www.google.com", "github.com"]

  def filter(url, opts), do: {:ok, https_host(url) in allowed_domains(opts)}

  @doc "The host of an HTTPS URL without credentials, or `nil`."
  def https_host(url) when is_binary(url) do
    case URI.new(Linker.url(url, url)) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}} -> host
      _ -> nil
    end
  end

  def https_host(_url), do: nil

  defp allowed_domains(%{allowed_domains: domains}) when is_list(domains), do: domains
  defp allowed_domains(_opts), do: @default_domains
end

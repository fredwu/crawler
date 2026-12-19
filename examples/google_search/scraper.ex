defmodule Crawler.Example.GoogleSearch.Scraper do
  @moduledoc false

  @behaviour Crawler.Scraper.Spec

  alias Crawler.Analysis.Budget
  alias Crawler.Store.Page
  alias Crawler.URL.Host

  def scrape(%Page{url: url, body: body, opts: opts} = page)
      when is_binary(url) and is_binary(body) and is_map(opts) do
    with true <- html_content_type?(opts[:content_type]),
         true <- github_https_url?(url),
         agent when is_pid(agent) <- opts[:results_agent] do
      scrape_project(page, agent)
    else
      _ -> {:ok, page}
    end
  end

  def scrape(page), do: {:ok, page}

  defp github_https_url?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}} when is_binary(host) ->
        match?({:ok, "github.com", _budget}, Host.domain_result(host, Budget.unlimited()))

      _ ->
        false
    end
  end

  defp html_content_type?(nil), do: true

  defp html_content_type?(content_type) when is_binary(content_type) do
    media_type =
      content_type
      |> String.split(";", parts: 2)
      |> hd()
      |> String.trim()
      |> String.downcase()

    media_type in ["text/html", "application/xhtml+xml"]
  end

  defp html_content_type?(_), do: false

  defp scrape_project(%Page{url: url, body: body} = page, agent) do
    with {:ok, doc} <- Floki.parse_document(body),
         name when name != "" <- extract_name(doc) do
      desc = extract_description(doc)
      Agent.update(agent, &Map.put(&1, name, %{url: url, desc: desc}))
    end

    {:ok, page}
  end

  defp extract_name(doc) do
    doc
    |> Floki.find("#repository-container-header strong a")
    |> Floki.text()
  end

  defp extract_description(doc) do
    doc
    |> Floki.find(".Layout-sidebar p.f4")
    |> Floki.text()
    |> String.trim()
  end
end

defmodule Crawler.Fetcher.Policer do
  @moduledoc """
  Checks a series of conditions to determine whether it is okay to continue.
  """

  alias Crawler.Diagnostics

  @uri_schemes ["http", "https"]
  @asset_extra_depth 2

  @doc false
  def admitted(opts) do
    with {_, true} <- within_fetch_depth?(opts),
         {_, true} <- acceptable_uri_scheme?(opts),
         {:perform_url_filtering, true} <- perform_url_filtering(opts) do
      {:ok, opts}
    else
      {:error, _} = error -> error
      {failure, _} -> police_warn(failure, opts)
    end
  end

  defp within_fetch_depth?(%{depth: depth, max_depths: max_depths} = opts) do
    max_depths =
      case opts[:html_tag] do
        "a" -> max_depths
        _ -> max_depths + @asset_extra_depth
      end

    {:within_fetch_depth?, depth < max_depths}
  end

  defp within_fetch_depth?(_opts), do: {:within_fetch_depth?, true}

  defp acceptable_uri_scheme?(%{url: url} = _opts) do
    scheme =
      url
      |> String.split("://", parts: 2)
      |> Kernel.hd()

    {:acceptable_uri_scheme?, Enum.member?(@uri_schemes, scheme)}
  end

  defp acceptable_uri_scheme?(_opts), do: {:acceptable_uri_scheme?, true}

  defp perform_url_filtering(%{url_filter: url_filter, url: url} = opts) do
    case url_filter.filter(url, opts) do
      {:ok, pass_through?} when is_boolean(pass_through?) ->
        {:perform_url_filtering, pass_through?}

      {:error, _} = error ->
        error
    end
  end

  defp perform_url_filtering(_opts), do: {:perform_url_filtering, true}

  defp police_warn(fail_type, opts) do
    {:warn, "Fetch failed check '#{fail_type}', crawl: #{Diagnostics.crawl(opts)}."}
  end
end

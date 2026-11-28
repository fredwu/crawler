defmodule Crawler.HTTP.InvalidURL do
  @moduledoc false
  defexception [:url]
  @impl true
  def message(%{url: url}), do: "invalid HTTP URL: #{Crawler.Diagnostics.url(url)}"
end

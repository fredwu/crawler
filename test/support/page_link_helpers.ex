defmodule Crawler.PageLinkHelpers do
  @moduledoc false

  import ExUnit.Assertions

  alias Crawler.Parser
  alias Crawler.StandaloneRewriteHelpers

  @page "http://example.com/dir/page"

  @doc "The links that a parse finds in `source`, for the options or the `:assets` of its page."
  def found(source, assets) when is_list(assets), do: found(source, %{assets: assets})

  def found(source, opts) do
    source
    |> Parser.parse_links(page_opts(opts), fn
      {_, raw, _, url}, link_opts -> link_tuple(raw, url, link_opts)
      {_, url}, link_opts -> link_tuple(url, url, link_opts)
    end)
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  def rewrite(source, assets) when is_list(assets), do: rewrite(source, %{assets: assets})

  def rewrite(source, opts) do
    opts = page_opts(opts)
    opts = Map.put_new(opts, :referrer_url, opts.url)

    assert {:ok, body} = StandaloneRewriteHelpers.replace_links(source, opts)
    body
  end

  def page_opts(opts) do
    Map.merge(%{url: @page, content_type: "text/html", html_tag: "a"}, opts)
  end

  def asset(name), do: "http://example.com/dir/" <> name

  defp link_tuple(raw, url, opts) do
    {raw, url, opts.html_tag, opts[:javascript_goal], opts.reference_tag}
  end
end

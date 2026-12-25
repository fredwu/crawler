defmodule Crawler.OfflineLinkCase do
  @moduledoc false

  use ExUnit.CaseTemplate

  import ExUnit.Assertions

  alias Crawler.Parser
  alias Crawler.StandaloneRewriteHelpers

  @page "http://example.com/blog/post"

  using do
    quote do
      import Crawler.OfflineLinkCase

      alias Crawler.Linker, warn: false

      @page "http://example.com/blog/post"
    end
  end

  def rewrite(body, url, content_type \\ "text/html", html_tag \\ "a") do
    assert {:ok, rewritten} =
             StandaloneRewriteHelpers.replace_links(body, %{
               url: url,
               referrer_url: url,
               content_type: content_type,
               html_tag: html_tag,
               assets: ["images", "css", "js"],
               depth: 1,
               max_depths: 3
             })

    rewritten
  end

  @doc "The URLs that the anchors and `assets` of `body` lead to, as a crawl finds them."
  def discovered(body, assets \\ []) do
    body
    |> Parser.parse_links(
      %{
        url: @page,
        referrer_url: @page,
        content_type: "text/html",
        html_tag: "a",
        assets: assets,
        depth: 1,
        max_depths: 3
      },
      fn
        {_attribute, url}, _opts -> url
        {"link", _raw, _attribute, url}, _opts -> url
      end
    )
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  def assert_points(body, _from_url, target_url, fragment \\ "") do
    target = target_url <> fragment

    encoded =
      target |> Floki.Entities.encode() |> IO.iodata_to_binary() |> String.replace("=", "&#61;")

    assert body =~ target or body =~ encoded
  end

  def occurrences(body, text) do
    body |> String.split(text) |> length() |> Kernel.-(1)
  end
end

defmodule Crawler.Parser.DefaultLimitDiscoveryTest do
  use ExUnit.Case, async: true

  alias Crawler.Options
  alias Crawler.Parser

  @url "https://example.test/index.html"

  test "a page with 2,000 list links keeps its link discovery under default limits" do
    links = Enum.map_join(1..2_000, "", &~s(<li><a href="/p#{&1}">Page #{&1}</a></li>))
    body = "<html><body><ul>#{links}</ul></body></html>"

    assert {:ok, hrefs} = discover(body, [])
    assert length(hrefs) == 2_000
    assert hd(hrefs) == "https://example.test/p1"
    assert List.last(hrefs) == "https://example.test/p2000"
  end

  test "a page with a 200 KiB data image keeps its ordinary links under default limits" do
    image = Base.encode64(:binary.copy(<<0>>, div(200 * 1024 * 3, 4)))

    body =
      ~s(<html><body><img src="data:image/png;base64,#{image}">) <>
        ~s(<a href="/a">a</a><a href="/b">b</a></body></html>)

    assert {:ok, hrefs} = discover(body, ["images"])
    assert "https://example.test/a" in hrefs
    assert "https://example.test/b" in hrefs
  end

  test "a 200 KiB data URI link keeps the other links under default limits" do
    data = Base.encode64(:binary.copy(<<0>>, div(200 * 1024 * 3, 4)))

    body =
      ~s(<html><body><a href="data:text/plain;base64,#{data}">data</a>) <>
        ~s(<a href="/a">a</a></body></html>)

    assert {:ok, ["https://example.test/a"]} = discover(body, [])
  end

  test "a page with a 12 KB http URL keeps all its links under default limits" do
    long = "/search?q=" <> String.duplicate("a", 12 * 1024)
    body = ~s(<a href="/a">a</a><a href="#{long}">long</a><a href="/b">b</a>)

    assert {:ok, ["https://example.test/a", url, "https://example.test/b"]} = discover(body, [])
    assert url == "https://example.test" <> long
  end

  defp discover(body, assets) do
    opts =
      Options.assign_defaults(%{
        url: @url,
        referrer_url: @url,
        content_type: "text/html",
        html_tag: "a",
        depth: 1,
        assets: assets
      })

    # A crawl analyses with its own analysis limits, which are stricter than
    # the standalone analysis defaults.
    opts = Map.merge(opts, Crawler.Limits.analysis(opts))

    case Parser.parse_links(body, opts, fn element, _opts -> element end) do
      {:error, _} = error ->
        error

      groups ->
        {:ok, for({"link", _value, "href", url} <- List.flatten(groups), do: url)}
    end
  end
end

defmodule Crawler.Fetcher.PolicerTest do
  use Crawler.TestCase, async: true

  alias Crawler.Fetcher.Policer
  alias Crawler.Fetcher.UrlFilter

  test "max_depths ok" do
    assert {:ok, %{depth: 1, max_depths: 2}} = Policer.admitted(%{depth: 1, max_depths: 2})
  end

  test "max_depths error" do
    assert {:warn, "Fetch failed check 'within_fetch_depth?', crawl: " <> _} =
             Policer.admitted(%{
               depth: 2,
               max_depths: 2,
               html_tag: "a"
             })
  end

  test "uri_scheme ok" do
    assert {:ok,
            %{
              html_tag: "img",
              url: "http://policer/hi.jpg",
              url_filter: UrlFilter
            }} =
             Policer.admitted(%{
               html_tag: "img",
               url: "http://policer/hi.jpg",
               url_filter: UrlFilter
             })
  end

  test "uri_scheme error" do
    assert {:warn, "Fetch failed check 'acceptable_uri_scheme?', crawl: " <> _} =
             Policer.admitted(%{url: "ftp://hello.world"})
  end
end

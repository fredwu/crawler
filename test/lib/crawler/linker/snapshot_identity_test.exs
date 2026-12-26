defmodule Crawler.Linker.SnapshotIdentityTest do
  use ExUnit.Case, async: true

  alias Crawler.ManagedSnapshotHelpers, as: Managed
  alias Crawler.URL

  test "canonically equivalent precomposed characters retain separate files" do
    root =
      Crawler.TestHelpers.tmp(
        "snapshot-identity-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> Crawler.TestHelpers.remove(root) end)

    pairs = [
      {0x03AC, 0x1F71, "001f71"},
      {0x8C48, 0xF900, "00f900"}
    ]

    for {stable, changing, _hex} <- pairs do
      stable_url = "http://ex.com/" <> <<stable::utf8>>
      changing_url = "http://ex.com/" <> <<changing::utf8>>

      refute URL.normalize(stable_url) == URL.normalize(changing_url)
      assert String.normalize(stable_url, :nfc) == String.normalize(changing_url, :nfc)
    end

    targets =
      for {stable, changing, hex} <- pairs,
          {url, body} <- [
            {"http://ex.com/" <> <<stable::utf8>>, "STABLE"},
            {"http://ex.com/" <> <<changing::utf8>>, "CHANGING"},
            {"http://ex.com/__u_#{hex}", "LITERAL"}
          ],
          do: {url, body, "text/plain"}

    page = "http://ex.com/page"
    source = Enum.map_join(targets, "", fn {url, _, _} -> ~s(<a href="#{url}">open</a>) end)
    export = Managed.export(root, page, source, targets)
    from = Managed.resource_for_url(export, page)

    hrefs =
      export
      |> Managed.read_resource(from)
      |> Floki.parse_document!()
      |> Floki.attribute("a", "href")

    assert length(hrefs) == length(targets)

    paths =
      for {{href, {url, body, _}}, index} <- Enum.with_index(Enum.zip(hrefs, targets)) do
        to = Managed.edge_target(export, from, index)
        assert to["url"] == URL.normalize(url)
        Managed.assert_opens(export, from, to, href)
        assert Managed.read_resource(export, to) == body
        to["path"]
      end

    folded = Enum.map(paths, &(&1 |> String.normalize(:nfd) |> :string.casefold()))
    assert length(Enum.uniq(folded)) == length(targets)
  end
end

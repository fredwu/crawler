defmodule Crawler.Sitemap.DocumentTest do
  use ExUnit.Case, async: true

  alias Crawler.Analysis.Budget
  alias Crawler.Deadline
  alias Crawler.Sitemap.Document

  @url "https://example.test/maps/root.xml"

  defp limits(overrides \\ %{}) do
    Map.merge(
      %{
        max_body: 10_485_760,
        max_control_entries: 50_000,
        max_control_tokens: 100_000,
        max_control_token_bytes: 65_536,
        max_xml_depth: 256,
        max_xml_attributes: 1_024,
        max_analysis_bytes: 20_000_000
      },
      overrides
    )
  end

  defp parse(body, overrides \\ %{}), do: Document.parse(body, @url, limits(overrides))

  # Reads a page, and returns the budget that continues.
  defp read(body, bytes \\ 20_000_000) do
    budget =
      Budget.new(%{
        max_total_bytes: bytes,
        max_facts: 100,
        max_regions: 1,
        max_occurrences: 1,
        max_edits: 0
      })

    Document.read(body, Document.kind(body), @url, limits(), budget)
  end

  defp urls(document), do: document |> Document.entries() |> Enum.map(& &1.url)
  defp entries(document), do: document |> Document.entries() |> Enum.map(&{&1.role, &1.url})

  test "page, image and control roles have resolved addresses" do
    body =
      ~s(<sitemapindex><sitemap><loc xml:base="/child/">one.xml</loc></sitemap></sitemapindex>)

    assert {:ok, %{kind: :sitemapindex} = document} = parse(body)
    assert entries(document) == [control: "https://example.test/child/one.xml"]

    body =
      ~s(<urlset><url><loc>/a</loc><image:image><image:loc>cover.jpg</image:loc></image:image></url></urlset>)

    assert {:ok, document} = parse(body)

    assert entries(document) == [
             page: "https://example.test/a",
             image: "https://example.test/maps/cover.jpg"
           ]
  end

  test "a prefixed Atom feed resolves its addresses against each base around them" do
    body =
      ~s(<a:feed xmlns:a="http://www.w3.org/2005/Atom" xml:base="/blog/"><a:entry xml:base="news/"><a:link xml:base="../posts/" href="one?a=1&amp;b=2"/></a:entry></a:feed>)

    assert {:ok, %{kind: :atom} = document} = parse(body)
    assert urls(document) == ["https://example.test/blog/posts/one?a=1&b=2"]
  end

  test "invalid bases preserve the inherited base and siblings restore their parent" do
    body =
      ~s(<feed xml:base="/blog/"><entry xml:base="javascript:bad"><link href="one"/></entry><entry xml:base="https://bad.test:broken/"><link href="two"/></entry><entry><link href="three"/></entry></feed>)

    assert {:ok, document} = parse(body)

    assert urls(document) ==
             Enum.map(["one", "two", "three"], &("https://example.test/blog/" <> &1))
  end

  test "elements have the depth limit whatever their bases are" do
    body = &("<urlset>" <> String.duplicate(~s(<n xml:base="./">), &1) <> "</urlset>")
    assert {:ok, _} = parse(body.(255))
    assert {:error, {:limit, :max_xml_depth}} = parse(body.(256))
  end

  test "base growth is bounded before it can accumulate in every frame" do
    body = "<urlset>" <> String.duplicate(~s(<n xml:base="long-path-segment/">), 30)

    assert {:error, {:limit, :max_control_token_bytes}} =
             parse(body, %{max_control_token_bytes: 96})
  end

  test "the largest token of a document includes each base and each resolved address" do
    for body <- [
          ~s(<urlset><url><loc>/a</loc></url></urlset>),
          ~s(<urlset xml:base="/a/longer/base/than/the/address/"></urlset>)
        ] do
      assert {:ok, %{stats: %{max_token_bytes: size}}} = parse(body)
      assert {:ok, _document} = parse(body, %{max_control_token_bytes: size})

      assert {:error, {:limit, :max_control_token_bytes}} =
               parse(body, %{max_control_token_bytes: size - 1})
    end
  end

  test "a root with a longer name than that of a feed is no feed" do
    for root <- ["feedé", "éfeed", "feed-x", "rssé"] do
      assert Document.kind("<#{root}><feed/></#{root}>") == :xml
    end

    assert Document.kind("<feed/>") == :atom
  end

  test "the body, its tokens, and each token and text have exact limits" do
    assert {:error, {:limit, :max_body}} = parse("12345", %{max_body: 4})

    for body <- ["<urlset></urlset>", "https://a.test/\nhttps://b.test/"] do
      assert {:ok, %{stats: %{tokens: 2}}} = parse(body, %{max_control_tokens: 2})
      assert {:error, {:limit, :max_control_tokens}} = parse(body, %{max_control_tokens: 1})
    end

    limit = %{max_control_token_bytes: 9}
    assert {:ok, _} = parse("<urlset><loc>123456789</loc>", limit)

    for part <- [
          "<loc>1234567890</loc>",
          "<x a='123'/>",
          "<!--123-->",
          "<title>1234567890</title>",
          String.duplicate("x", 10)
        ] do
      assert {:error, {:limit, :max_control_token_bytes}} = parse("<urlset>" <> part, limit)
    end

    assert {:error, {:limit, :max_control_token_bytes}} = parse(String.duplicate("x", 10), limit)

    huge = "<urlset><loc>" <> String.duplicate("a", 1_000_000) <> "</loc>"
    assert {:error, {:limit, :max_control_token_bytes}} = parse(huge)
  end

  test "repeated attributes count too" do
    assert {:ok, _} = parse("<urlset a='1' b='2'/>", %{max_xml_attributes: 2})

    assert {:error, {:limit, :max_xml_attributes}} =
             parse("<urlset a='1' a='2' a='3'/>", %{max_xml_attributes: 2})

    huge = "<urlset " <> String.duplicate("a='x' ", 1_025) <> "/>"
    assert {:error, {:limit, :max_xml_attributes}} = parse(huge)
  end

  test "entries are limited before URL resolution including invalid candidates" do
    entry = "<url><loc>/next</loc></url>"

    assert {:ok, %{stats: %{entries: 3}} = document} =
             parse("<urlset>" <> String.duplicate(entry, 3) <> "</urlset>", %{
               max_control_entries: 3
             })

    assert length(urls(document)) == 3

    assert {:error, {:limit, :max_control_entries}} =
             parse("<urlset>" <> String.duplicate(entry, 4) <> "</urlset>", %{
               max_control_entries: 3
             })

    bad = "<urlset>" <> String.duplicate("<url><loc>javascript:bad</loc></url>", 4)
    assert {:error, {:limit, :max_control_entries}} = parse(bad, %{max_control_entries: 3})
  end

  test "ignored prose retains depth, token and attribute budgets" do
    assert {:error, {:limit, :max_xml_depth}} =
             parse("<rss><description><a><b><c>x</c></b></a></description></rss>", %{
               max_xml_depth: 4
             })

    assert {:error, {:limit, :max_control_tokens}} =
             parse("<rss><description><x/><x/><x/></description>", %{max_control_tokens: 3})

    assert {:error, {:limit, :max_xml_attributes}} =
             parse("<rss><description><x a='1' b='2'/></description>", %{max_xml_attributes: 1})
  end

  test "external declarations are inert and cannot produce entity URLs" do
    body =
      ~s(<!DOCTYPE urlset SYSTEM "http://127.0.0.1:9/dtd" [<!ENTITY x SYSTEM "file:///etc/passwd"><!ENTITY y "https://evil.test/entity">]><urlset><url><loc>&x;</loc></url><url><loc>https://example.test/safe</loc></url></urlset>)

    assert {:ok, document} = parse(body)
    urls = urls(document)
    refute Enum.any?(urls, &String.contains?(&1, ["passwd", "evil.test", "127.0.0.1"]))
    assert "https://example.test/safe" in urls
  end

  test "expired absolute attempt and run deadlines return their kind" do
    for kind <- [:attempt, :run] do
      assert {:error, {:deadline, ^kind}} =
               parse("<urlset/>", %{deadline: Deadline.after_ms(0, kind)})
    end

    assert {:ok, _} = parse("<urlset/>", %{deadline: Deadline.after_ms(5_000)})
  end

  test "a converted text has the body limit" do
    latin =
      ~s(<?xml encoding="Windows-1252"?><urlset>) <> :binary.copy(<<0x99>>, 100) <> "</urlset>"

    assert {:ok, _} = parse(latin)
    assert {:error, {:limit, :max_body}} = parse(latin, %{max_body: byte_size(latin)})
  end

  test "a repeated attribute has its first value" do
    body = ~s(<feed><entry><link href="one" href="two"/></entry></feed>)
    assert {:ok, document} = parse(body)
    assert urls(document) == ["https://example.test/maps/one"]
  end

  test "nested bases at the depth bound resolve an entry and restore outer bases" do
    body =
      ~s(<feed xml:base="/blog/">) <>
        String.duplicate(~s(<n xml:base="./">), 253) <>
        ~s(<entry><link href="one"/></entry>) <>
        String.duplicate("</n>", 253) <>
        ~s(<entry><link href="two"/></entry></feed>)

    assert {:ok, document} = parse(body)

    assert urls(document) == [
             "https://example.test/blog/one",
             "https://example.test/blog/two"
           ]

    assert {:error, {:limit, :max_xml_depth}} = parse(body, %{max_xml_depth: 255})
  end

  test "numeric entities cannot allocate arbitrarily large integers" do
    body =
      "<urlset><url><loc>https://example.test/a&#" <>
        String.duplicate("9", 30_000) <> ";b&#0000000000038;c</loc></url></urlset>"

    assert {:ok, document} = parse(body)
    assert urls(document) == ["https://example.test/ab&c"]
  end

  test "scalar fields cannot hide nested depth or attributes from budgets" do
    assert {:error, {:limit, :max_xml_depth}} =
             parse("<urlset><loc><x><y><z>/a</z></y></x></loc>", %{max_xml_depth: 3})

    assert {:error, {:limit, :max_xml_attributes}} =
             parse("<urlset><loc><x a='1' b='2'>/a</x></loc>", %{max_xml_attributes: 1})
  end

  test "bounded malformed documents return explicit outcomes" do
    :rand.seed(:exsss, {901, 17, 402})

    chunks = [
      "<",
      ">",
      "</",
      "/>",
      "x",
      " ",
      "'",
      "\"",
      "=",
      "&",
      "<!--",
      "-->",
      "<![CDATA[",
      "]]>",
      "<?",
      "?>",
      "<loc>",
      "</loc>",
      "<description>",
      "</description>"
    ]

    opts = %{
      max_body: 4_096,
      max_control_entries: 32,
      max_control_token_bytes: 128,
      max_xml_depth: 16,
      max_control_tokens: 256,
      max_xml_attributes: 8
    }

    for _ <- 1..300 do
      body =
        "<rss>" <>
          Enum.map_join(1..100, fn _ -> Enum.at(chunks, :rand.uniform(length(chunks)) - 1) end)

      result = parse(body, opts)
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end
  end

  test "common bases cannot amplify the entries past the analysis budget" do
    base = "https://example.test/" <> String.duplicate("a", 10_000) <> "/"

    body = fn count ->
      ~s(<urlset xml:base="#{base}">) <>
        String.duplicate("<url><loc>x</loc></url>", count) <> "</urlset>"
    end

    assert {:ok, document} = parse(body.(64))
    assert urls(document) == List.duplicate(base <> "x", 64)
    assert document.analysis_bytes >= byte_size(document.entries)

    assert {:error, {:limit, :max_analysis_bytes}} =
             parse(body.(64), %{max_analysis_bytes: 1_000_000})

    amplified = body.(1_024)
    assert byte_size(amplified) < 40_000
    assert {:error, {:limit, :max_analysis_bytes}} = parse(amplified)
  end

  test "a document pays for its entries, and for no more once it is read" do
    for body <- [
          "<urlset/>",
          ~s(<urlset><url><loc>/a</loc></url><url><loc>/b</loc></url></urlset>),
          ~s(<feed><entry><link href="post"/></entry><entry><link href="post"/>),
          ~s(<rss><description><x><y/></description><n><x/></n><loc>unused</loc></rss>)
        ] do
      assert {:ok, %{document: document}, budget} = read(body)
      assert budget.scratch == 0
      assert budget.retained == 4_096 + byte_size(document.entries)
      assert {:ok, %{analysis_bytes: bytes}} = parse(body)
      assert bytes == budget.retained

      assert {:ok, %{document: ^document}, _budget} = read(body, budget.peak)
      assert {:error, {:limit, :analysis_bytes}} = read(body, budget.peak - 1)
    end
  end

  test "the peak follows the entries and the open elements, not the elements before" do
    peak = fn body ->
      assert {:ok, _facts, budget} = read(body)
      budget.peak
    end

    branch = "<n><x/><loc>unused</loc><title>a <b>c</b></title></n>"
    one = peak.("<urlset>" <> branch <> "</urlset>")
    assert peak.("<urlset>" <> String.duplicate(branch, 500) <> "</urlset>") == one

    open = "<urlset>" <> String.duplicate("<n>", 40)
    assert peak.(open <> branch) > one + 40 * 1_024
  end

  test "an entry does not keep the memory of its document" do
    source =
      String.duplicate("z", 100_000) <> "https://example.test/" <> String.duplicate("b", 96)

    document_url = binary_part(source, 100_000, byte_size(source) - 100_000)
    field = "https://example.test/" <> String.duplicate("p", 96)

    body =
      "<urlset><url><loc>#{field}</loc></url>" <> String.duplicate(" ", 30_000) <> "</urlset>"

    assert {:ok, document} = Document.parse(body, document_url, limits())
    assert :binary.referenced_byte_size(document.entries) == byte_size(document.entries)
    assert [url] = urls(document)
    assert url == field
    assert :binary.referenced_byte_size(url) == byte_size(url)
  end

  test "oversized inherited bases are rejected before resolving an entry" do
    document_url = "https://example.test/" <> String.duplicate("b", 200)

    assert {:error, {:limit, :max_control_token_bytes}} =
             Document.parse(
               "<urlset><url><loc>x</loc></url></urlset>",
               document_url,
               limits(%{max_control_token_bytes: 128})
             )
  end
end

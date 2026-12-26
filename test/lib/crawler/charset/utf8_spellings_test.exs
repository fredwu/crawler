defmodule Crawler.Charset.UTF8SpellingsTest do
  # Sync because these cases install VM-wide trace patterns.
  use ExUnit.Case, async: false

  alias Crawler.Analysis
  alias Crawler.Charset
  alias Crawler.HTMLSpans
  alias Crawler.TraceHelpers

  @labels ~w(UTF-8 utf8 Utf-8 unicode-1-1-utf-8 unicode11utf8 unicode20utf8 x-unicode20utf8)
  @text "<p>café</p>"

  for label <- @labels do
    @label label

    test "HTML that declares #{label} has one tokenization and stays as it is" do
      for meta <- [
            ~s(<meta charset="#{@label}">),
            ~s(<meta charset=" #{@label} ">),
            ~s(<META CHARSET='#{@label}'>),
            ~s(<meta charset=#{@label}>),
            ~s(<meta charset = #{@label} />),
            ~s(<meta http-equiv="Content-Type" content="text/html; charset=#{@label}">),
            ~s(<meta http-equiv="Content-Type" content="text/html;charset=#{@label}">),
            ~s(<meta content='text/html; charset=#{@label}' http-equiv='Content-Type'>)
          ] do
        body = meta <> @text
        assert Charset.decode(body, %{content_type: "text/html"}) == body
        assert {^body, 1} = tokenizations(body)
      end
    end

    test "XML and CSS that declare #{label} stay as they are" do
      xml = ~s(<?xml version="1.0" encoding="#{@label}"?><svg/>)
      css = ~s(@charset "#{@label}";#café { color: red })

      assert Charset.decode(xml, %{content_type: "image/svg+xml"}) == xml
      assert Charset.decode(css, %{content_type: "text/css"}) == css
    end
  end

  test "a UTF-8 spelling stays beside a declaration that changes" do
    body = ~s(<meta charset="UTF8"><meta charset="latin1">) <> @text

    assert Charset.decode(body, %{content_type: "text/html"}) ==
             ~s(<meta charset="UTF8"><meta charset="utf-8">) <> @text
  end

  test "a label that only looks like UTF-8 changes" do
    for label <- ["utf-80", "x-utf-8", "utf", "utf-8 x"] do
      body = ~s(<meta charset="#{label}">) <> @text

      assert Charset.decode(body, %{content_type: "text/html"}) ==
               ~s(<meta charset="utf-8">) <> @text
    end
  end

  # The header takes the place of the scan of the first 1,024 bytes for a label.
  defp tokenizations(body) do
    opts = %{
      url: "https://example.test/",
      referrer_url: "https://example.test/",
      content_type: "text/html",
      headers: [{"content-type", "text/html; charset=utf-8"}]
    }

    TraceHelpers.calls_to(HTMLSpans, :reduce_tags_result, 5, fn ->
      decoded = Charset.decode(body, opts)
      assert {:ok, _analysis} = Analysis.analyze(decoded, opts)
      decoded
    end)
  end
end

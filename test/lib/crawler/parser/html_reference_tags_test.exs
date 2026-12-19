defmodule Crawler.Parser.HTMLReferenceTagsTest do
  use ExUnit.Case, async: true

  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans

  test "finds external and inline script tags" do
    html = """
    <script src="/app.js"></script>
    <script type="module" src="/mod.js"></script>
    <script type="text/javascript">inline</script>
    """

    assert [
             %{name: "script", attrs: [{"src", "/app.js"}], content: ""},
             %{name: "script", attrs: [{"type", "module"}, {"src", "/mod.js"}], content: ""},
             %{name: "script", attrs: [{"type", "text/javascript"}], content: "inline"}
           ] = reference_tags(html, %{assets: ["js"]})
  end

  test "finds media tags and stylesheet links" do
    html = """
    <img src="a.jpg" srcset="b.jpg 2x">
    <picture><source srcset="c.webp"></picture>
    <video src="d.mp4" poster="d.jpg"></video>
    <audio src="e.mp3"></audio>
    <link rel="preload" as="style" href="pre.css">
    <link rel="stylesheet alternate" href="alt.css">
    <style>body{background:url(bg.png)}</style>
    <div style="background: url('bg2.png')"></div>
    """

    tags =
      html
      |> reference_tags(%{assets: ["images", "css"]})
      |> Enum.map(& &1.name)

    assert "img" in tags
    assert "source" in tags
    assert "video" in tags
    assert "audio" in tags
    assert "link" in tags
    assert "style" in tags
    assert "div" in tags
  end

  defp reference_tags(body, opts) do
    body
    |> HTMLSpans.tags()
    |> Enum.reject(&(&1.closing? or &1.in_template?))
    |> Enum.map(fn tag ->
      attrs =
        tag.attributes
        |> Enum.map(&{&1.name, &1.decoded})
        |> HTMLReferences.active_attributes()

      content = if tag.content_span, do: HTMLSpans.slice(body, tag.content_span), else: ""
      %{tag: tag, name: tag.name, attrs: attrs, content: content}
    end)
    |> Enum.filter(&HTMLReferences.reference_element?(&1.tag, &1.attrs, opts))
  end
end

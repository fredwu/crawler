defmodule Crawler.CssReferenceHelpers do
  @moduledoc false

  import ExUnit.Assertions

  alias Crawler.Analysis

  @base "https://example.test/styles/main.css"
  @import_probe :css_reference_import_probe

  @doc """
  Returns the CSS references that discovery emits for `source`, in source order.

  `mode: :declarations` reads `source` as a style attribute. `mode: :attribute`
  does the same with `source` as raw attribute text, so its HTML character
  references decode first. Spans are byte offsets into `source` for the default
  `:stylesheet` mode only.
  """
  def css_tokens(source, opts \\ []) do
    {document, content_type} =
      case Keyword.get(opts, :mode, :stylesheet) do
        :stylesheet -> {source, "text/css"}
        :declarations -> {~s|<p style="#{escape(source)}"></p>|, "text/html"}
        :attribute -> {~s|<p style="#{source}"></p>|, "text/html"}
      end

    context = %{
      url: @base,
      content_type: content_type,
      assets: ["css", "images"],
      style_group: @import_probe
    }

    {:ok, analysis} = Analysis.analyze(document, context)
    {:ok, occurrences} = Analysis.occurrences(analysis, context)

    occurrences
    |> Enum.filter(&match?({:css, _quote, _closed?}, &1.encoding))
    |> Enum.sort_by(&elem(&1.span, 0))
    |> Enum.map(&token/1)
  end

  @doc "Returns the distinct CSS reference values that discovery emits for `source`."
  def css_values(source, opts \\ []) do
    source |> css_tokens(opts) |> Enum.map(& &1.value) |> Enum.uniq()
  end

  @doc "Renders `source` with the linked CSS reference `value` saved at `path`."
  def render_css(source, value, path, type \\ "text/css") do
    opts = %{url: @base, content_type: type, assets: ["css", "images"]}

    assert {:ok, analysis} = Analysis.analyze(source, opts)
    assert {:ok, collection} = Analysis.occurrences_result(analysis, opts)

    assert {:ok, bound} =
             Analysis.bind(collection, fn ref ->
               if ref.source_role == :css and ref.context.html_tag == "link" and
                    ref.value == value,
                  do: %{fixture: :css_resource, path: path}
             end)

    assert {:ok, rendered} =
             Analysis.render(analysis, bound, fn
               %{target: %{fixture: :css_resource, path: path}} -> {:local, path}
               _ref -> :keep
             end)

    rendered
  end

  defp token(%{span: {start, length}, encoding: {:css, quote, closed?}} = occurrence) do
    %{
      value: occurrence.value,
      start: start,
      length: length,
      quote: quote,
      closed?: closed?,
      kind: kind(occurrence.context)
    }
  end

  defp kind(%{credentials: :same_origin}), do: :font
  defp kind(%{style_group: @import_probe}), do: :import
  defp kind(_context), do: :url

  defp escape(source) do
    source |> String.replace("&", "&amp;") |> String.replace("\"", "&quot;")
  end
end

defmodule Crawler.Analysis.Render.Escape do
  @moduledoc false

  def safe_online(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) ->
        {:ok, URI.to_string(%{uri | userinfo: nil})}

      _uri ->
        {:error, :invalid_online_target}
    end
  rescue
    ArgumentError -> {:error, :invalid_online_target}
  end

  def with_fragment(path, nil), do: path

  def with_fragment(path, fragment) do
    if String.contains?(path, "#"), do: path, else: path <> "#" <> fragment
  end

  def mapped_escape(value, :attribute), do: attribute_escape(value)
  def mapped_escape(value, :xml_text), do: xml_text_escape(value)
  def mapped_escape(value, :xml_cdata), do: String.replace(value, "]]>", "]]]]><![CDATA[>")

  def encode(value, :plain, _source), do: value
  def encode(value, :xml_attribute, _source), do: attribute_escape(value)
  def encode(value, :json, _source), do: "\"" <> string_escape(value, ?\", false) <> "\""

  def encode(value, {:javascript, "`"}, _source), do: string_escape(value, ?`, true)

  def encode(value, {:javascript, <<q>>}, _source), do: string_escape(value, q, false)

  def encode(value, {:css, quote, closed?}, _source) do
    escaped = css_escape(value, quote)
    quote <> escaped <> if(closed?, do: quote, else: "")
  end

  def encode(value, {:source_map, _kind, %{at: at}}, _source) when is_integer(at),
    do: annotation_url(value)

  def encode(value, {:source_map, kind, _note}, source),
    do: directive(annotation_url(value), kind, source)

  def directive(value, kind, source) do
    prefix = if String.ends_with?(source, "\n"), do: "", else: "\n"

    case kind do
      :javascript -> prefix <> "//# sourceMappingURL=" <> value
      :css -> prefix <> "/*# sourceMappingURL=" <> value <> " */"
    end
  end

  def css_escape(value, quote) do
    quote_byte = if quote == "", do: nil, else: :binary.first(quote)
    scan_css(value, 0, 0, byte_size(value), quote, quote_byte, [])
  end

  def xml_text_escape(value), do: scan_xml_text(value, 0, 0, byte_size(value), [])

  def attribute_escape(value), do: scan_attribute(value, 0, 0, byte_size(value), [])

  defp annotation_url(value) do
    URI.encode(value, fn char -> char > 32 and char not in [?*, ?<, ?>, 127] end)
  end

  defp string_escape(value, quote_byte, template?) do
    scan_string(value, 0, 0, byte_size(value), quote_byte, template?, [])
  end

  defp scan_string(value, _start, size, size, _q, _tpl, []), do: value

  defp scan_string(value, start, size, size, _q, _tpl, acc),
    do: finish_iodata(value, start, size, acc)

  defp scan_string(value, start, pos, size, q, tpl, acc) do
    byte = :binary.at(value, pos)

    case string_replacement(value, pos, size, byte, q, tpl) do
      nil ->
        scan_string(value, start, pos + 1, size, q, tpl, acc)

      {step, replacement} ->
        acc = prepend_slice(value, start, pos, replacement, acc)
        scan_string(value, pos + step, pos + step, size, q, tpl, acc)
    end
  end

  defp string_replacement(_value, _pos, _size, ?\\, _q, _tpl), do: {1, "\\\\"}
  defp string_replacement(_value, _pos, _size, byte, q, _tpl) when byte == q, do: {1, <<?\\, q>>}
  defp string_replacement(_value, _pos, _size, ?\n, _q, _tpl), do: {1, "\\n"}
  defp string_replacement(_value, _pos, _size, ?\r, _q, _tpl), do: {1, "\\r"}
  defp string_replacement(_value, _pos, _size, ?\t, _q, _tpl), do: {1, "\\t"}
  defp string_replacement(_value, _pos, _size, ?<, _q, _tpl), do: {1, "\\u003c"}

  defp string_replacement(_value, _pos, _size, byte, _q, _tpl) when byte < 0x20,
    do: {1, control_unicode(byte)}

  defp string_replacement(value, pos, size, ?$, _q, true) when pos + 1 < size do
    if :binary.at(value, pos + 1) == ?{, do: {2, "\\${"}
  end

  defp string_replacement(value, pos, size, 0xE2, _q, _tpl) when pos + 2 < size do
    if :binary.at(value, pos + 1) == 0x80 do
      case :binary.at(value, pos + 2) do
        0xA8 -> {3, "\\u2028"}
        0xA9 -> {3, "\\u2029"}
        _other -> nil
      end
    end
  end

  defp string_replacement(_value, _pos, _size, _byte, _q, _tpl), do: nil

  defp control_unicode(byte),
    do: <<?\\, ?u, ?0, ?0, hex_digit(div(byte, 16)), hex_digit(rem(byte, 16))>>

  defp hex_digit(n) when n < 10, do: ?0 + n
  defp hex_digit(n), do: ?A + n - 10

  defp scan_css(value, _start, size, size, _quote, _q, []), do: value

  defp scan_css(value, start, size, size, _quote, _q, acc),
    do: finish_iodata(value, start, size, acc)

  defp scan_css(value, start, pos, size, quote, q, acc) do
    case css_replacement(:binary.at(value, pos), quote, q) do
      nil ->
        scan_css(value, start, pos + 1, size, quote, q, acc)

      replacement ->
        acc = prepend_slice(value, start, pos, replacement, acc)
        scan_css(value, pos + 1, pos + 1, size, quote, q, acc)
    end
  end

  defp css_replacement(?\\, _quote, _q), do: "\\\\"
  defp css_replacement(byte, quote, q) when byte == q, do: "\\" <> quote

  defp css_replacement(byte, quote, _q)
       when byte < 0x20 or byte in [?<, ?>] or (quote == "" and byte in [32, ?(, ?), ?", ?']),
       do: "\\" <> Integer.to_string(byte, 16) <> " "

  defp css_replacement(_byte, _quote, _q), do: nil

  defp scan_xml_text(value, _start, size, size, []), do: value
  defp scan_xml_text(value, start, size, size, acc), do: finish_iodata(value, start, size, acc)

  defp scan_xml_text(value, start, pos, size, acc) do
    case xml_text_replacement(:binary.at(value, pos)) do
      nil ->
        scan_xml_text(value, start, pos + 1, size, acc)

      replacement ->
        acc = prepend_slice(value, start, pos, replacement, acc)
        scan_xml_text(value, pos + 1, pos + 1, size, acc)
    end
  end

  defp xml_text_replacement(?&), do: "&amp;"
  defp xml_text_replacement(?<), do: "&lt;"
  defp xml_text_replacement(?>), do: "&gt;"
  defp xml_text_replacement(_byte), do: nil

  defp scan_attribute(value, _start, size, size, []), do: value
  defp scan_attribute(value, start, size, size, acc), do: finish_iodata(value, start, size, acc)

  defp scan_attribute(value, start, pos, size, acc) do
    case attribute_replacement(:binary.at(value, pos)) do
      nil ->
        scan_attribute(value, start, pos + 1, size, acc)

      replacement ->
        acc = prepend_slice(value, start, pos, replacement, acc)
        scan_attribute(value, pos + 1, pos + 1, size, acc)
    end
  end

  defp attribute_replacement(?&), do: "&amp;"
  defp attribute_replacement(?<), do: "&lt;"
  defp attribute_replacement(?>), do: "&gt;"
  defp attribute_replacement(?"), do: "&quot;"
  defp attribute_replacement(?'), do: "&#39;"
  defp attribute_replacement(?`), do: "&#96;"
  defp attribute_replacement(?=), do: "&#61;"
  defp attribute_replacement(?\s), do: "&#32;"
  defp attribute_replacement(?\n), do: "&#10;"
  defp attribute_replacement(?\r), do: "&#13;"
  defp attribute_replacement(?\t), do: "&#9;"
  defp attribute_replacement(_byte), do: nil

  defp prepend_slice(_value, pos, pos, replacement, acc), do: [replacement | acc]

  defp prepend_slice(value, start, pos, replacement, acc),
    do: [replacement, binary_part(value, start, pos - start) | acc]

  defp finish_iodata(_value, size, size, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp finish_iodata(value, start, size, acc) do
    [binary_part(value, start, size - start) | acc]
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end
end

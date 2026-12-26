defmodule Crawler.MediaType do
  @moduledoc false

  @javascript ~w(
    application/ecmascript
    application/javascript
    application/x-ecmascript
    application/x-javascript
    text/ecmascript
    text/javascript
    text/javascript1.0
    text/javascript1.1
    text/javascript1.2
    text/javascript1.3
    text/javascript1.4
    text/javascript1.5
    text/jscript
    text/livescript
    text/x-ecmascript
    text/x-javascript
  )

  @xml_modes [
    "application/xhtml+xml",
    "image/svg+xml",
    "application/xml",
    "text/xml",
    "application/rss+xml",
    "application/atom+xml",
    "application/rdf+xml"
  ]

  def normalize(type) when is_binary(type) do
    if normalized_ascii?(type) do
      type
    else
      type
      |> strip_params()
      |> String.trim()
      |> String.downcase()
    end
  end

  def normalize(_type), do: "text/html"

  defp strip_params(type) do
    case :binary.match(type, ";") do
      {at, 1} -> binary_part(type, 0, at)
      :nomatch -> type
    end
  end

  defp normalized_ascii?(<<byte, rest::binary>>)
       when byte in ?!..?~ and byte != ?; and byte not in ?A..?Z,
       do: normalized_ascii?(rest)

  defp normalized_ascii?(<<>>), do: true
  defp normalized_ascii?(_type), do: false

  def html?(nil), do: false

  def html?(type) do
    type = normalize(type)

    type in ["text/html", "application/xhtml+xml"]
  end

  def css?(nil), do: false
  def css?(type), do: normalize(type) == "text/css"

  def javascript?(nil), do: false
  def javascript?(type), do: normalize(type) in @javascript

  def text?(nil), do: false
  def text?(type), do: String.starts_with?(normalize(type), "text/")

  def xhtml?(nil), do: false
  def xhtml?(type), do: normalize(type) == "application/xhtml+xml"

  def svg?(nil), do: false
  def svg?(type), do: normalize(type) == "image/svg+xml"

  def feed?(nil), do: false

  def feed?(type) do
    normalize(type) in ["application/rss+xml", "application/atom+xml", "application/rdf+xml"]
  end

  def xml?(nil), do: false
  def xml?(type), do: normalize(type) in ["application/xml", "text/xml"]

  @doc "A type that a sitemap or a feed can have."
  def control?(type), do: feed?(type) or xml?(type)

  def document_mode(nil), do: nil

  def document_mode(type) do
    case normalize(type) do
      normalized when normalized in @xml_modes -> :xml
      "text/html" -> :html
      _other -> nil
    end
  end
end

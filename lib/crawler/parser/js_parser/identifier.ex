defmodule Crawler.Parser.JsParser.Identifier do
  @moduledoc false

  alias Crawler.Parser.JsParser.StringLiteral

  @unicode_start ~r/^[\p{L}\p{Nl}]$/u
  @unicode_part ~r/^[\p{Mn}\p{Mc}\p{Nd}\p{Pc}]$/u
  # Unicode identifier properties include stability exceptions beyond these categories.
  @other_starts [0x1885, 0x1886, 0x2118, 0x212E, 0x309B, 0x309C]
  @other_parts [0x00B7, 0x0387, 0x19DA, 0x200C, 0x200D, 0x30FB, 0xFF65]
  @escape ~r/^\\u(?:[0-9a-fA-F]{4}|\{[0-9a-fA-F]+\})/

  # Returns the spelling, the name without its escapes, and the text after it.
  def take(source) do
    case span(source) do
      {:ok, size, escaped?} ->
        <<raw::binary-size(size), rest::binary>> = source
        {:ok, raw, if(escaped?, do: decode(raw, <<>>), else: raw), rest}

      :none ->
        :none
    end
  end

  # Returns the size of the spelling, and whether it has an escape.
  def span(source) do
    with {:ok, size, char} <- unit(source),
         true <- start?(char) do
      span(skip(source, size), size, escape?(source))
    else
      _ -> :none
    end
  end

  defp span(<<char, rest::binary>>, size, escaped?)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?_, ?$],
       do: span(rest, size + 1, escaped?)

  defp span(source, size, escaped?) do
    with {:ok, length, char} <- unit(source),
         true <- part?(char) do
      span(skip(source, length), size + length, escaped? or escape?(source))
    else
      _ -> {:ok, size, escaped?}
    end
  end

  defp decode(<<>>, name), do: name

  defp decode(raw, name) do
    {:ok, size, char} = unit(raw)
    decode(skip(raw, size), <<name::binary, char::utf8>>)
  end

  defp escape?(source), do: match?(<<?\\, _rest::binary>>, source)

  defp skip(source, size) do
    <<_::binary-size(size), rest::binary>> = source
    rest
  end

  defp unit(<<"\\u", _rest::binary>> = source) do
    with [{0, length}] <- Regex.run(@escape, source, return: :index),
         {:ok, <<char::utf8>>} <- StringLiteral.decode(binary_part(source, 0, length)) do
      {:ok, length, char}
    else
      _ -> :none
    end
  end

  defp unit(<<char::utf8, _rest::binary>>), do: {:ok, byte_size(<<char::utf8>>), char}
  defp unit(_source), do: :none

  defp start?(char) when char in ?a..?z or char in ?A..?Z or char in [?_, ?$], do: true
  defp start?(char) when char < 0x80, do: false

  defp start?(char) do
    char in @other_starts or (char != 0x2E2F and Regex.match?(@unicode_start, <<char::utf8>>))
  end

  defp part?(char) when char in ?0..?9, do: true

  defp part?(char) do
    start?(char) or char in @other_parts or char in 0x1369..0x1371 or
      (char >= 0x80 and Regex.match?(@unicode_part, <<char::utf8>>))
  end
end

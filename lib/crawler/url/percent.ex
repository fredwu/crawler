defmodule Crawler.URL.Percent do
  @moduledoc false

  defguardp is_hex(byte) when byte in ?0..?9 or byte in ?a..?f or byte in ?A..?F

  # Most of a URL is made of these, and they always stay as they are.
  defguardp is_plain(byte)
            when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in ~c"/-._~"

  @doc false
  def canonicalize(text, context) when is_binary(text) do
    # A growing binary has room to spare, which a result that is kept must not keep.
    text |> scan(context, <<>>, <<>>) |> :binary.copy()
  end

  def encode(text, context) when is_binary(text) and context in [:path, :query, :fragment] do
    text |> encode_bytes(context, []) |> IO.iodata_to_binary()
  end

  # Split on the first colon, then encode each part. An `@` inside the name or
  # password must not stay a second host separator.
  def userinfo(text) when is_binary(text) do
    case :binary.split(text, ":") do
      [name] -> userinfo_part(name)
      [name, password] -> userinfo_part(name) <> ":" <> userinfo_part(password)
    end
  end

  defp encode_bytes(<<>>, _context, acc), do: acc

  defp encode_bytes(<<"%", high, low, rest::binary>>, context, acc)
       when is_hex(high) and is_hex(low) do
    encode_bytes(rest, context, [acc, "%", high, low])
  end

  defp encode_bytes(<<"%", rest::binary>>, context, acc) when context in [:path, :query] do
    encode_bytes(rest, context, [acc, "%"])
  end

  defp encode_bytes(<<byte, rest::binary>>, context, acc) do
    encoded = if byte >= 0x80, do: percent(byte), else: raw_ascii(byte, context)

    encode_bytes(rest, context, [acc, encoded])
  end

  defp userinfo_part(part) do
    part |> userinfo_bytes([]) |> IO.iodata_to_binary()
  end

  defp userinfo_bytes(<<>>, acc), do: acc

  defp userinfo_bytes(<<"%", high, low, rest::binary>>, acc) when is_hex(high) and is_hex(low) do
    userinfo_bytes(rest, [acc, "%", lower_hex_digit(high), lower_hex_digit(low)])
  end

  defp userinfo_bytes(<<byte, rest::binary>>, acc) do
    encoded = if userinfo_literal?(byte), do: <<byte>>, else: percent(byte)
    userinfo_bytes(rest, [acc, encoded])
  end

  defp scan(<<byte, rest::binary>>, context, <<>>, acc) when is_plain(byte),
    do: scan(rest, context, <<>>, <<acc::binary, byte>>)

  defp scan(<<>>, _context, pending, acc), do: emit(pending, acc)

  defp scan(<<"%", high, low, rest::binary>>, context, pending, acc)
       when is_hex(high) and is_hex(low) do
    byte = hex_byte(high, low)

    if preserve_escape?(byte, context) do
      acc = emit(pending, acc)
      acc = <<acc::binary, "%", lower_hex_digit(high), lower_hex_digit(low)>>
      scan(rest, context, <<>>, acc)
    else
      scan(rest, context, <<pending::binary, byte>>, acc)
    end
  end

  defp scan(<<"%", rest::binary>>, context, pending, acc) when context in [:path, :query] do
    scan(rest, context, <<>>, <<emit(pending, acc)::binary, "%">>)
  end

  defp scan(<<byte, rest::binary>>, context, pending, acc) when byte < 0x80 do
    acc = emit(pending, acc)
    scan(rest, context, <<>>, <<acc::binary, raw_ascii(byte, context)::binary>>)
  end

  defp scan(binary, context, pending, acc) do
    {encoded, rest} = take_encoded(binary)
    scan(rest, context, <<>>, <<emit(pending, acc)::binary, encoded::binary>>)
  end

  defp emit(<<>>, acc), do: acc

  defp emit(<<byte, rest::binary>>, acc) when byte < 0x80 do
    emit(rest, <<acc::binary, emit_ascii(byte)::binary>>)
  end

  defp emit(bytes, acc) do
    {encoded, rest} = take_encoded(bytes)
    emit(rest, <<acc::binary, encoded::binary>>)
  end

  # A whole character stays as it is.
  defp take_encoded(<<byte, rest::binary>> = bytes) do
    case take_utf8(bytes) do
      {:ok, char, rest} -> {char, rest}
      :error -> {percent(byte), rest}
    end
  end

  defp raw_ascii(byte, context) do
    cond do
      literal?(byte, context) -> <<byte>>
      encode_ascii?(byte, context) or not URI.char_unescaped?(byte) -> percent(byte)
      true -> <<byte>>
    end
  end

  # A browser leaves these characters written as themselves. Their `%HH` form
  # is a different page, so it is kept as an escape too.
  defp literal?(?|, :path), do: true
  defp literal?(byte, :query), do: byte in ~c"`{}|\\^"
  defp literal?(_byte, _context), do: false

  defp preserve_escape?(?., _context), do: true
  defp preserve_escape?(byte, context), do: literal?(byte, context)

  defp encode_ascii?(byte, _context) when byte <= 0x20 or byte == 0x7F, do: true
  defp encode_ascii?(byte, :path), do: byte in ~c"\"#<>?^`{}"
  defp encode_ascii?(byte, :query), do: byte in ~c"\"#<>'"
  defp encode_ascii?(byte, :fragment), do: byte in ~c"\"'`\\()&${}<>#%"

  defp userinfo_literal?(?%), do: true

  defp userinfo_literal?(byte) do
    URI.char_unreserved?(byte) or byte in ~c"!$&'()*+,"
  end

  defp emit_ascii(byte) do
    if unreserved?(byte), do: <<byte>>, else: percent(byte)
  end

  defp unreserved?(byte) do
    byte in ?A..?Z or byte in ?a..?z or byte in ?0..?9 or byte in ~c"-._~"
  end

  defp percent(byte), do: "%" <> Base.encode16(<<byte>>, case: :lower)

  defp take_utf8(<<lead, _rest::binary>> = binary) do
    length = utf8_length(lead)

    if length > 1 and byte_size(binary) >= length do
      <<slice::binary-size(length), rest::binary>> = binary
      if utf8?(slice), do: {:ok, slice, rest}, else: :error
    else
      :error
    end
  end

  defp utf8_length(lead) when lead in 0xC2..0xDF, do: 2
  defp utf8_length(lead) when lead in 0xE0..0xEF, do: 3
  defp utf8_length(lead) when lead in 0xF0..0xF4, do: 4
  defp utf8_length(_lead), do: 0

  defp utf8?(slice), do: is_binary(:unicode.characters_to_binary(slice, :utf8))

  defp hex_byte(high, low), do: hex_value(high) * 16 + hex_value(low)

  defp hex_value(byte) when byte in ?0..?9, do: byte - ?0
  defp hex_value(byte) when byte in ?a..?f, do: byte - ?a + 10
  defp hex_value(byte) when byte in ?A..?F, do: byte - ?A + 10

  defp lower_hex_digit(byte) when byte in ?A..?F, do: byte + 32
  defp lower_hex_digit(byte), do: byte
end

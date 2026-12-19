defmodule Crawler.Sitemap.Document.Entities do
  @moduledoc false

  def decode(text) when is_binary(text) do
    case :binary.match(text, "&") do
      :nomatch -> text
      {pos, 1} -> text |> decode_from(pos, []) |> IO.iodata_to_binary()
    end
  end

  defp decode_from(text, pos, acc) do
    acc = if pos > 0, do: [binary_part(text, 0, pos) | acc], else: acc
    rest = drop(text, pos + 1)
    {replacement, tail} = decode_entity(rest)
    acc = [replacement | acc]

    case :binary.match(tail, "&") do
      :nomatch -> Enum.reverse([tail | acc])
      {next_pos, 1} -> decode_from(tail, next_pos, acc)
    end
  end

  defp decode_entity(<<"amp;", tail::binary>>), do: {"&", tail}
  defp decode_entity(<<"lt;", tail::binary>>), do: {"<", tail}
  defp decode_entity(<<"gt;", tail::binary>>), do: {">", tail}
  defp decode_entity(<<"quot;", tail::binary>>), do: {"\"", tail}
  defp decode_entity(<<"apos;", tail::binary>>), do: {"'", tail}

  defp decode_entity(<<"#x", after_x::binary>> = rest),
    do: decode_numeric(after_x, rest, 16)

  defp decode_entity(<<"#X", after_x::binary>> = rest),
    do: decode_numeric(after_x, rest, 16)

  defp decode_entity(<<"#", after_hash::binary>> = rest),
    do: decode_numeric(after_hash, rest, 10)

  defp decode_entity(rest), do: {"&", rest}

  defp decode_numeric(body, fallback, 10) do
    case scan_decimal(body, 0) do
      {:ok, count, tail} ->
        codepoint = body |> binary_part(0, count) |> bounded_integer(10)
        {codepoint_char(codepoint), tail}

      :error ->
        {"&", fallback}
    end
  end

  defp decode_numeric(body, fallback, 16) do
    case scan_hex(body, 0) do
      {:ok, count, tail} ->
        codepoint = body |> binary_part(0, count) |> bounded_integer(16)
        {codepoint_char(codepoint), tail}

      :error ->
        {"&", fallback}
    end
  end

  defp scan_decimal(<<c, rest::binary>>, count) when c in ?0..?9,
    do: scan_decimal(rest, count + 1)

  defp scan_decimal(<<";", tail::binary>>, count) when count > 0,
    do: {:ok, count, tail}

  defp scan_decimal(_rest, _count), do: :error

  defp scan_hex(<<c, rest::binary>>, count)
       when c in ?0..?9 or c in ?A..?F or c in ?a..?f,
       do: scan_hex(rest, count + 1)

  defp scan_hex(<<";", tail::binary>>, count) when count > 0,
    do: {:ok, count, tail}

  defp scan_hex(_rest, _count), do: :error

  defp bounded_integer(text, radix) do
    digits = trim_zeros(text)

    cond do
      digits == "" -> 0
      byte_size(digits) > 8 -> -1
      true -> String.to_integer(digits, radix)
    end
  end

  defp trim_zeros(<<"0", rest::binary>>), do: trim_zeros(rest)
  defp trim_zeros(rest), do: rest

  defp codepoint_char(codepoint) when codepoint in 0..0xD7FF, do: <<codepoint::utf8>>
  defp codepoint_char(codepoint) when codepoint in 0xE000..0x10FFFF, do: <<codepoint::utf8>>
  defp codepoint_char(_codepoint), do: ""

  defp drop(body, n) do
    <<_::binary-size(^n), rest::binary>> = body
    rest
  end
end

defmodule Crawler.Parser.CssParser.Identifier do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.CssParser.Buffer

  defguardp name_byte(byte)
            when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in [?_, ?-] or
                   byte >= 128

  defguardp hex_byte(byte) when byte in ?0..?9 or byte in ?a..?f or byte in ?A..?F

  @doc """
  Returns the name at the start of the text, the rest, and the bytes of a name that
  is beside the heap. Those bytes are charged, and the caller refunds them. A name
  without an escape is a part of the text.
  """
  def take(body, budget) do
    {nil, rest, escaped?} = read(body, nil, false)
    size = byte_size(body) - byte_size(rest)

    if escaped? do
      scratch = Buffer.escaped_bytes(size)
      budget = take!(Budget.reserve(budget, scratch))
      {name, _rest, true} = read(body, <<>>, false)
      name = :binary.copy(name)
      kept = Budget.binary_bytes(byte_size(name))
      {name, rest, kept, take!(Budget.settle(budget, scratch, kept))}
    else
      {binary_part(body, 0, size), rest, 0, budget}
    end
  end

  defp read(<<byte, rest::binary>>, name, escaped?) when name_byte(byte),
    do: read(rest, Buffer.put(name, byte), escaped?)

  defp read(<<"\\", _rest::binary>> = body, name, _escaped?) do
    {decoded, rest} = decode_escape(body)
    read(rest, Buffer.put(name, decoded), true)
  end

  defp read(rest, name, escaped?), do: {name, rest, escaped?}

  defp take!({:ok, budget}), do: budget
  defp take!({:error, reason}), do: throw({:css_budget, reason})

  @doc false
  def decode_escape(<<"\\", rest::binary>>) do
    case hex_digits(rest, 0, 0) do
      {value, count, tail} when count > 0 ->
        {codepoint(value), skip_space(tail)}

      _ ->
        escaped_character(rest)
    end
  end

  defp hex_digits(<<byte, rest::binary>>, value, count) when count < 6 and hex_byte(byte) do
    hex_digits(rest, value * 16 + hex_value(byte), count + 1)
  end

  defp hex_digits(rest, value, count), do: {value, count, rest}

  defp hex_value(byte) when byte in ?0..?9, do: byte - ?0
  defp hex_value(byte) when byte in ?a..?f, do: byte - ?a + 10
  defp hex_value(byte), do: byte - ?A + 10

  defp skip_space(<<"\r\n", rest::binary>>), do: rest
  defp skip_space(<<byte, rest::binary>>) when byte in [?\s, ?\t, ?\n, ?\r, ?\f], do: rest
  defp skip_space(rest), do: rest

  defp codepoint(value) when value > 0 and value <= 0x10FFFF and value not in 0xD800..0xDFFF,
    do: <<value::utf8>>

  defp codepoint(_value), do: <<0xFFFD::utf8>>

  defp escaped_character(<<char, _rest::binary>> = rest) when char in [?\n, ?\r, ?\f],
    do: {"\\", rest}

  defp escaped_character(<<char::utf8, rest::binary>>), do: {<<char::utf8>>, rest}
  defp escaped_character(<<byte, rest::binary>>), do: {<<byte>>, rest}
  defp escaped_character(<<>>), do: {"\\", ""}
end

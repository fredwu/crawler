defmodule Crawler.Parser.CssParser.Buffer do
  @moduledoc false

  # Reads the value of a token: first its size, and then its text only when an
  # escape changes it. A text grows by doubling, and the block that it leaves can
  # still be there. A decoded escape has at most 1.5 times its source bytes, or
  # three bytes for one that ends the source.

  alias Crawler.Analysis.Budget

  @doc """
  Runs `read` without a text, and again with a text when it met an escape. `read`
  returns `{text, rest, escaped?, result}`. The returned value is a new binary,
  and its bytes are reserved as scratch.
  """
  def read(body, budget, read) do
    {nil, rest, escaped?, result} = read.(nil)
    length = byte_size(body) - byte_size(rest)

    if escaped? do
      capacity = escaped_bytes(length)
      budget = take!(Budget.reserve(budget, capacity))
      {text, _rest, _escaped?, _result} = read.(<<>>)
      value = :binary.copy(text)
      unused = capacity - Budget.heap_binary(byte_size(value))
      {value, rest, result, take!(Budget.release(budget, unused))}
    else
      budget = take!(Budget.reserve(budget, Budget.heap_binary(length)))
      {body |> binary_part(0, length) |> :binary.copy(), rest, result, budget}
    end
  end

  @doc "Budget bytes to decode `length` bytes with escapes to a new binary."
  def escaped_bytes(length), do: 8 * length + 512 + Budget.heap_binary(max(64, 2 * length + 3))

  def put(nil, _part), do: nil
  def put(text, byte) when is_integer(byte), do: <<text::binary, byte>>
  def put(text, part), do: <<text::binary, part::binary>>

  defp take!({:ok, budget}), do: budget
  defp take!({:error, reason}), do: throw({:css_budget, reason})
end

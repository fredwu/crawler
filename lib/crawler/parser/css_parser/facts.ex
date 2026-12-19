defmodule Crawler.Parser.CssParser.Facts do
  @moduledoc false

  # The facts of one kind of a stylesheet, in source order in one binary. The terms of
  # a large stylesheet are some hundred thousand, and a measure visits each of them.
  # A fact starts with the heap words and the other bytes that its term takes.

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.CssParser.Value

  # A fact with its cells, and the frames that write and read one in another.
  @words %{binding: 14, use: 14, alias: 28, registration: 14}
  @fixed %{token: 13, binding: 16, use: 9, alias: 5, registration: 6}

  @header 8
  @kinds [:url, :font, :import]
  @quotes ["", "\"", "'"]
  @closed [nil, false, true]

  @doc "The heap words of a fact, beside its name or value and the facts in it."
  def words(:token), do: Value.token_words()
  def words(kind), do: Map.fetch!(@words, kind)

  @doc "The bytes that a fact takes while its binary grows, and at its end."
  def packed_bytes(kind, fact) do
    {_words, _bytes, size} = measure(kind, fact, {0, 0, 0})
    3 * (@header + size)
  end

  @doc "Appends a `:token`, a `:binding`, a `:use`, or a `:registration`."
  def put(facts, kind, fact) do
    {words, bytes, _size} = measure(kind, fact, {0, 0, 0})
    write(<<facts::binary, words::32, bytes::32>>, kind, fact)
  end

  @doc "The heap words and the other bytes that the first fact takes as a term."
  def cost(<<words::32, bytes::32, _rest::binary>>), do: {words, bytes}

  @doc "The first fact, and the rest."
  def next(<<_cost::binary-size(@header), fact::binary>>, kind), do: read(kind, fact)

  def stream(facts, kind), do: Stream.unfold(facts, &if(&1 != <<>>, do: next(&1, kind)))

  @doc "The number of `:token` facts, and the heap words and the other bytes of their values."
  def values(facts, sum \\ {0, 0, 0})
  def values(<<>>, sum), do: sum

  def values(<<_before::binary-size(@header + 9), size::32, rest::binary>>, sum) do
    <<_value::binary-size(size), rest::binary>> = rest
    {count, words, bytes} = sum
    words = words + Budget.binary_words(size)
    values(rest, {count + 1, words, bytes + Budget.binary_bytes(size)})
  end

  defp measure(:token, %{value: value}, sum), do: add(sum, :token, value)

  defp measure(:registration, %{name: name, initial: nil}, sum), do: add(sum, :registration, name)

  defp measure(:registration, %{name: name, initial: token}, sum),
    do: measure(:token, token, add(sum, :registration, name))

  defp measure(:binding, %{name: name} = binding, sum),
    do: measure_values(binding, add(sum, :binding, name))

  defp measure(kind, %{name: name, fallback: nil}, sum), do: add(sum, kind, name)

  defp measure(kind, %{name: name, fallback: fallback}, sum) do
    {words, bytes, size} = measure_values(fallback, add(sum, kind, name))
    {words, bytes, size + 8}
  end

  defp measure_values(%{urls: urls, aliases: aliases}, sum),
    do: measure_all(:alias, aliases, measure_all(:token, urls, sum))

  defp measure_all(kind, [fact | facts], sum),
    do: measure_all(kind, facts, measure(kind, fact, sum))

  defp measure_all(_kind, [], sum), do: sum

  defp add({words, bytes, size}, kind, text) do
    length = byte_size(text)

    {
      words + words(kind) + Budget.binary_words(length),
      bytes + Budget.binary_bytes(length),
      size + Map.fetch!(@fixed, kind) + length
    }
  end

  defp write(facts, :token, token) do
    flags = index(@kinds, token.kind) + 4 * index(@closed, Map.get(token, :closed?))

    <<facts::binary, flags + 16 * index(@quotes, token.quote), token.start::32, token.length::32,
      byte_size(token.value)::32, token.value::binary>>
  end

  defp write(facts, :registration, %{name: name, syntax_url?: syntax_url?, initial: initial}) do
    facts =
      <<facts::binary, byte_size(name)::32, name::binary, index(@closed, syntax_url?),
        if(initial, do: 1, else: 0)>>

    if initial, do: write(facts, :token, initial), else: facts
  end

  defp write(facts, :binding, %{name: name, rule_id: rule} = binding),
    do: write_values(<<facts::binary, byte_size(name)::32, name::binary, rule::32>>, binding)

  defp write(facts, :use, %{name: name, rule_id: rule, fallback: fallback}),
    do: write_fallback(<<facts::binary, byte_size(name)::32, name::binary, rule::32>>, fallback)

  defp write(facts, :alias, %{name: name, fallback: fallback}),
    do: write_fallback(<<facts::binary, byte_size(name)::32, name::binary>>, fallback)

  defp write_fallback(facts, nil), do: <<facts::binary, 0>>
  defp write_fallback(facts, fallback), do: write_values(<<facts::binary, 1>>, fallback)

  defp write_values(facts, %{urls: urls, aliases: aliases}) do
    facts = write_all(<<facts::binary, length(urls)::32>>, :token, urls)
    write_all(<<facts::binary, length(aliases)::32>>, :alias, aliases)
  end

  defp write_all(facts, kind, [fact | rest]), do: write_all(write(facts, kind, fact), kind, rest)
  defp write_all(facts, _kind, []), do: facts

  # A copy of the text does not keep the facts, nor counts their size in a measure.
  defp read(
         :token,
         <<flags, start::32, length::32, size::32, value::binary-size(size), rest::binary>>
       ) do
    token = %{
      start: start,
      length: length,
      value: :binary.copy(value),
      quote: Enum.at(@quotes, div(flags, 16)),
      kind: Enum.at(@kinds, rem(flags, 4))
    }

    case Enum.at(@closed, rem(div(flags, 4), 4)) do
      nil -> {token, rest}
      closed? -> {Map.put(token, :closed?, closed?), rest}
    end
  end

  defp read(kind, <<size::32, name::binary-size(size), rest::binary>>),
    do: read_named(kind, :binary.copy(name), rest)

  defp read_named(:registration, name, <<syntax, initial, rest::binary>>) do
    {initial, rest} = if initial == 1, do: read(:token, rest), else: {nil, rest}
    {%{name: name, syntax_url?: Enum.at(@closed, syntax), initial: initial}, rest}
  end

  defp read_named(:binding, name, <<rule::32, rest::binary>>) do
    {values, rest} = read_values(rest)
    {%{name: name, urls: values.urls, aliases: values.aliases, rule_id: rule}, rest}
  end

  defp read_named(:use, name, <<rule::32, rest::binary>>) do
    {fallback, rest} = read_fallback(rest)
    {%{name: name, fallback: fallback, rule_id: rule}, rest}
  end

  defp read_named(:alias, name, rest) do
    {fallback, rest} = read_fallback(rest)
    {%{name: name, fallback: fallback}, rest}
  end

  defp read_fallback(<<0, rest::binary>>), do: {nil, rest}
  defp read_fallback(<<1, rest::binary>>), do: read_values(rest)

  defp read_values(<<count::32, rest::binary>>) do
    {urls, <<count::32, rest::binary>>} = read_all(:token, count, rest, [])
    {aliases, rest} = read_all(:alias, count, rest, [])
    {%{urls: urls, aliases: aliases}, rest}
  end

  defp read_all(_kind, 0, rest, facts), do: {Enum.reverse(facts), rest}

  defp read_all(kind, count, rest, facts) do
    {fact, rest} = read(kind, rest)
    read_all(kind, count - 1, rest, [fact | facts])
  end

  defp index(values, value), do: Enum.find_index(values, &(&1 == value))
end

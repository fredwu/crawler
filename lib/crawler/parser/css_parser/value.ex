defmodule Crawler.Parser.CssParser.Value do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.CssParser.Buffer
  alias Crawler.Parser.CssParser.Identifier

  @entity_quote ~r/^&(?:quot|apos|#0*(?:34|39)|#x0*(?:22|27));/i
  @double_quote ~r/^&(?:quot|#0*34|#x0*22);$/i

  defguardp non_printable(byte) when byte in 0..8 or byte == 11 or byte in 14..31 or byte == 127

  def quote_info(<<char, _rest::binary>>) when char in [?", ?'], do: {char, 1, <<char>>}
  def quote_info(_body), do: nil

  def source_quote(<<char, _rest::binary>>) when char in [?", ?'], do: <<char>>

  def source_quote(body) do
    case Regex.run(@entity_quote, body) do
      [entity] ->
        char = if Regex.match?(@double_quote, entity), do: ?", else: ?'
        normalized_quote(entity, char)

      nil ->
        ""
    end
  end

  # The map of a token, its cells, and its entry in a set of the tokens.
  @token_words 24

  def token_words, do: @token_words

  @doc "Budget bytes of a token with its value."
  def token_bytes(%{value: value}),
    do: Budget.heap(@token_words) + Budget.heap_binary(byte_size(value))

  # A reader counts a fact, and returns its token with its bytes reserved. The
  # caller releases them when it has kept or dropped the token.
  def quoted(body, offset, budget) do
    budget = token_budget(budget)
    {char, length, normalized} = quote_info(body)
    content = drop(body, length)
    {value, rest, closed?, budget} = Buffer.read(content, budget, &string(content, char, &1))
    tail = if closed?, do: drop(rest, length), else: rest
    consumed = byte_size(body) - byte_size(tail)
    token = Map.put(token(offset, consumed, value, normalized), :closed?, closed?)
    {token, tail, offset + consumed, closed? or tail == "", budget}
  end

  def bare(body, offset, budget) do
    budget = token_budget(budget)
    {value, tail, _valid?, budget} = Buffer.read(body, budget, &unquoted(body, :candidate, &1))
    consumed = byte_size(body) - byte_size(tail)
    {token(offset, consumed, value, ""), tail, offset + consumed, budget}
  end

  def url(body, offset, budget, comments \\ []) do
    {body, offset} = whitespace(body, offset)
    quoted? = quote_info(body) != nil

    {token, tail, finish, valid?, budget} =
      if quoted? do
        quoted(body, offset, budget)
      else
        budget = token_budget(budget)
        {value, tail, valid?, budget} = Buffer.read(body, budget, &unquoted(body, :url, &1))
        length = byte_size(body) - byte_size(tail)
        {token(offset, length, value, ""), tail, offset + length, valid?, budget}
      end

    complete_url(token, tail, finish, valid?, quoted?, comments, budget)
  end

  defp complete_url(token, tail, finish, true, quoted?, comments, budget) do
    {tail, finish, comments, budget} =
      if quoted? do
        trivia(tail, finish, budget, comments)
      else
        {tail, finish} = whitespace(tail, finish)
        {tail, finish, comments, budget}
      end

    case tail do
      <<")", rest::binary>> ->
        {token, rest, finish + 1, comments, budget}

      "" ->
        {token, "", finish, comments, budget}

      _ ->
        discard_url(token, tail, finish, comments, budget)
    end
  end

  defp complete_url(token, tail, finish, false, _quoted?, comments, budget),
    do: discard_url(token, tail, finish, comments, budget)

  defp discard_url(token, tail, finish, comments, budget) do
    rest = bad_url(tail)
    budget = take!(Budget.release(budget, token_bytes(token)))
    {nil, rest, finish + byte_size(tail) - byte_size(rest), comments, budget}
  end

  # The span of a comment with its cell.
  @comment_words 8

  def trivia(body, offset, budget, comments \\ [])

  def trivia(<<"/*", rest::binary>>, offset, budget, comments) do
    budget = take!(Budget.grow(budget, @comment_words, 0, facts: 1))

    length = comment_length(rest) + 2
    trivia(drop(rest, length - 2), offset + length, budget, [{offset, length} | comments])
  end

  def trivia(<<byte, rest::binary>>, offset, budget, comments)
      when byte in [?\s, ?\t, ?\n, ?\r, ?\f] do
    trivia(rest, offset + 1, budget, comments)
  end

  def trivia(body, offset, budget, comments), do: {body, offset, comments, budget}

  defp whitespace(<<byte, rest::binary>>, offset) when byte in [?\s, ?\t, ?\n, ?\r, ?\f] do
    whitespace(rest, offset + 1)
  end

  defp whitespace(body, offset), do: {body, offset}

  defp string(body, quote, text, escaped? \\ false)

  defp string(<<>>, _quote, text, escaped?), do: {text, "", escaped?, false}
  defp string(<<"\\">>, _quote, text, _escaped?), do: {text, "", true, false}

  defp string(<<"\\\r\n", rest::binary>>, quote, text, _escaped?),
    do: string(rest, quote, text, true)

  defp string(<<"\\", byte, rest::binary>>, quote, text, _escaped?) when byte in [?\n, ?\r, ?\f],
    do: string(rest, quote, text, true)

  defp string(<<"\\", _rest::binary>> = body, quote, text, _escaped?) do
    {decoded, rest} = Identifier.decode_escape(body)
    string(rest, quote, Buffer.put(text, decoded), true)
  end

  defp string(<<byte, _rest::binary>> = body, _quote, text, escaped?)
       when byte in [?\n, ?\r, ?\f],
       do: {text, body, escaped?, false}

  defp string(<<quote, _rest::binary>> = body, quote, text, escaped?),
    do: {text, body, escaped?, true}

  defp string(<<byte, rest::binary>>, quote, text, escaped?),
    do: string(rest, quote, Buffer.put(text, byte), escaped?)

  defp unquoted(body, kind, text, escaped? \\ false)

  defp unquoted(<<>>, _kind, text, escaped?), do: {text, "", escaped?, true}

  defp unquoted(<<"\\">>, :url, text, _escaped?),
    do: {Buffer.put(text, <<0xFFFD::utf8>>), "", true, true}

  defp unquoted(<<"\\", byte, _rest::binary>> = body, :url, text, escaped?)
       when byte in [?\n, ?\r, ?\f],
       do: {text, body, escaped?, false}

  defp unquoted(<<byte, _rest::binary>> = body, :url, text, escaped?)
       when byte in [?", ?', ?(] or non_printable(byte),
       do: {text, body, escaped?, false}

  defp unquoted(<<"\\", _rest::binary>> = body, kind, text, _escaped?) do
    {decoded, rest} = Identifier.decode_escape(body)
    unquoted(rest, kind, Buffer.put(text, decoded), true)
  end

  defp unquoted(<<byte, _rest::binary>> = body, _kind, text, escaped?)
       when byte in [?\s, ?\t, ?\n, ?\r, ?\f, ?)],
       do: {text, body, escaped?, true}

  defp unquoted(<<byte, _rest::binary>> = body, :candidate, text, escaped?)
       when byte in [?\,, ?(],
       do: {text, body, escaped?, true}

  defp unquoted(<<byte, rest::binary>>, kind, text, escaped?),
    do: unquoted(rest, kind, Buffer.put(text, byte), escaped?)

  defp bad_url(<<>>), do: ""
  defp bad_url(<<")", rest::binary>>), do: rest

  defp bad_url(<<"\\", byte, rest::binary>>) when byte in [?\n, ?\r, ?\f],
    do: bad_url(rest)

  defp bad_url(<<"\\", _rest::binary>> = body) do
    {_decoded, rest} = Identifier.decode_escape(body)
    bad_url(rest)
  end

  defp bad_url(<<_byte, rest::binary>>), do: bad_url(rest)

  defp token(start, length, value, quote) do
    %{start: start, length: length, value: value, quote: quote}
  end

  defp normalized_quote(entity, char) do
    cond do
      String.contains?(String.downcase(entity), "#x") ->
        if char == ?", do: "&#x22;", else: "&#x27;"

      String.contains?(entity, "#") ->
        if char == ?", do: "&#34;", else: "&#39;"

      true ->
        entity
    end
  end

  defp comment_length(body) do
    case :binary.match(body, "*/") do
      {start, length} -> start + length
      :nomatch -> byte_size(body)
    end
  end

  defp token_budget(budget) do
    budget = take!(Budget.count(budget, :facts))
    take!(Budget.reserve(budget, Budget.heap(@token_words)))
  end

  defp take!({:ok, budget}), do: budget
  defp take!({:error, reason}), do: throw({:css_budget, reason})
  defp drop(body, length), do: binary_part(body, length, byte_size(body) - length)
end

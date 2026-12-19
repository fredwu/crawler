defmodule Crawler.ImportMap.JSON do
  @moduledoc false

  alias Crawler.Analysis.Budget

  @max_input_bytes 10_485_760
  @max_depth 128
  @max_tokens 100_000
  @max_string_bytes 1_048_576
  @max_number_bytes 1_024
  @number_scratch_per_byte 16

  # The words of kept values, with the cells of their lists: a string and its span,
  # which is a part of the source without escapes, an object, a pair with its key,
  # and an item.
  @string_words 13
  @object_words 8
  @pair_words 13
  @item_words 4
  # What the search for duplicate keys holds for each pair, and an open container.
  @collapse_words 16
  @frame_words 40

  # The members that manifests, speculation rules, and source maps read.
  @read_members ~w(start_url icons screenshots shortcuts url src prefetch prerender relative_to
                   source urls version sections map sourceRoot sources)
  # Of the contents of sources, only the types are read.
  @type_members ~w(sourcesContent)
  @skipped_string {:str, "", 0, 0}

  @doc """
  Decodes a text. Strings have their spans, and those without escapes are parts of
  `input`. With `:read`, values that no control document reads are checked, and
  left out. A limit reports the first exhausted budget; the remaining input is not
  validated.
  """
  def decode_located_result(input, %Budget{} = entry, keep \\ :all) when keep in [:all, :read] do
    case parse(input, entry, keep) do
      {:ok, _decoded, _budget} = result ->
        result

      {:error, reason, budget} ->
        {:ok, budget} = Budget.release(budget, budget.scratch - entry.scratch)
        {:ok, budget} = Budget.shrink(budget, Budget.growth(budget, entry))
        {:error, reason, budget}
    end
  end

  defp parse(input, budget, keep)
       when is_binary(input) and byte_size(input) <= @max_input_bytes do
    size = byte_size(input)

    case value(skip(strip_bom(input)), size, 0, @max_tokens, budget, keep) do
      {:ok, decoded, rest, _tokens, budget} ->
        if skip(rest) == "", do: {:ok, decoded, budget}, else: {:error, :invalid_json, budget}

      {:error, _reason, _budget} = error ->
        error
    end
  end

  defp parse(input, budget, _keep) when is_binary(input),
    do: {:error, {:limit, :max_input_bytes}, budget}

  defp parse(_input, budget, _keep), do: {:error, :invalid_json, budget}

  # JSON objects keep the last duplicate key. The first key stays in place.
  defp collapse_pairs(pairs) do
    {keys, values} =
      Enum.reduce(pairs, {[], %{}}, fn {key, value}, {keys, values} ->
        keys = if Map.has_key?(values, key), do: keys, else: [key | keys]
        {keys, Map.put(values, key, value)}
      end)

    keys |> Enum.reverse() |> Enum.map(fn key -> {key, Map.fetch!(values, key)} end)
  end

  defp strip_bom(<<"\uFEFF", rest::binary>>), do: rest
  defp strip_bom(input), do: input

  defp value(_input, _size, _depth, tokens, budget, _keep) when tokens <= 0,
    do: {:error, {:limit, :max_tokens}, budget}

  defp value(<<char, _::binary>>, _size, depth, _tokens, budget, _keep)
       when char in ~c"{[" and depth >= @max_depth,
       do: {:error, {:limit, :max_depth}, budget}

  defp value(input, size, depth, tokens, budget, keep) do
    with {:ok, budget} <- count(budget),
         do: parse_value(input, size, depth, tokens - 1, budget, keep)
  end

  defp parse_value(<<?", _::binary>> = input, size, _depth, tokens, budget, keep) do
    start = size - byte_size(input)
    kept? = keep in [:all, :read]

    with {:ok, budget} <- grow(budget, if(kept?, do: @string_words, else: 0)),
         {:ok, value, rest, budget} <- take_string(input, budget, kept?) do
      value =
        if kept?,
          do: {:str, value, start, byte_size(input) - byte_size(rest)},
          else: @skipped_string

      {:ok, value, rest, tokens, budget}
    end
  end

  defp parse_value(<<"{", rest::binary>>, size, depth, tokens, budget, keep) do
    with {:ok, budget} <- reserve(budget, Budget.heap(@frame_words)),
         {:ok, budget} <- grow(budget, if(kept?(keep), do: @object_words, else: 0)) do
      result =
        case skip(rest) do
          <<"}", rest::binary>> -> {:ok, {:object, []}, rest, tokens, budget}
          rest -> object(rest, size, depth + 1, tokens, budget, keep, [], 0)
        end

      release_frame(result)
    end
  end

  defp parse_value(<<"[", rest::binary>>, size, depth, tokens, budget, keep) do
    # A control document that is a list has nothing to read.
    keep = if keep == :read and depth == 0, do: :skip, else: keep

    with {:ok, budget} <- reserve(budget, Budget.heap(@frame_words)) do
      result =
        case skip(rest) do
          <<"]", rest::binary>> -> {:ok, [], rest, tokens, budget}
          rest -> array(rest, size, depth + 1, tokens, budget, keep, [])
        end

      release_frame(result)
    end
  end

  defp parse_value(<<"null", rest::binary>>, _size, _depth, tokens, budget, _keep),
    do: {:ok, nil, rest, tokens, budget}

  defp parse_value(<<"true", rest::binary>>, _size, _depth, tokens, budget, _keep),
    do: {:ok, true, rest, tokens, budget}

  defp parse_value(<<"false", rest::binary>>, _size, _depth, tokens, budget, _keep),
    do: {:ok, false, rest, tokens, budget}

  defp parse_value(<<char, _::binary>> = input, _size, _depth, tokens, budget, keep)
       when char in ~c"-0123456789" do
    with {:ok, value, rest, budget} <- number(input, budget, keep) do
      {:ok, value, rest, tokens, budget}
    end
  end

  defp parse_value(_input, _size, _depth, _tokens, budget, _keep),
    do: {:error, :invalid_json, budget}

  defp object(input, size, depth, tokens, budget, keep, acc, kept) when tokens > 0 do
    with {:ok, budget} <- count(budget),
         {:ok, pair} <- grow(budget, if(kept?(keep), do: @pair_words, else: 0)),
         {:ok, key, rest, pair} <- take_string(input, pair, kept?(keep)),
         {:ok, rest, pair} <- object_value_input(rest, pair),
         member = member(keep, key),
         {:ok, pairs, rest, tokens, budget} <-
           pair_value(member, key, skip(rest), size, depth, tokens - 1, pair, budget) do
      acc = pairs ++ acc
      kept = kept + length(pairs)

      case skip(rest) do
        <<",", rest::binary>> ->
          object(skip(rest), size, depth, tokens, budget, keep, acc, kept)

        <<"}", rest::binary>> ->
          with {:ok, pairs, budget} <- collapse(acc, kept, budget),
               do: {:ok, {:object, pairs}, rest, tokens, budget}

        _ ->
          {:error, :invalid_json, budget}
      end
    end
  end

  defp object(_input, _size, _depth, _tokens, budget, _keep, _acc, _kept),
    do: {:error, {:limit, :max_tokens}, budget}

  defp kept?(keep), do: keep in [:all, :read]

  defp member(:all, _key), do: :all
  defp member(:read, key) when key in @read_members, do: :read
  defp member(:read, key) when key in @type_members, do: :types
  defp member(_keep, _key), do: :skip

  # A member that is left out holds no key while its value is read.
  defp pair_value(:skip, _key, input, size, depth, tokens, pair, budget) do
    with {:ok, budget} <- Budget.shrink(pair, Budget.growth(pair, budget)),
         {:ok, _skipped, rest, tokens, budget} <-
           value(input, size, depth, tokens, budget, :skip),
         do: {:ok, [], rest, tokens, budget}
  end

  defp pair_value(member, key, input, size, depth, tokens, pair, _budget) do
    with {:ok, decoded, rest, tokens, budget} <- value(input, size, depth, tokens, pair, member),
         do: {:ok, [{key, decoded}], rest, tokens, budget}
  end

  defp object_value_input(rest, budget) do
    case skip(rest) do
      <<":", rest::binary>> -> {:ok, rest, budget}
      _ -> {:error, :invalid_json, budget}
    end
  end

  defp collapse(pairs, count, budget) when count < 2, do: {:ok, pairs, budget}

  defp collapse(pairs, count, budget) do
    scratch = Budget.heap(@collapse_words, count)

    with {:ok, budget} <- reserve(budget, scratch) do
      pairs = pairs |> Enum.reverse() |> collapse_pairs()
      with {:ok, budget} <- release(budget, scratch), do: {:ok, pairs, budget}
    end
  end

  defp array(input, size, depth, tokens, budget, keep, acc) do
    with {:ok, budget} <- grow(budget, if(keep == :skip, do: 0, else: @item_words)),
         {:ok, decoded, rest, tokens, budget} <-
           value(input, size, depth, tokens, budget, item(keep)) do
      acc = if keep == :skip, do: acc, else: [decoded | acc]

      case skip(rest) do
        <<",", rest::binary>> ->
          array(skip(rest), size, depth, tokens, budget, keep, acc)

        <<"]", rest::binary>> ->
          {:ok, Enum.reverse(acc), rest, tokens, budget}

        _ ->
          {:error, :invalid_json, budget}
      end
    end
  end

  defp item(:types), do: :skip
  defp item(keep), do: keep

  defp release_frame({:ok, value, rest, tokens, budget}) do
    with {:ok, budget} <- release(budget, Budget.heap(@frame_words)),
         do: {:ok, value, rest, tokens, budget}
  end

  defp release_frame(error), do: error

  # The first pass checks the string and finds its end. Only a kept string with
  # escapes is read again, to a new binary.
  defp take_string(<<?", rest::binary>>, budget, kept?) do
    with {:ok, length, escaped?, budget} <-
           string(rest, 0, @max_string_bytes, false, budget) do
      <<raw::binary-size(length), ?", rest::binary>> = rest

      with {:ok, value, budget} <- string_value(raw, escaped? and kept?, budget),
           do: {:ok, value, rest, budget}
    end
  end

  defp take_string(_input, budget, _kept?), do: {:error, :invalid_json, budget}

  defp string_value(raw, false, budget), do: {:ok, raw, budget}

  # The text grows by doubling, and the block that it leaves can still be there.
  defp string_value(raw, true, budget) do
    length = byte_size(raw)
    scratch = 3 * length + 256 + Budget.heap_binary(length)

    with {:ok, budget} <- reserve(budget, scratch) do
      value = raw |> unescape(<<>>) |> :binary.copy()
      size = byte_size(value)

      with {:ok, budget} <- release(budget, scratch),
           {:ok, budget} <-
             grow(budget, Budget.binary_words(size), Budget.binary_bytes(size)),
           do: {:ok, value, budget}
    end
  end

  defp string(<<?", _rest::binary>>, length, _remaining, escaped?, budget),
    do: {:ok, length, escaped?, budget}

  defp string(<<?\\, escape, rest::binary>>, length, remaining, _escaped?, budget)
       when escape in [?", ?\\, ?/, ?b, ?f, ?n, ?r, ?t],
       do: escape(rest, 2, length, remaining, budget)

  defp string(
         <<"\\u", hex::binary-size(4), rest::binary>>,
         length,
         remaining,
         _escaped?,
         budget
       ) do
    case code_unit(hex) do
      {:ok, high} when high in 0xD800..0xDBFF ->
        surrogate_pair(rest, length + 6, remaining - 6, budget)

      {:ok, low} when low in 0xDC00..0xDFFF ->
        {:error, :invalid_json, budget}

      {:ok, _code} ->
        escape(rest, 6, length, remaining, budget)

      :error ->
        {:error, :invalid_json, budget}
    end
  end

  defp string(<<?\\, _::binary>>, _length, _remaining, _escaped?, budget),
    do: {:error, :invalid_json, budget}

  defp string(input, length, remaining, escaped?, budget) do
    with {:ok, budget} <- count(budget),
         {:ok, bytes} <- raw_string(input, 0, remaining) do
      rest = binary_part(input, bytes, byte_size(input) - bytes)
      string(rest, length + bytes, remaining - bytes, escaped?, budget)
    else
      {:error, reason} -> {:error, reason, budget}
      error -> error
    end
  end

  defp escape(_rest, consumed, _length, remaining, budget) when consumed > remaining,
    do: {:error, {:limit, :max_string_bytes}, budget}

  defp escape(rest, consumed, length, remaining, budget) do
    with {:ok, budget} <- count(budget),
         do: string(rest, length + consumed, remaining - consumed, true, budget)
  end

  defp surrogate_pair(<<"\\u", hex::binary-size(4), rest::binary>>, length, remaining, budget) do
    case code_unit(hex) do
      {:ok, low} when low in 0xDC00..0xDFFF -> escape(rest, 6, length, remaining, budget)
      _ -> {:error, :invalid_json, budget}
    end
  end

  defp surrogate_pair(_rest, _length, _remaining, budget),
    do: {:error, :invalid_json, budget}

  defp raw_string(<<char, _::binary>>, length, _remaining) when char in [?", ?\\],
    do: {:ok, length}

  defp raw_string(<<char, rest::binary>>, length, remaining) when char >= 0x20 and char < 0x80 do
    if remaining == 0,
      do: {:error, {:limit, :max_string_bytes}},
      else: raw_string(rest, length + 1, remaining - 1)
  end

  defp raw_string(<<char::utf8, rest::binary>>, length, remaining) when char >= 0x20 do
    bytes = utf8_bytes(char)

    if bytes > remaining,
      do: {:error, {:limit, :max_string_bytes}},
      else: raw_string(rest, length + bytes, remaining - bytes)
  end

  defp raw_string(_input, _length, _remaining), do: {:error, :invalid_json}

  defp unescape(<<>>, text), do: text

  defp unescape(<<"\\u", high::binary-size(4), rest::binary>>, text) do
    case {String.to_integer(high, 16), rest} do
      {high, <<"\\u", low::binary-size(4), rest::binary>>} when high in 0xD800..0xDBFF ->
        code = 0x10000 + (high - 0xD800) * 0x400 + (String.to_integer(low, 16) - 0xDC00)
        unescape(rest, <<text::binary, code::utf8>>)

      {code, rest} ->
        unescape(rest, <<text::binary, code::utf8>>)
    end
  end

  defp unescape(<<?\\, escape, rest::binary>>, text),
    do: unescape(rest, <<text::binary, unescaped(escape)>>)

  defp unescape(<<char, rest::binary>>, text), do: unescape(rest, <<text::binary, char>>)

  defp unescaped(?b), do: ?\b
  defp unescaped(?f), do: ?\f
  defp unescaped(?n), do: ?\n
  defp unescaped(?r), do: ?\r
  defp unescaped(?t), do: ?\t
  defp unescaped(other), do: other

  defp utf8_bytes(code) when code <= 0x7F, do: 1
  defp utf8_bytes(code) when code <= 0x7FF, do: 2
  defp utf8_bytes(code) when code <= 0xFFFF, do: 3
  defp utf8_bytes(_code), do: 4

  defp number(input, budget, keep) do
    with {:ok, budget} <- reserve(budget, Budget.cost(:frame)),
         {:ok, length, budget} <- number_length(input, 0, budget),
         {:ok, budget} <- grow(budget, if(kept?(keep), do: number_words(length), else: 0)) do
      finish_number(input, length, budget, keep)
    end
  end

  defp finish_number(input, length, budget, keep) do
    text = binary_part(input, 0, length)

    if valid_json_number?(text) do
      value = if kept?(keep), do: parse_number(text)

      with {:ok, budget} <-
             release(budget, Budget.cost(:frame) + length * @number_scratch_per_byte) do
        {:ok, value, binary_part(input, length, byte_size(input) - length), budget}
      end
    else
      {:error, :invalid_json, budget}
    end
  end

  defp valid_json_number?(<<?-, rest::binary>>), do: json_int(rest)
  defp valid_json_number?(rest), do: json_int(rest)

  defp json_int(<<?0, rest::binary>>), do: json_frac(rest)
  defp json_int(<<d, rest::binary>>) when d in ?1..?9, do: json_digits(rest)
  defp json_int(_rest), do: false

  defp json_digits(<<d, rest::binary>>) when d in ?0..?9, do: json_digits(rest)
  defp json_digits(rest), do: json_frac(rest)

  defp json_frac(<<?., d, rest::binary>>) when d in ?0..?9, do: json_frac_digits(rest)
  defp json_frac(<<?., _rest::binary>>), do: false
  defp json_frac(rest), do: json_exp(rest)

  defp json_frac_digits(<<d, rest::binary>>) when d in ?0..?9, do: json_frac_digits(rest)
  defp json_frac_digits(rest), do: json_exp(rest)

  defp json_exp(<<>>), do: true

  defp json_exp(<<e, sign, d, rest::binary>>)
       when e in [?e, ?E] and sign in [?+, ?-] and d in ?0..?9,
       do: json_exp_digits(rest)

  defp json_exp(<<e, d, rest::binary>>) when e in [?e, ?E] and d in ?0..?9,
    do: json_exp_digits(rest)

  defp json_exp(_rest), do: false

  defp json_exp_digits(<<>>), do: true
  defp json_exp_digits(<<d, rest::binary>>) when d in ?0..?9, do: json_exp_digits(rest)
  defp json_exp_digits(_rest), do: false

  # A small integer is in its cell. A digit of a large one takes less than 4 bits.
  defp number_words(length), do: 2 + div(length, 16)

  defp number_length(<<char, rest::binary>>, length, budget) when char in ~c"-+0123456789.eE" do
    if length == @max_number_bytes do
      {:error, {:limit, :max_number_bytes}, budget}
    else
      with {:ok, budget} <- reserve(budget, @number_scratch_per_byte) do
        number_length(rest, length + 1, budget)
      end
    end
  end

  defp number_length(_input, length, budget), do: {:ok, length, budget}

  defp parse_number(text) do
    if String.contains?(text, [".", "e", "E"]) do
      parse_float(text)
    else
      String.to_integer(text)
    end
  end

  defp parse_float(text) do
    case Float.parse(text) do
      {value, ""} -> value
      :error -> :non_finite
    end
  rescue
    ArgumentError -> :non_finite
  end

  defp code_unit(<<a, b, c, d>>) do
    with v1 when is_integer(v1) <- hex_nibble(a),
         v2 when is_integer(v2) <- hex_nibble(b),
         v3 when is_integer(v3) <- hex_nibble(c),
         v4 when is_integer(v4) <- hex_nibble(d) do
      {:ok, v1 * 4096 + v2 * 256 + v3 * 16 + v4}
    else
      _error -> :error
    end
  end

  defp code_unit(_hex), do: :error

  defp hex_nibble(byte) when byte in ?0..?9, do: byte - ?0
  defp hex_nibble(byte) when byte in ?a..?f, do: byte - ?a + 10
  defp hex_nibble(byte) when byte in ?A..?F, do: byte - ?A + 10
  defp hex_nibble(_byte), do: :error

  defp skip(<<char, rest::binary>>) when char in [?\s, ?\t, ?\n, ?\r], do: skip(rest)
  defp skip(rest), do: rest

  defp count(budget), do: budget_result(Budget.count(budget, :facts), budget)

  defp grow(budget, words, bytes \\ 0),
    do: budget_result(Budget.grow(budget, words, bytes), budget)

  defp reserve(budget, bytes), do: budget_result(Budget.reserve(budget, bytes), budget)
  defp release(budget, bytes), do: budget_result(Budget.release(budget, bytes), budget)

  defp budget_result({:ok, budget}, _previous), do: {:ok, budget}
  defp budget_result({:error, reason}, budget), do: {:error, reason, budget}
end

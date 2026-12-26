defmodule Crawler.Parser.JsParser.Specifiers do
  @moduledoc false

  # Finds quoted text in the place of a module specifier, in the scanner's mask:
  #
  #   * static: a statement `import` or `export`, then `from "..."` before any `;`
  #   * static: a statement `import "..."`
  #   * dynamic: `import("...")` where the text ends the call or starts the
  #     options object. `+` does not.
  #
  # The mask keeps only the `import`, `export`, and `from` keywords. A statement
  # keyword follows a line break, `;`, or `}`, or starts the source.

  # Matches of one form do not overlap: the form resumes after its last match.

  alias Crawler.Analysis.Budget
  alias Crawler.SearchPattern

  @keywords ["import", "export", "from"]

  defguardp is_space(byte) when byte in [?\s, ?\t, ?\n, ?\r, ?\f, 0x0B]

  # A Latin-1 letter byte also continues a word, as in a byte-mode `\w`.
  defguardp is_word(byte)
            when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or
                   byte in [?_, 0xAA, 0xB5, 0xBA] or (byte >= 0xC0 and byte not in [0xD7, 0xF7])

  defguardp is_quote(byte) when byte in [?", ?', ?`]

  # A found specifier, and its cells in the lists that group them.
  @specifier_words 10

  # Returns `{:static | :dynamic, at, length}` grouped in the order of the forms
  # above, and in source order inside a form. The bytes are held for the result.
  def find_result(masked, budget) do
    state = %{
      from: {[], 0},
      side_effect: {[], 0},
      dynamic: {[], 0},
      statement: nil,
      budget: budget,
      held: 0
    }

    state = find(masked, 0, SearchPattern.get(@keywords), state)

    found =
      Enum.flat_map([:from, :side_effect, :dynamic], fn form ->
        {found, _resume} = Map.fetch!(state, form)
        Enum.reverse(found)
      end)

    {:ok, found, state.budget, state.held}
  catch
    {:js_specifier_budget, error} -> error
  end

  # One keyword at a time, so that no list of all keywords is built.
  defp find(masked, from, pattern, state) do
    case :binary.match(masked, pattern, scope: {from, byte_size(masked) - from}) do
      {at, len} ->
        state =
          keyword(binary_part(masked, at, len), at, masked, end_statement(state, masked, at))

        find(masked, at + len, pattern, state)

      :nomatch ->
        state
    end
  end

  # `statement` is the checked end of an open `import` or `export` statement.
  defp end_statement(%{statement: nil} = state, _masked, _at), do: state

  defp end_statement(%{statement: checked} = state, masked, at) do
    case :binary.match(masked, ";", scope: {checked, at - checked}) do
      :nomatch -> %{state | statement: at}
      _found -> %{state | statement: nil}
    end
  end

  defp keyword("from", at, masked, %{statement: statement} = state) when statement != nil do
    with false <- word_before?(masked, at),
         {start, stop} <- quoted(masked, at + 4) do
      put(%{state | statement: nil}, :from, :static, start, stop, stop + 1)
    else
      _ -> state
    end
  end

  defp keyword("from", _at, _masked, state), do: state

  defp keyword("export", at, masked, state),
    do: statement(state, at, masked, statement_start?(masked, at))

  defp keyword("import", at, masked, state) do
    statement? = statement_start?(masked, at)

    state
    |> statement(at, masked, statement?)
    |> side_effect(at, masked, statement?)
    |> dynamic(at, masked)
  end

  defp statement(%{statement: nil, from: {_found, resume}} = state, at, masked, true)
       when at >= resume do
    if word_at?(masked, at + 6), do: state, else: %{state | statement: at + 6}
  end

  defp statement(state, _at, _masked, _statement?), do: state

  defp side_effect(%{side_effect: {_found, resume}} = state, at, masked, true)
       when at >= resume do
    case quoted(masked, at + 6) do
      {start, stop} -> put(state, :side_effect, :static, start, stop, stop + 1)
      nil -> state
    end
  end

  defp side_effect(state, _at, _masked, _statement?), do: state

  defp dynamic(%{dynamic: {_found, resume}} = state, at, masked) when at >= resume do
    with false <- word_before?(masked, at),
         paren = skip(masked, at + 6),
         ?( <- byte_at(masked, paren),
         {start, stop} <- quoted(masked, paren + 1),
         next = skip(masked, stop + 1),
         true <- byte_at(masked, next) in [?,, ?)] do
      put(state, :dynamic, :dynamic, start, stop, next + 1)
    else
      _ -> state
    end
  end

  defp dynamic(state, _at, _masked), do: state

  defp put(state, form, kind, start, stop, resume) do
    {found, _resume} = Map.fetch!(state, form)
    bytes = Budget.heap(@specifier_words)

    case Budget.reserve(state.budget, bytes) do
      {:ok, budget} ->
        %{
          state
          | form => {[{kind, start, stop - start} | found], resume},
            budget: budget,
            held: state.held + bytes
        }

      error ->
        throw({:js_specifier_budget, error})
    end
  end

  # The text has no quote of any kind and is not empty.
  defp quoted(masked, index) do
    index = skip(masked, index)

    case masked do
      <<_::binary-size(index), quote, text::binary>> when is_quote(quote) ->
        quoted_end(text, quote, index + 1, index + 1)

      _other ->
        nil
    end
  end

  defp quoted_end(<<quote, _rest::binary>>, quote, start, index) when index > start,
    do: {start, index}

  defp quoted_end(<<byte, _rest::binary>>, _quote, _start, _index) when is_quote(byte), do: nil

  defp quoted_end(<<_byte, rest::binary>>, quote, start, index),
    do: quoted_end(rest, quote, start, index + 1)

  defp quoted_end(<<>>, _quote, _start, _index), do: nil

  defp statement_start?(_masked, 0), do: true

  defp statement_start?(masked, at) do
    case :binary.at(masked, at - 1) do
      byte when byte in [?\n, ?\r, ?;, ?}] -> true
      byte when is_space(byte) -> statement_start?(masked, at - 1)
      _byte -> false
    end
  end

  defp word_before?(_masked, 0), do: false
  defp word_before?(masked, at), do: word_at?(masked, at - 1)

  defp word_at?(masked, index) do
    case masked do
      <<_::binary-size(index), byte, _::binary>> when is_word(byte) -> true
      _other -> false
    end
  end

  defp skip(masked, index) do
    case masked do
      <<_::binary-size(index), byte, _::binary>> when is_space(byte) -> skip(masked, index + 1)
      _other -> index
    end
  end

  defp byte_at(masked, index) do
    case masked do
      <<_::binary-size(index), byte, _::binary>> -> byte
      _other -> nil
    end
  end
end

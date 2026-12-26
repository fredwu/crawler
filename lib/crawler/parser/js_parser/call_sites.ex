defmodule Crawler.Parser.JsParser.CallSites do
  @moduledoc false

  # Finds the calls that can load a script, by their spelling in the original
  # source. The caller rejects a site inside a string, a comment, or a name.
  # Bytes are matched, so a script that is not UTF-8 stays scannable.

  alias Crawler.SearchPattern

  # A compiled pattern takes about 2,300 bytes for each state, so it has only the
  # first letters. A longer anchor comes before the one that starts it.
  @anchors ["new", "importScripts", "import", "navigator", "audioWorklet", "paintWorklet"]
  @starts @anchors |> Enum.map(&binary_part(&1, 0, 3)) |> Enum.uniq()

  defguardp is_digit(byte) when byte in ?0..?9

  defguardp is_name_start(byte)
            when byte in ?a..?z or byte in ?A..?Z or byte == ?_ or byte == ?$

  # A Latin-1 letter byte also continues a word, as in a byte-mode `\w`.
  defguardp is_word(byte)
            when is_name_start(byte) or is_digit(byte) or byte in [0xAA, 0xB5, 0xBA] or
                   (byte >= 0xC0 and byte not in [0xD7, 0xF7])

  # Reduces `{kind, start, paren}` in source order. One anchor is searched at a
  # time, so that no list of all anchors is built.
  def reduce(source, acc, fun),
    do: reduce(source, 0, SearchPattern.get(@starts), acc, fun)

  defp reduce(source, from, pattern, acc, fun) do
    case :binary.match(source, pattern, scope: {from, byte_size(source) - from}) do
      {at, _size} ->
        {next, acc} = anchored(source, at, anchor(source, at), acc, fun)
        reduce(source, next, pattern, acc, fun)

      :nomatch ->
        acc
    end
  end

  defp anchored(_source, at, nil, acc, _fun), do: {at + 1, acc}

  defp anchored(source, at, anchor, acc, fun) do
    stop = at + byte_size(anchor)
    site = site(source, at, stop, anchor)
    {stop, if(site, do: fun.(site, acc), else: acc)}
  end

  for anchor <- @anchors do
    defp anchor(source, at)
         when binary_part(source, at, byte_size(unquote(anchor))) == unquote(anchor),
         do: unquote(anchor)
  end

  defp anchor(_source, _at), do: nil

  # Returns the index after the tokens. Each token can follow a gap.
  def follow(_source, nil, _tokens), do: nil
  def follow(_source, index, []), do: index

  def follow(source, index, [token | tokens]) do
    index = gap_end(source, index)
    size = byte_size(token)

    case source do
      <<_::binary-size(index), ^token::binary-size(size), _::binary>> ->
        follow(source, index + size, tokens)

      _other ->
        nil
    end
  end

  # Returns the index of the `(` of a `new URL(` that starts at `index`.
  def url_open(source, index) do
    case source do
      <<_::binary-size(index), "new", _::binary>> -> url_paren(source, index + 3)
      _other -> nil
    end
  end

  defp url_paren(source, index) do
    case construct(source, index) do
      {:url, after_name} -> paren(source, after_name)
      _other -> nil
    end
  end

  defp site(source, at, stop, "new") do
    with true <- free?(source, at),
         {kind, after_name} <- construct(source, stop),
         paren when paren != nil <- paren(source, after_name) do
      {kind, at, paren}
    else
      _ -> nil
    end
  end

  defp site(source, at, stop, name) when name in ["import", "importScripts"] do
    kind = if name == "import", do: :import, else: :scripts

    with true <- free?(source, at),
         paren when paren != nil <- paren(source, stop) do
      {kind, at, paren}
    else
      _ -> nil
    end
  end

  defp site(source, at, stop, "navigator") do
    with after_name when after_name != nil <-
           follow(source, stop, [".", "serviceWorker", ".", "register"]),
         paren when paren != nil <- paren(source, after_name),
         start when start != nil <- register_start(source, at) do
      {:register, start, paren}
    else
      _ -> nil
    end
  end

  defp site(source, at, stop, worklet) do
    with after_name when after_name != nil <- follow(source, stop, [".", "addModule"]),
         paren when paren != nil <- paren(source, after_name),
         start when start != nil <- worklet_start(source, at, worklet) do
      {:worklet, start, paren}
    else
      _ -> nil
    end
  end

  defp construct(source, index) do
    name = gap_end(source, index)

    case source do
      _ when name == index -> nil
      <<_::binary-size(name), "SharedWorker", _::binary>> -> {:worker, name + 12}
      <<_::binary-size(name), "Worker", _::binary>> -> {:worker, name + 6}
      <<_::binary-size(name), "URL", _::binary>> -> {:url, name + 3}
      _other -> nil
    end
  end

  defp paren(source, index) do
    index = gap_end(source, index)

    case source do
      <<_::binary-size(index), ?(, _::binary>> -> index
      _other -> nil
    end
  end

  defp register_start(source, at) do
    window = with index when index != nil <- before_dot(source, at), do: index - 6

    cond do
      window != nil and window >= 0 and binary_part(source, window, 6) == "window" and
          free?(source, window) ->
        window

      free?(source, at) ->
        at

      true ->
        nil
    end
  end

  defp worklet_start(source, at, "paintWorklet") do
    css = with index when index != nil <- before_dot(source, at), do: index - 3

    if css != nil and css >= 0 and binary_part(source, css, 3) == "CSS" do
      owner = owner_start(source, css)

      cond do
        owner != nil and not word_before?(source, owner) -> owner
        not word_before?(source, css) -> css
        true -> nil
      end
    end
  end

  defp worklet_start(source, at, "audioWorklet"), do: owners_start(source, at, nil)

  defp owners_start(source, at, start) do
    case owner_start(source, at) do
      nil ->
        start

      owner ->
        owners_start(source, owner, if(word_before?(source, owner), do: start, else: owner))
    end
  end

  # Returns the start of the name in `name.` before `at`.
  defp owner_start(source, at) do
    with stop when stop != nil <- before_dot(source, at),
         start when start < stop <- name_start(source, stop),
         false <- is_digit(:binary.at(source, start)) do
      start
    else
      _ -> nil
    end
  end

  defp name_start(source, stop) when stop > 0 do
    byte = :binary.at(source, stop - 1)
    if is_name_start(byte) or is_digit(byte), do: name_start(source, stop - 1), else: stop
  end

  defp name_start(_source, stop), do: stop

  # Returns the end of the text before a dot, when a dot comes before `at`.
  defp before_dot(source, at) do
    dot = gap_start(source, at) - 1

    if dot >= 0 and :binary.at(source, dot) == ?., do: gap_start(source, dot)
  end

  defp free?(source, at),
    do: not word_before?(source, at) and (at == 0 or :binary.at(source, at - 1) != ?.)

  defp word_before?(_source, 0), do: false

  defp word_before?(source, at) do
    byte = :binary.at(source, at - 1)
    is_word(byte)
  end

  defp gap_end(source, index) do
    case source do
      <<_::binary-size(index), rest::binary>> -> gap_end_at(rest, index)
      _other -> index
    end
  end

  # UTF-8 bytes for the scanner's non-ASCII whitespace.
  defp gap_end_at(<<byte, rest::binary>>, index) when byte in [?\s, ?\t, ?\n, ?\r, ?\f, 0x0B],
    do: gap_end_at(rest, index + 1)

  defp gap_end_at(<<0xC2, 0xA0, rest::binary>>, index), do: gap_end_at(rest, index + 2)

  defp gap_end_at(<<first, second, third, rest::binary>>, index)
       when (first == 0xE1 and second == 0x9A and third == 0x80) or
              (first == 0xE2 and second == 0x80 and
                 (third in 0x80..0x8A or third in [0xA8, 0xA9, 0xAF])) or
              (first == 0xE2 and second == 0x81 and third == 0x9F) or
              (first == 0xE3 and second == 0x80 and third == 0x80) or
              (first == 0xEF and second == 0xBB and third == 0xBF),
       do: gap_end_at(rest, index + 3)

  defp gap_end_at(_rest, index), do: index

  defp gap_start(source, index) do
    cond do
      index >= 1 and gap?(binary_part(source, index - 1, 1)) -> gap_start(source, index - 1)
      index >= 2 and gap?(binary_part(source, index - 2, 2)) -> gap_start(source, index - 2)
      index >= 3 and gap?(binary_part(source, index - 3, 3)) -> gap_start(source, index - 3)
      true -> index
    end
  end

  defp gap?(bytes), do: gap_end_at(bytes, 0) == byte_size(bytes)
end

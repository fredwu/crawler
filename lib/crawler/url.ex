defmodule Crawler.URL do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.URL.Authority
  alias Crawler.URL.Percent
  alias Crawler.URL.Plain

  @schemes ["http", "https"]

  def normalize(url) when is_binary(url) do
    case prepare(url) do
      {:http, uri} -> uri |> fold_uri() |> URI.to_string()
      {:plain, plain} -> plain_normalize(plain)
      {:invalid, invalid} -> invalid
    end
  end

  @doc false
  def canonical(url) when is_binary(url) do
    case prepare(url) do
      {:http, uri} ->
        # The store key aliases a single optional trailing slash and drops the
        # fragment. Repeated trailing slashes remain distinct path segments.
        uri
        |> fold_uri()
        |> URI.to_string()
        |> strip_trailing_slash()

      {:plain, plain} ->
        plain_canonical(plain)

      {:invalid, invalid} ->
        invalid
    end
  end

  def resolve(link, base) do
    case resolve_result(link, base, Budget.unlimited()) do
      {:ok, url, _budget} -> {:ok, url}
      {:skip, _budget} -> :skip
    end
  end

  @doc false
  def resolve_result(link, base, budget) when is_binary(link) do
    scratch = resolution_scratch(link, base)

    with :ok <- Budget.check_capacity(budget, scratch) do
      case Plain.join(link, base) do
        {:ok, url, parts} -> format(parts, scratch, budget, fn -> url end)
        :error -> with_scratch(budget, scratch, &resolve_reserved(link, base, &1))
      end
    end
  end

  def resolve_result(_link, _base, budget), do: {:skip, budget}

  # The whole resolution, including the base merge, the percent folds, and the
  # path segment lists, is linear in the input bytes. Measured on hostile
  # shapes (long segment lists, backslashes, dot segments, percent growth, and
  # long bases), the process heap in use before each collection stays below
  # 210 bytes per input byte, plus about 8 KB, and binaries below 7 bytes per
  # input byte. A hostile length is rejected by this reservation before work.
  @resolution_base 16_384
  @resolution_per_byte 256

  defp resolution_scratch(link, base),
    do: @resolution_base + @resolution_per_byte * (byte_size(link) + binary_size(base) + 1)

  defp resolve_reserved(link, base, budget) do
    link = sanitize(link)

    link =
      if is_binary(base) and http_scheme?(sanitize(base)),
        do: slash_before_query(link),
        else: link

    if link == "" do
      {:skip, budget}
    else
      case reference(link, budget) do
        {:ok, reference, budget} -> resolve_reference(reference, base, budget)
        {:invalid, budget} -> {:skip, budget}
        {:error, _reason} = error -> error
      end
    end
  end

  defp http_uri(url, budget) do
    case URI.parse(url) do
      %URI{scheme: scheme} = uri when scheme in @schemes ->
        Authority.parse_result(url, uri, budget)

      _ ->
        {:invalid, budget}
    end
  end

  defp prepare(url) do
    case prepare_result(url, Budget.unlimited()) do
      {:http, uri, _budget} -> {:http, uri}
      {:plain, plain, _budget} -> {:plain, plain}
      {:invalid, invalid, _budget} -> {:invalid, invalid}
    end
  end

  defp prepare_result(url, budget) do
    trimmed = url |> strip_breaks() |> trim_c0()

    if http_scheme?(trimmed) do
      case http_uri(slash_before_query(trimmed), budget) do
        {:ok, uri, budget} -> {:http, uri, budget}
        {:invalid, budget} -> {:invalid, trimmed, budget}
        {:error, _reason} = error -> error
      end
    else
      {:plain, trimmed, budget}
    end
  end

  @doc false
  def sanitize(url) when is_binary(url) do
    trimmed = url |> strip_breaks() |> trim_c0()
    if http_scheme?(trimmed), do: slash_before_query(trimmed), else: trimmed
  end

  defp fold_uri(%URI{} = uri) do
    drop_default_port(%{
      uri
      | scheme: String.downcase(uri.scheme),
        userinfo: fold_userinfo(uri.userinfo),
        path: fold_path(uri.path),
        query: fold_query(uri.query),
        fragment: nil
    })
  end

  # Letter case stays a different page. `@` and other userinfo delimiters are encoded.
  defp fold_userinfo(nil), do: nil
  defp fold_userinfo(userinfo), do: Percent.userinfo(userinfo)

  defp fold_path(nil), do: nil

  defp fold_path(path) do
    path
    |> :binary.replace("\\", "/", [:global])
    |> Percent.canonicalize(:path)
    |> fold_canonical_path()
  end

  defp fold_canonical_path(path) do
    if :binary.match(path, [".", "%2e"]) == :nomatch,
      do: path,
      else: remove_dot_segments(path)
  end

  defp canonicalize_path(nil), do: nil

  defp canonicalize_path(path) do
    path =
      path
      |> :binary.replace("\\", "/", [:global])
      |> Percent.canonicalize(:path)

    if :binary.match(path, "%2e") == :nomatch, do: path, else: decode_dot_segments(path)
  end

  # `%2e` stays inside a longer segment. A segment that is only a dot is `.`
  # or `..` before merge, so a relative parent still climbs out of the base.
  defp decode_dot_segments(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", &dot_segment/1)
  end

  defp dot_segment("%2e"), do: "."
  defp dot_segment("%2e."), do: ".."
  defp dot_segment(".%2e"), do: ".."
  defp dot_segment("%2e%2e"), do: ".."
  defp dot_segment(segment), do: segment

  defp fold_query(nil), do: nil
  defp fold_query(query), do: Percent.canonicalize(query, :query)

  defp plain_normalize(url) do
    url
    |> URI.parse()
    |> Map.put(:fragment, nil)
    |> drop_default_port()
    |> URI.to_string()
  end

  defp plain_canonical(url) do
    {base, _fragment} = split_piece(url, "#")
    {path, query} = split_piece(base, "?")
    trim_optional_slash(path) <> query_part(query)
  end

  defp query_part(nil), do: ""
  defp query_part(query), do: "?" <> query

  defp strip_trailing_slash(url) do
    {base, query} =
      case String.split(url, "?", parts: 2) do
        [base, query] -> {base, "?" <> query}
        [base] -> {base, ""}
      end

    trim_optional_slash(base) <> query
  end

  # Drop a segment that is only `.` or `..` (including percent-encoded forms).
  # `...` and `foo%2ehtml` stay. `%2F` is one segment, not a slash.
  defp remove_dot_segments("/" <> rest) do
    rest
    |> fold_segments([])
    |> join_reversed("/")
  end

  defp remove_dot_segments(path) when is_binary(path) do
    path
    |> fold_segments([])
    |> join_reversed("")
  end

  defp fold_segments(path, acc) do
    case :binary.split(path, "/") do
      [segment, rest] ->
        {acc, _dot?} = push_segment(segment, acc)
        fold_segments(rest, acc)

      [segment] ->
        {acc, dot?} = push_segment(segment, acc)
        if dot?, do: ["" | acc], else: acc
    end
  end

  defp push_segment(segment, acc) do
    case segment_kind(segment) do
      :dot -> {acc, true}
      :dot_dot -> {drop_segment(acc), true}
      :segment -> {[segment | acc], false}
    end
  end

  defp drop_segment([]), do: []
  defp drop_segment([_segment | acc]), do: acc

  defp segment_kind("."), do: :dot
  defp segment_kind("%2e"), do: :dot
  defp segment_kind(".."), do: :dot_dot
  defp segment_kind("%2e."), do: :dot_dot
  defp segment_kind(".%2e"), do: :dot_dot
  defp segment_kind("%2e%2e"), do: :dot_dot
  defp segment_kind(_segment), do: :segment

  defp join_reversed([], prefix), do: prefix
  defp join_reversed([only], prefix), do: prefix <> only
  defp join_reversed([last | rest], prefix), do: join_reversed(rest, [last], prefix)

  defp join_reversed([], iodata, prefix), do: IO.iodata_to_binary([prefix | iodata])

  defp join_reversed([head | tail], iodata, prefix),
    do: join_reversed(tail, [head, "/" | iodata], prefix)

  defp reference(link, budget) do
    uri = URI.parse(link)

    cond do
      is_binary(uri.scheme) and uri.scheme not in @schemes ->
        {:invalid, budget}

      uri.scheme in @schemes or String.starts_with?(link, "//") ->
        Authority.parse_result(link, uri, budget)

      true ->
        {:ok, uri, budget}
    end
  end

  defp resolve_reference(%URI{scheme: scheme} = reference, _base, budget)
       when scheme in @schemes do
    crawlable(reference, budget)
  end

  defp resolve_reference(reference, base, budget) when is_binary(base) and base != "" do
    case prepare_result(base, budget) do
      {:http, uri, budget} ->
        reference = %{reference | path: canonicalize_path(reference.path)}
        uri |> fold_uri() |> URI.merge(reference) |> crawlable(budget)

      {:error, _reason} = error ->
        error

      {_kind, _value, budget} ->
        {:skip, budget}
    end
  end

  defp resolve_reference(reference, _base, budget), do: crawlable(reference, budget)

  defp crawlable(%URI{scheme: scheme} = uri, budget) when scheme in @schemes do
    uri = fold_uri(uri)

    parts =
      binary_size(uri.scheme) + binary_size(uri.userinfo) + binary_size(uri.host) +
        binary_size(uri.path) + binary_size(uri.query)

    format(parts, 0, budget, fn -> URI.to_string(uri) end)
  end

  defp crawlable(_uri, budget), do: {:skip, budget}

  # Delimiters, IPv6 brackets and a validated decimal port fit in 32 bytes.
  defp format(parts, scratch, budget, build) do
    capacity = 32 + parts + Budget.cost(:binary) + scratch

    with {:ok, budget} <- Budget.reserve(budget, capacity),
         url = build.(),
         {:ok, budget} <- Budget.settle(budget, capacity, byte_size(url) + Budget.cost(:binary)) do
      {:ok, url, budget}
    end
  end

  defp binary_size(value) when is_binary(value), do: byte_size(value)
  defp binary_size(_value), do: 0

  defp with_scratch(budget, bytes, fun) do
    with {:ok, reserved} <- Budget.reserve(budget, bytes) do
      case fun.(reserved) do
        {:ok, value, budget} ->
          with {:ok, budget} <- Budget.release(budget, bytes), do: {:ok, value, budget}

        {:skip, budget} ->
          with {:ok, budget} <- Budget.release(budget, bytes), do: {:skip, budget}

        {:error, _reason} = error ->
          {:ok, _released} = Budget.release(reserved, bytes)
          error
      end
    end
  end

  defp drop_default_port(%URI{scheme: "http", port: 80} = uri), do: %{uri | port: nil}
  defp drop_default_port(%URI{scheme: "https", port: 443} = uri), do: %{uri | port: nil}
  defp drop_default_port(uri), do: uri

  defp strip_breaks(url) do
    if :binary.match(url, ["\t", "\n", "\r"]) == :nomatch,
      do: url,
      else: url |> :binary.replace(["\t", "\n", "\r"], "", [:global]) |> :binary.copy()
  end

  defp trim_c0(url) do
    url
    |> trim_leading_c0()
    |> trim_trailing_c0()
  end

  defp trim_leading_c0(<<byte, rest::binary>>) when byte <= 0x20, do: trim_leading_c0(rest)
  defp trim_leading_c0(url), do: url

  defp trim_trailing_c0(url) do
    size = byte_size(url)

    if size > 0 and :binary.at(url, size - 1) <= 0x20 do
      url
      |> binary_part(0, size - 1)
      |> trim_trailing_c0()
    else
      url
    end
  end

  defp http_scheme?(url) do
    url
    |> binary_part(0, min(byte_size(url), 6))
    |> String.downcase(:ascii)
    |> String.starts_with?(["http:", "https:"])
  end

  defp slash_before_query(url) do
    if :binary.match(url, "\\") == :nomatch do
      url
    else
      {before_hash, hash} = split_piece(url, "#")
      {before_query, query} = split_piece(before_hash, "?")
      slashed = :binary.replace(before_query, "\\", "/", [:global])
      reassemble(slashed, query, hash)
    end
  end

  defp split_piece(text, separator) do
    case :binary.split(text, separator) do
      [left, right] -> {left, right}
      [left] -> {left, nil}
    end
  end

  defp reassemble(base, query, fragment) do
    base
    |> append_piece("?", query)
    |> append_piece("#", fragment)
  end

  defp append_piece(url, _mark, nil), do: url
  defp append_piece(url, mark, value), do: url <> mark <> value

  defp trim_optional_slash(path) do
    if String.ends_with?(path, "/") and not String.ends_with?(path, "//") do
      String.replace_suffix(path, "/", "")
    else
      path
    end
  end
end

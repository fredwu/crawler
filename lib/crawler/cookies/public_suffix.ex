defmodule Crawler.Cookies.PublicSuffix.Rules do
  @moduledoc false

  @idna_options [check_hyphens: false, use_std3_ascii_rules: false, verify_dns_length: false]

  def load(path) do
    path
    |> File.stream!()
    |> Enum.reduce(empty(), fn line, rules ->
      case rule(line) do
        nil -> rules
        value -> Enum.reduce(variants(value), rules, &add/2)
      end
    end)
  end

  defp empty, do: %{exact: MapSet.new(), wildcard: MapSet.new(), exception: MapSet.new()}

  defp rule(line) do
    line = line |> String.trim() |> String.downcase()

    cond do
      line == "" -> nil
      String.starts_with?(line, "//") -> nil
      true -> line
    end
  end

  defp variants("*." <> suffix), do: Enum.map(domain_variants(suffix), &("*." <> &1))
  defp variants("!" <> suffix), do: Enum.map(domain_variants(suffix), &("!" <> &1))
  defp variants(rule), do: domain_variants(rule)

  defp domain_variants(domain) do
    case to_ascii(domain) do
      ^domain -> [domain]
      ascii -> [domain, ascii]
    end
  end

  defp to_ascii(domain) do
    if ascii?(domain) do
      domain
    else
      case Unicode.IDNA.to_ascii(domain, @idna_options) do
        {:ok, ascii} -> String.downcase(ascii)
        _ -> domain
      end
    end
  end

  defp ascii?(<<byte, rest::binary>>) when byte < 128, do: ascii?(rest)
  defp ascii?(<<>>), do: true
  defp ascii?(_domain), do: false

  defp add("*", rules), do: rules
  defp add("*." <> suffix, rules), do: %{rules | wildcard: MapSet.put(rules.wildcard, suffix)}
  defp add("!" <> suffix, rules), do: %{rules | exception: MapSet.put(rules.exception, suffix)}
  defp add(suffix, rules), do: %{rules | exact: MapSet.put(rules.exact, suffix)}
end

defmodule Crawler.Cookies.PublicSuffix do
  @moduledoc false

  alias Crawler.Cookies.PublicSuffix.Rules

  @list_path Path.expand("../../../priv/public_suffix_list.dat", __DIR__)
  @external_resource @list_path

  @rules Rules.load(@list_path)
  @exact @rules.exact
  @wildcard @rules.wildcard
  @exception @rules.exception

  # Both sections of the Public Suffix List are required. github.io is private,
  # and !www.ck is an exception that must beat the *.ck wildcard.
  true = MapSet.member?(@exact, "com")
  true = MapSet.member?(@exact, "github.io")
  true = MapSet.member?(@wildcard, "ck")
  true = MapSet.member?(@exception, "www.ck")

  def public_suffix?(domain) when is_binary(domain) do
    domain = normalize(domain)
    domain != "" and suffix(domain) == domain
  end

  def public_suffix?(_domain), do: false

  def registrable_domain(domain) when is_binary(domain) do
    registrable_domain_normalized(normalize(domain))
  end

  def registrable_domain(_domain), do: ""

  @doc false
  def registrable_domain_normalized(domain) when is_binary(domain) do
    cond do
      invalid_host?(domain) -> ""
      ip?(domain) -> ip_host(domain)
      true -> registrable(domain, suffix(domain))
    end
  end

  def registrable_domain_normalized(_domain), do: ""

  defp invalid_host?(domain) do
    domain == "" or not String.valid?(domain) or String.contains?(domain, "..")
  end

  defp registrable(domain, suffix) when domain == suffix or suffix == "", do: domain

  defp registrable(domain, suffix) do
    dot_pos = byte_size(domain) - byte_size(suffix) - 1

    if dot_pos > 0 and :binary.at(domain, dot_pos) == ?. do
      case last_dot_before(domain, dot_pos - 1) do
        nil -> domain
        prev -> binary_part(domain, prev + 1, byte_size(domain) - prev - 1)
      end
    else
      domain
    end
  end

  defp last_dot_before(_domain, pos) when pos < 0, do: nil

  defp last_dot_before(domain, pos) do
    if :binary.at(domain, pos) == ?., do: pos, else: last_dot_before(domain, pos - 1)
  end

  defp ip?(domain) do
    bare = ip_host(domain)

    maybe_ip?(bare) and String.valid?(bare) and
      match?({:ok, _address}, :inet.parse_address(String.to_charlist(bare)))
  end

  defp maybe_ip?(<<>>), do: false

  defp maybe_ip?(domain) do
    :binary.at(domain, byte_size(domain) - 1) in ?0..?9 or :binary.match(domain, ":") != :nomatch
  end

  defp ip_host("[" <> rest), do: String.trim_trailing(rest, "]")
  defp ip_host(domain), do: domain

  def normalize(""), do: ""

  def normalize(domain) when is_binary(domain) do
    if normalized_ascii?(domain) do
      domain
    else
      domain
      |> String.trim()
      |> String.trim_trailing(".")
      |> String.downcase()
      |> to_ascii()
      |> strip_edge_dots()
    end
  end

  def normalize(_domain), do: ""

  defp normalized_ascii?(<<?., _rest::binary>>), do: false

  defp normalized_ascii?(domain) do
    size = byte_size(domain)
    size > 0 and :binary.at(domain, size - 1) != ?. and normalized_ascii_bytes?(domain)
  end

  defp normalized_ascii_bytes?(<<byte, rest::binary>>)
       when byte in ?!..?~ and byte not in ?A..?Z,
       do: normalized_ascii_bytes?(rest)

  defp normalized_ascii_bytes?(<<>>), do: true
  defp normalized_ascii_bytes?(_domain), do: false

  defp to_ascii(domain) do
    cond do
      ascii_bytes?(domain) -> domain
      not String.valid?(domain) -> domain
      true -> idna_ascii(domain)
    end
  end

  defp ascii_bytes?(<<byte, rest::binary>>) when byte < 128, do: ascii_bytes?(rest)
  defp ascii_bytes?(<<>>), do: true
  defp ascii_bytes?(_domain), do: false

  # IDNA maps a Unicode full stop to an ASCII dot after the first strip.
  defp strip_edge_dots(""), do: ""

  defp strip_edge_dots(domain) do
    size = byte_size(domain)

    if :binary.at(domain, 0) != ?. and :binary.at(domain, size - 1) != ?. do
      domain
    else
      trim_valid_edge_dots(domain)
    end
  end

  defp trim_valid_edge_dots(domain) do
    if String.valid?(domain) do
      domain |> String.trim_leading(".") |> String.trim_trailing(".")
    else
      domain
    end
  end

  defp idna_ascii(domain) do
    case Unicode.IDNA.to_ascii(domain,
           check_hyphens: false,
           use_std3_ascii_rules: false,
           verify_dns_length: false
         ) do
      {:ok, ascii} -> String.downcase(ascii)
      _ -> domain
    end
  end

  defp suffix(domain), do: suffix_for(domain, @exact, @wildcard, @exception)

  @doc false
  def suffix(domain, %{exact: exact, wildcard: wildcard, exception: exception})
      when is_binary(domain) do
    suffix_for(normalize(domain), exact, wildcard, exception)
  end

  defp suffix_for("", _exact, _wildcard, _exception), do: ""

  defp suffix_for(domain, exact, wildcard, exception) do
    if :binary.match(domain, "..") == :nomatch do
      walk_tails(domain, 0, byte_size(domain), nil, nil, exact, wildcard, exception)
    else
      domain
      |> String.split(".", trim: true)
      |> Enum.join(".")
      |> suffix_for(exact, wildcard, exception)
    end
  end

  # Single-pass longest-to-shortest tail lookup. Exceptions always beat exact
  # and wildcard rules regardless of label count, so the first exception match
  # terminates immediately while the first exact/wildcard match records the
  # highest-label-count non-exception suffix.
  defp walk_tails(domain, offset, size, prev, best, exact, wildcard, exception) do
    tail = if offset == 0, do: domain, else: binary_part(domain, offset, size - offset)

    case :binary.match(domain, ".", scope: {offset, size - offset}) do
      {dot, 1} when dot + 1 < size ->
        next_offset = dot + 1

        if MapSet.member?(exception, tail) do
          binary_part(domain, next_offset, size - next_offset)
        else
          best = best_match(best, prev, tail, exact, wildcard)
          walk_tails(domain, next_offset, size, tail, best, exact, wildcard, exception)
        end

      _last ->
        finish_tails(tail, prev, best, wildcard, exception)
    end
  end

  defp finish_tails(tail, prev, best, wildcard, exception) do
    cond do
      MapSet.member?(exception, tail) -> tail
      best != nil -> best
      prev != nil and MapSet.member?(wildcard, tail) -> prev
      true -> tail
    end
  end

  defp best_match(nil, prev, tail, exact, wildcard) do
    cond do
      prev != nil and MapSet.member?(wildcard, tail) -> prev
      MapSet.member?(exact, tail) -> tail
      true -> nil
    end
  end

  defp best_match(best, _prev, _tail, _exact, _wildcard), do: best
end

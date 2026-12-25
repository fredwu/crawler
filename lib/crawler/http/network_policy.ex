defmodule Crawler.HTTP.NetworkPolicy do
  @moduledoc false

  # Non-bypassable SSRF and transport boundary policy.
  #
  # By default (`allow_private_hosts: false`, `allow_unpinned_transport: false`):
  # - Rejects all non-global IP literals and localhost/local hostnames at URL
  #   preparation and on every redirect hop (regardless of custom `:url_filter`).
  # - Rejects caller-owned transports that bypass Crawler's socket connect
  #   control (`:finch` named pool, `:finch_request`, `connect_options: [proxy: ...]`,
  #   custom `:adapter`, `:unix_socket`) unless `allow_unpinned_transport: true`.
  # - Resolves DNS at the Finch transport boundary, rejects if any resolved
  #   address is non-global, and pins the connection to the validated IP with
  #   original `Host` and TLS SNI `hostname` preserved.

  @finch_adapters [Req.Finch, &Req.Finch.run/1, {Req.Finch, :run, []}]
  @plug_adapters [Req.Plug, &Req.Plug.run/1, {Req.Plug, :run, []}]

  @doc "Checks whether `url` is permitted under the private-host policy."
  def check_url(_url, true), do: :ok

  def check_url(url, false) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" ->
        check_host(host)

      _ ->
        {:error, {:ssrf_blocked, url}}
    end
  end

  def check_url(%URI{host: host}, false) when is_binary(host) and host != "" do
    check_host(host)
  end

  def check_url(url, false), do: {:error, {:ssrf_blocked, to_string(url)}}

  @doc "Checks whether the host string is allowed, rejecting localhost and non-global IPs."
  def check_host(host) when is_binary(host) do
    cleaned = host |> trim_brackets() |> String.trim_trailing(".") |> String.downcase()

    cond do
      cleaned == "" ->
        {:error, {:ssrf_blocked, host}}

      local_hostname?(cleaned) ->
        {:error, {:ssrf_blocked, host}}

      true ->
        check_ip_literal(cleaned, host)
    end
  end

  defp check_ip_literal(cleaned, host) do
    case parse_ip(cleaned) do
      {:ok, ip} -> if public_ip?(ip), do: :ok, else: {:error, {:ssrf_blocked, host}}
      :error -> :ok
    end
  end

  @doc """
  Checks whether `request` uses a caller-owned unpinned transport that bypasses
  Crawler's connect-time IP pinning.
  """
  def check_transport(_request, true), do: :ok

  def check_transport(request, false) do
    options = request.options
    adapter = effective_adapter(request)

    with :ok <- check_pool_transport(options, false) do
      cond do
        is_function(options[:finch_request], 4) ->
          {:error, {:unpinned_transport, :finch_request}}

        not builtin_adapter?(adapter) ->
          {:error, {:unpinned_transport, :adapter}}

        true ->
          :ok
      end
    end
  end

  @doc """
  Checks Finch transport and pool options (`:unix_socket`, `:proxy`, named `:finch`)
  across top-level and nested option shapes.
  """
  def check_pool_transport(_options, true), do: :ok

  def check_pool_transport(options, false) do
    cond do
      unix_socket_configured?(options) ->
        {:error, {:unpinned_transport, :unix_socket}}

      proxy_configured?(options) ->
        {:error, {:unpinned_transport, :proxy}}

      named_finch_pool?(options) ->
        {:error, {:unpinned_transport, :finch}}

      true ->
        :ok
    end
  end

  @doc """
  Resolves `request.url.host` via DNS, rejects if empty or if any returned IP is
  non-global, and returns `{:ok, pinned_request}` with the socket host pinned to
  the validated IP while preserving the original `Host` header and TLS SNI hostname.
  """
  def resolve_and_pin(request) do
    host = request.url.host || ""
    cleaned = host |> trim_brackets() |> String.trim_trailing(".")

    with :ok <- check_host(host),
         {:ok, ip} <- resolve_public_ip(cleaned, request.options[:crawler_dns_resolver]) do
      {:ok, pin_request(request, host, ip)}
    end
  end

  @doc "Returns `true` only for globally routable unicast IPv4 or IPv6 addresses."
  def public_ip?({a, b, c, d})
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255 do
    cond do
      # 0.0.0.0/8 (unspecified / "this network")
      a == 0 -> false
      # 10.0.0.0/8 (RFC 1918)
      a == 10 -> false
      # 100.64.0.0/10 (CGNAT RFC 6598)
      a == 100 and b in 64..127 -> false
      # 127.0.0.0/8 (loopback)
      a == 127 -> false
      # 169.254.0.0/16 (link-local & cloud metadata)
      a == 169 and b == 254 -> false
      # 172.16.0.0/12 (RFC 1918)
      a == 172 and b in 16..31 -> false
      # 192.0.0.0/24 (IETF protocol assignments)
      a == 192 and b == 0 and c == 0 -> false
      # 192.0.2.0/24 (TEST-NET-1)
      a == 192 and b == 0 and c == 2 -> false
      # 192.88.99.0/24 (6to4 relays, deprecated)
      a == 192 and b == 88 and c == 99 -> false
      # 192.168.0.0/16 (RFC 1918)
      a == 192 and b == 168 -> false
      # 198.18.0.0/15 (benchmarking)
      a == 198 and b in 18..19 -> false
      # 198.51.100.0/24 (TEST-NET-2)
      a == 198 and b == 51 and c == 100 -> false
      # 203.0.113.0/24 (TEST-NET-3)
      a == 203 and b == 0 and c == 113 -> false
      # 224.0.0.0/4 (multicast) and 240.0.0.0/4 (reserved / broadcast)
      a >= 224 -> false
      true -> true
    end
  end

  # IPv4-mapped IPv6 ::ffff:a.b.c.d
  def public_ip?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    public_ip?(
      {Bitwise.bsr(hi, 8), Bitwise.band(hi, 0xFF), Bitwise.bsr(lo, 8), Bitwise.band(lo, 0xFF)}
    )
  end

  # IPv4-compatible deprecated ::a.b.c.d (excluding :: and ::1)
  def public_ip?({0, 0, 0, 0, 0, 0, hi, lo}) when hi != 0 or lo > 1 do
    false
  end

  # NAT64 well-known prefix 64:ff9b::/96 — check embedded IPv4
  def public_ip?({0x0064, 0xFF9B, 0, 0, 0, 0, hi, lo}) do
    public_ip?(
      {Bitwise.bsr(hi, 8), Bitwise.band(hi, 0xFF), Bitwise.bsr(lo, 8), Bitwise.band(lo, 0xFF)}
    )
  end

  def public_ip?({s1, s2, _s3, _s4, _s5, _s6, _s7, _s8}) do
    cond do
      # Only global unicast 2000::/3 is globally routable (excludes ::, ::1,
      # fc00::/7 ULA including fd00:ec2::254, fe80::/10 link-local, fec0::/10,
      # ff00::/8 multicast, 100::/64 discard, 64:ff9b:1::/48 local NAT64, etc.)
      Bitwise.band(s1, 0xE000) != 0x2000 -> false
      # 2001:db8::/32 documentation
      s1 == 0x2001 and s2 == 0x0DB8 -> false
      # 3fff::/20 documentation
      s1 == 0x3FFF and s2 < 0x1000 -> false
      # 2001::/23 IETF protocol assignments: Teredo, which has an IPv4 address
      # inside, benchmarking, and ORCHID
      s1 == 0x2001 and s2 < 0x0200 -> false
      # 2002::/16 6to4, which has an IPv4 address inside
      s1 == 0x2002 -> false
      true -> true
    end
  end

  def public_ip?(_other), do: false

  defp resolve_public_ip(host, resolver) do
    case parse_ip(host) do
      {:ok, ip} ->
        if public_ip?(ip), do: {:ok, ip}, else: {:error, {:ssrf_blocked, host}}

      :error ->
        addrs = lookup_addrs(host, resolver)

        cond do
          addrs == [] ->
            {:error, {:ssrf_blocked, host}}

          Enum.all?(addrs, &public_ip?/1) ->
            {:ok, hd(addrs)}

          true ->
            {:error, {:ssrf_blocked, host}}
        end
    end
  end

  defp lookup_addrs(host, resolver) when is_function(resolver, 1) do
    case resolver.(host) do
      {:ok, ips} when is_list(ips) -> ips
      ips when is_list(ips) -> ips
      _ -> []
    end
  end

  defp lookup_addrs(host, _resolver) do
    charlist = String.to_charlist(host)

    v4 =
      case :inet.getaddrs(charlist, :inet) do
        {:ok, list} -> list
        _ -> []
      end

    v6 =
      case :inet.getaddrs(charlist, :inet6) do
        {:ok, list} -> list
        _ -> []
      end

    v4 ++ v6
  end

  defp pin_request(request, original_host, ip) do
    ip_str = ip |> :inet.ntoa() |> List.to_string()
    host_header = format_host_header(original_host, request.url.scheme, request.url.port)

    request =
      request
      |> Map.update!(:url, &%{&1 | host: ip_str})
      |> Req.Request.put_new_header("host", host_header)

    request =
      if tuple_size(ip) == 8,
        do: Req.Request.put_option(request, :inet6, true),
        else: request

    if request.url.scheme == "https" do
      put_tls_hostname(request, trim_brackets(original_host))
    else
      request
    end
  end

  defp put_tls_hostname(request, hostname) do
    case request.options[:finch] do
      finch when is_list(finch) ->
        updated =
          Keyword.update(
            finch,
            :conn_opts,
            [hostname: hostname],
            &Keyword.put(&1, :hostname, hostname)
          )

        Req.Request.put_option(request, :finch, updated)

      _ ->
        connect_opts = Keyword.put(request.options[:connect_options] || [], :hostname, hostname)
        Req.Request.put_option(request, :connect_options, connect_opts)
    end
  end

  def format_host_header(host, scheme, port) do
    formatted_host =
      if String.contains?(host, ":") and not String.starts_with?(host, "["),
        do: "[#{host}]",
        else: host

    if default_port?(scheme, port) or is_nil(port),
      do: formatted_host,
      else: "#{formatted_host}:#{port}"
  end

  defp default_port?("http", 80), do: true
  defp default_port?("https", 443), do: true
  defp default_port?(_scheme, _port), do: false

  defp effective_adapter(request) do
    Req.Request.get_private(request, :crawler_transport_adapter, request.adapter)
  end

  defp builtin_adapter?(adapter), do: adapter in @finch_adapters or adapter in @plug_adapters

  defp unix_socket_configured?(options) do
    option_present?(options[:unix_socket]) or
      finch_keyword_any?(options[:finch], :unix_socket, &option_present?/1)
  end

  defp proxy_configured?(options) do
    keyword_option_present?(options[:connect_options], :proxy) or
      finch_proxy_configured?(options[:finch])
  end

  defp finch_proxy_configured?(finch) when is_list(finch) do
    finch_keyword_any?(finch, :proxy, &option_present?/1) or
      finch_keyword_any?(finch, :conn_opts, &keyword_option_present?(&1, :proxy)) or
      finch_keyword_any?(finch, :connect_options, &keyword_option_present?(&1, :proxy))
  end

  defp finch_proxy_configured?(_finch), do: false

  defp named_finch_pool?(%{finch: finch}) when is_list(finch) do
    not Keyword.keyword?(finch) or finch_keyword_any?(finch, :name, &option_present?/1)
  end

  defp named_finch_pool?(%{finch: finch}), do: option_present?(finch)
  defp named_finch_pool?(_options), do: false

  defp finch_keyword_any?(finch, key, pred) when is_list(finch) do
    if Keyword.keyword?(finch) do
      finch |> Keyword.get_values(key) |> Enum.any?(pred)
    else
      false
    end
  end

  defp finch_keyword_any?(_finch, _key, _pred), do: false

  defp keyword_option_present?(opts, key) when is_list(opts) do
    if Keyword.keyword?(opts) do
      opts |> Keyword.get_values(key) |> Enum.any?(&option_present?/1)
    else
      false
    end
  end

  defp keyword_option_present?(opts, key) when is_map(opts), do: option_present?(opts[key])
  defp keyword_option_present?(_opts, _key), do: false

  defp option_present?(value), do: value not in [nil, false]

  defp local_hostname?("localhost"), do: true

  defp local_hostname?(host) do
    String.ends_with?(host, ".localhost") or String.ends_with?(host, ".local")
  end

  defp trim_brackets(<<"[", rest::binary>>) do
    if String.ends_with?(rest, "]"),
      do: binary_part(rest, 0, byte_size(rest) - 1),
      else: rest
  end

  defp trim_brackets(host), do: host

  defp parse_ip(host) do
    charlist = String.to_charlist(host)

    case :inet.parse_strict_address(charlist) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> parse_relaxed_ip(host, charlist)
    end
  end

  defp parse_relaxed_ip(host, charlist) do
    case :inet.parse_address(charlist) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> parse_zoned_ipv6(host)
    end
  end

  defp parse_zoned_ipv6(host) do
    with [address, _zone] <- String.split(host, "%", parts: 2),
         {:ok, ip} <- :inet.parse_ipv6strict_address(String.to_charlist(address)) do
      {:ok, ip}
    else
      _ -> :error
    end
  end
end

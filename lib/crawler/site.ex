defmodule Crawler.Site do
  @moduledoc false

  @doc """
  Whether two URLs belong to the same crawl site.

  The host is compared without one leading `www` label. `http` on port 80 and
  `https` on port 443 match each other. Every other pair must use the same port.
  """
  def same_site?(seed, url) when is_binary(seed) and is_binary(url) do
    case {identity(seed), identity(url)} do
      {{host, port, _left}, {host, port, _right}} ->
        true

      {{host, left_port, left_scheme}, {host, right_port, right_scheme}} ->
        default_pair?(left_scheme, left_port, right_scheme, right_port)

      _ ->
        false
    end
  end

  def same_site?(_seed, _url), do: false

  @doc """
  Origin used for `robots.txt`.

  The host is not rewritten, so `www` keeps its own file. Default ports are omitted.
  """
  def origin(url) when is_binary(url) do
    case uri(url) do
      %URI{scheme: scheme, host: host, port: port} ->
        host = String.downcase(host)
        port = port || default_port(scheme)
        port = if port == default_port(scheme), do: nil, else: port

        URI.to_string(%URI{scheme: scheme, host: host, port: port})

      :error ->
        nil
    end
  end

  def origin(_url), do: nil

  @doc """
  Whether two URLs share the scheme, host, and effective port.

  Accepts URL strings or `URI` structs. Hosts and schemes compare without
  case, and a default port matches an omitted port.
  """
  def same_origin?(left, right) do
    case {origin_key(left), origin_key(right)} do
      {origin, origin} when origin != :error -> true
      _other -> false
    end
  end

  @doc "Whether `url` is an absolute `http` or `https` URL with a host."
  def http_url?(url) when is_binary(url), do: uri(url) != :error
  def http_url?(_url), do: false

  @doc "Whether `url` starts with an `http://` or `https://` scheme (case-insensitive)."
  def http_scheme?(<<h, t1, t2, p, "://", _rest::binary>>)
      when h in [?h, ?H] and t1 in [?t, ?T] and t2 in [?t, ?T] and p in [?p, ?P],
      do: true

  def http_scheme?(<<h, t1, t2, p, s, "://", _rest::binary>>)
      when h in [?h, ?H] and t1 in [?t, ?T] and t2 in [?t, ?T] and p in [?p, ?P] and
             s in [?s, ?S],
      do: true

  def http_scheme?(_url), do: false

  defp origin_key(%URI{scheme: scheme, host: host, port: port})
       when is_binary(scheme) and is_binary(host) and host != "" do
    scheme = String.downcase(scheme)
    {scheme, String.downcase(host), port || default_port(scheme)}
  end

  defp origin_key(%URI{}), do: :error
  defp origin_key(url) when is_binary(url), do: url |> URI.parse() |> origin_key()
  defp origin_key(_value), do: :error

  defp identity(url) do
    case uri(url) do
      %URI{scheme: scheme, host: host} = parsed ->
        {bare_host(host), parsed.port || default_port(scheme), scheme}

      :error ->
        :error
    end
  end

  defp default_pair?("http", 80, "https", 443), do: true
  defp default_pair?("https", 443, "http", 80), do: true
  defp default_pair?(_left_scheme, _left_port, _right_scheme, _right_port), do: false

  defp uri(url) do
    uri = URI.parse(url)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
      uri
    else
      :error
    end
  end

  defp bare_host(host) do
    host = String.downcase(host)

    case String.split(host, ".", parts: 2) do
      ["www", rest] when rest != "" -> rest
      _ -> host
    end
  end

  defp default_port("http"), do: 80
  defp default_port("https"), do: 443
  defp default_port(_scheme), do: nil
end

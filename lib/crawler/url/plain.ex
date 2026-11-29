defmodule Crawler.URL.Plain do
  @moduledoc false

  # Joins a reference to a base without parsing either one, when both are
  # already in canonical form. `:error` means that full resolution must decide.
  #
  # A plain base is a lowercase HTTP URL with a domain name, and no escapes or
  # dot segments in its path. A plain reference is such a URL, or a path that
  # has dot segments only as leading `./` and `../`. Both can have a query.

  defguardp is_path(byte)
            when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in ~c"-_~!$&()*+,;=@"

  defguardp is_host(byte) when byte in ?a..?z or byte in ?0..?9 or byte == ?-

  @doc """
  Returns the resolved URL without its fragment, and the byte size of its
  scheme, host, path, and query.
  """
  def join("http://" <> rest = link, _base), do: absolute(link, rest, 4)
  def join("https://" <> rest = link, _base), do: absolute(link, rest, 5)

  def join(link, "http://" <> rest = base), do: relative(link, base, rest, 4)
  def join(link, "https://" <> rest = base), do: relative(link, base, rest, 5)
  def join(_link, _base), do: :error

  defp absolute(link, rest, scheme) do
    with {:ok, host, path, rest} <- authority(rest, scheme),
         {:ok, _slash, query, rest} <- path(rest, path, nil),
         {:ok, stop} <- query(rest, query) do
      size = scheme + host + query - path + query_size(query, stop)
      {:ok, link |> binary_part(0, stop) |> :binary.copy(), size}
    end
  end

  defp relative("//" <> _rest, _base, _base_rest, _scheme), do: :error

  defp relative("/" <> _rest = link, base, rest, scheme) do
    with {:ok, host, path, rest} <- authority(rest, scheme),
         {:ok, _slash, _stop, _rest} <- path(rest, path, nil) do
      append(base, path, link, scheme + host)
    end
  end

  defp relative(<<first, _rest::binary>> = link, base, rest, scheme)
       when is_path(first) or first == ?. do
    with {:ok, host, path, rest} <- authority(rest, scheme),
         {:ok, slash, _stop, _rest} <- path(rest, path, nil) do
      {up, link} = climb(link, 0)

      if slash,
        do: append(base, directory(base, path, slash, up), link, scheme + host, path),
        else: append(base, path, "/" <> link, scheme + host)
    end
  end

  defp relative(_link, _base, _base_rest, _scheme), do: :error

  defp append(base, size, link, parts, path \\ nil) do
    with {:ok, _slash, query, rest} <- segment(link, 0, nil, :start),
         {:ok, stop} <- query(rest, query) do
      url = IO.iodata_to_binary([binary_part(base, 0, size), binary_part(link, 0, stop)])
      {:ok, url, parts + size - (path || size) + query + query_size(query, stop)}
    end
  end

  defp climb("./" <> link, up), do: climb(link, up)
  defp climb("../" <> link, up), do: climb(link, up + 1)
  defp climb(link, up), do: {up, link}

  # Returns the size of the base up to and including its directory slash.
  defp directory(_base, _path, slash, 0), do: slash + 1
  defp directory(_base, path, path, _up), do: path + 1

  defp directory(base, path, slash, up),
    do: directory(base, path, slash_before(base, slash - 1), up - 1)

  defp slash_before(base, index) do
    if :binary.at(base, index) == ?/, do: index, else: slash_before(base, index - 1)
  end

  defp authority(rest, scheme) do
    start = scheme + 3

    with {:ok, stop, rest} <- host(rest, start, nil),
         {:ok, path, rest} <- port(rest, stop, default_ports(scheme)) do
      {:ok, stop - start, path, rest}
    end
  end

  # The general path drops the scheme's port, and the one that the VM is
  # configured to use for it.
  defp default_ports(4), do: [80, URI.default_port("http")]
  defp default_ports(_https), do: [443, URI.default_port("https")]

  # A last label that starts with a letter is not an IPv4 number.
  defp host(<<byte, rest::binary>>, index, first) when is_host(byte),
    do: host(rest, index + 1, first || byte)

  defp host(<<?., rest::binary>>, index, first) when first != nil, do: host(rest, index + 1, nil)
  defp host(rest, index, first) when first in ?a..?z, do: {:ok, index, rest}
  defp host(_rest, _index, _first), do: :error

  defp port(<<?:, digit, rest::binary>>, index, default) when digit in ?1..?9,
    do: port(rest, index + 2, default, digit - ?0)

  defp port(<<?:, _rest::binary>>, _index, _default), do: :error
  defp port(rest, index, _default), do: {:ok, index, rest}

  defp port(<<digit, rest::binary>>, index, default, port)
       when digit in ?0..?9 and port < 10_000,
       do: port(rest, index + 1, default, port * 10 + digit - ?0)

  defp port(rest, index, [standard, configured], port)
       when port <= 65_535 and port != standard and port != configured,
       do: {:ok, index, rest}

  defp port(_rest, _index, _default, _port), do: :error

  # Returns the last slash and the end of the path.
  defp path(<<?/, rest::binary>>, index, _slash), do: segment(rest, index + 1, index, :start)
  defp path(rest, index, slash), do: path_end(rest, index, slash)

  defp segment(<<byte, rest::binary>>, index, slash, _dots) when is_path(byte),
    do: segment(rest, index + 1, slash, :none)

  defp segment(<<?., rest::binary>>, index, slash, dots),
    do: segment(rest, index + 1, slash, dot(dots))

  defp segment(_rest, _index, _slash, dots) when dots in [:one, :two], do: :error

  defp segment(<<?/, rest::binary>>, index, _slash, _dots),
    do: segment(rest, index + 1, index, :start)

  defp segment(rest, index, slash, _dots), do: path_end(rest, index, slash)

  defp dot(:start), do: :one
  defp dot(:one), do: :two
  defp dot(_dots), do: :none

  defp path_end(<<byte, _rest::binary>> = rest, index, slash) when byte in [??, ?#],
    do: {:ok, slash, index, rest}

  defp path_end(<<>>, index, slash), do: {:ok, slash, index, <<>>}
  defp path_end(_rest, _index, _slash), do: :error

  defp query(<<??, rest::binary>>, index), do: query_end(rest, index + 1)
  defp query(_rest, index), do: {:ok, index}

  defp query_end(<<byte, rest::binary>>, index) when is_path(byte) or byte in ~c"./:?",
    do: query_end(rest, index + 1)

  defp query_end(<<?#, _rest::binary>>, index), do: {:ok, index}
  defp query_end(<<>>, index), do: {:ok, index}
  defp query_end(_rest, _index), do: :error

  defp query_size(query, stop), do: max(stop - query - 1, 0)
end

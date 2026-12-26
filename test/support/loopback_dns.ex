defmodule Crawler.LoopbackDNS do
  @moduledoc """
  A name server on loopback that answers all lookups of this VM. Only for a test in a VM
  of its own, because `:inet` has one configuration.
  """

  @a 1

  @doc """
  `names` maps a name to its IPv4 address or to `:servfail`. Any other name does not
  exist. The caller gets `{:dns_query, name, type}` for each query.
  """
  def start(names) do
    owner = self()
    {:ok, socket} = :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)

    server = ExUnit.Callbacks.start_supervised!({Task, fn -> serve(socket, names, owner) end})
    :ok = :gen_udp.controlling_process(socket, server)

    :ok = :inet_db.set_lookup([:dns])
    :ok = :inet_db.res_option(:resolv_conf, ~c"")
    :ok = :inet_db.res_option(:search, [])
    :ok = :inet_db.res_option(:servfail_retry_timeout, 0)
    :ok = :inet_db.res_option(:nameservers, [{{127, 0, 0, 1}, port}])
  end

  defp serve(socket, names, owner) do
    {:ok, {ip, port, query}} = :gen_udp.recv(socket, 0)
    <<id::16, _flags::16, 1::16, _counts::48, question::binary>> = query
    {name, <<type::16, class::16, _rest::binary>>} = name(question, [])
    send(owner, {:dns_query, name, type})
    {code, answer} = answer(names[name], type)
    asked = binary_part(question, 0, byte_size(name) + 6)
    count = if answer == "", do: 0, else: 1
    # Without a time to live, or `:inet` would answer the next lookup itself.
    record = if answer == "", do: "", else: <<0xC00C::16, type::16, class::16, 0::32>> <> answer
    header = <<id::16, 0x8180 + code::16, 1::16, count::16, 0::32>>
    :ok = :gen_udp.send(socket, ip, port, header <> asked <> record)
    serve(socket, names, owner)
  end

  defp answer({a, b, c, d}, @a), do: {0, <<4::16, a, b, c, d>>}
  defp answer({_a, _b, _c, _d}, _type), do: {0, ""}
  defp answer(:servfail, _type), do: {2, ""}
  defp answer(nil, _type), do: {3, ""}

  defp name(<<0, rest::binary>>, labels), do: {labels |> Enum.reverse() |> Enum.join("."), rest}

  defp name(<<size, label::binary-size(size), rest::binary>>, labels),
    do: name(rest, [label | labels])
end

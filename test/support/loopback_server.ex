defmodule Crawler.LoopbackServer do
  @moduledoc """
  An HTTP/1.1 server on a loopback socket, for tests of real connections.

  It serves until the calling test ends, and it keeps a connection open like a real
  server does.
  """

  @doc """
  Starts a server and returns its port. `respond` gets the path of each request, and with
  two arguments also its head. It returns the body, `{:raw, bytes}` to send those and end
  the connection, `:close` to end it, or `:hold` to never answer.
  """
  def start(respond) when is_function(respond, 1),
    do: start(fn path, _head -> respond.(path) end)

  def start(respond) when is_function(respond, 2) do
    {:ok, listener} = listen()

    accept = fn -> accept(listener, respond) end
    server = ExUnit.Callbacks.start_supervised!({Task, accept}, id: make_ref())
    :ok = :gen_tcp.controlling_process(listener, server)
    port(listener)
  end

  @doc "A port where nothing listens. Its socket stays bound, so no other test gets it."
  def refusing_port do
    {:ok, socket} = :socket.open(:inet, :stream, :tcp)
    :ok = :socket.bind(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: 0})
    {:ok, %{port: port}} = :socket.sockname(socket)
    ExUnit.Callbacks.on_exit(fn -> :socket.close(socket) end)
    port
  end

  defp listen,
    do: :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 1_024])

  defp port(listener) do
    {:ok, port} = :inet.port(listener)
    port
  end

  defp accept(listener, respond) do
    {:ok, socket} = :gen_tcp.accept(listener)

    handler =
      spawn_link(fn ->
        receive do
          :serve -> serve(socket, respond, "")
        end
      end)

    :ok = :gen_tcp.controlling_process(socket, handler)
    send(handler, :serve)
    accept(listener, respond)
  end

  defp serve(socket, respond, bytes) do
    case String.split(bytes, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [_method, path | _] = String.split(head, " ")

        with body when is_binary(body) <- respond.(path, head),
             :ok <- :gen_tcp.send(socket, response(body)) do
          serve(socket, respond, rest)
        else
          :hold ->
            :gen_tcp.recv(socket, 0)

          {:raw, bytes} ->
            :gen_tcp.send(socket, bytes)
            :gen_tcp.close(socket)

          _closed ->
            :gen_tcp.close(socket)
        end

      [_part] ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, more} -> serve(socket, respond, bytes <> more)
          {:error, _reason} -> :gen_tcp.close(socket)
        end
    end
  end

  defp response(body) do
    "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\n" <>
      "content-length: #{byte_size(body)}\r\n\r\n" <> body
  end
end

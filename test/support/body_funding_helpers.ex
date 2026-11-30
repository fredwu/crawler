defmodule Crawler.BodyFundingHelpers do
  @moduledoc false

  import ExUnit.Assertions

  alias Crawler.Execution
  alias Crawler.Store

  @max_body 2_000_000

  defmodule Filter do
    @moduledoc false
    @behaviour Crawler.Fetcher.UrlFilter.Spec

    def filter(_url, %{observer: test}) do
      send(test, {:filtered, Crawler.BodyFundingHelpers.response_capacity()})
      {:ok, true}
    end
  end

  @doc "Reports each growth that `executor` asks the Store for, until `:sys.remove/2`."
  def watch_growth(test, executor \\ nil) do
    watch = fn
      nil, {:in, {:"$gen_call", {pid, _}, {:extend_resource, _, _, capacity}}}, _name ->
        if executor in [nil, pid], do: send(test, {:extended, capacity})
        nil

      nil, _event, _name ->
        if executor && not Process.alive?(executor), do: :done
    end

    :ok = :sys.install(Store, {watch, nil})
    watch
  end

  # Serves one request with the headers and body that `respond` returns.
  def serve(respond) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listener)
      {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
      {headers, body} = respond.()

      # Two separate packets, so that the body arrives in more than one chunk.
      half = div(byte_size(body), 2)
      <<first::binary-size(half), rest::binary>> = body

      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\ncontent-type: image/png\r\nconnection: close\r\n",
        "content-length: #{byte_size(body)}\r\n#{headers}\r\n",
        first
      ])

      Process.sleep(20)
      :gen_tcp.send(socket, rest)

      :gen_tcp.close(socket)
    end)

    "http://127.0.0.1:#{port}/page"
  end

  @doc "The capacity of the uncommitted response receipt that `executor` holds."
  def response_capacity(executor \\ self()) do
    :sys.get_state(Store).resources.receipts
    |> Enum.filter(fn {_ref, record} ->
      record.kind == :response and is_nil(record.actual) and record.executor == executor
    end)
    |> Enum.map(fn {_ref, record} -> record.capacity end)
    |> Enum.max(fn -> 0 end)
  end

  def run(c, url \\ "https://funding.test/page", req_options, callback) do
    opts = Map.put(options(c, url), :req_options, req_options)
    assert :ok = opts |> Crawler.Options.assign_defaults() |> Execution.run_job(callback)
  end

  def options(c, url) do
    %{
      url: url,
      scope: c.scope,
      observer: c.observer,
      store: Store,
      url_filter: Filter,
      respect_robots: false,
      max_body: @max_body,
      retries: 0,
      interval: 0
    }
  end

  def response(body),
    do: Req.Response.new(status: 200, headers: [{"content-type", "image/png"}], body: body)

  def received(tag) do
    receive do
      {^tag, value} -> [value | received(tag)]
    after
      0 -> []
    end
  end
end

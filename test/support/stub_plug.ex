defmodule Crawler.StubPlug do
  @moduledoc """
  Serves a test's requests from one function, for any process of any run.

  The plug holds a PID and not the function: a run's options are charged by
  size, and a function carries everything it closes over. Unlike a `Req.Test`
  stub, it needs no shared mode, so it works in async modules.
  """

  @doc "A Req `:plug` that answers with `fun` until the calling test ends."
  def new(fun) when is_function(fun, 1) do
    {:ok, agent} = Agent.start_link(fn -> fun end)
    {__MODULE__, agent}
  end

  @doc "Req options that answer with a Req `adapter` function, through a plug."
  def req_options(adapter) do
    plug =
      new(fn conn ->
        request =
          Req.new(
            url: %URI{
              scheme: Atom.to_string(conn.scheme),
              host: conn.host,
              port: conn.port,
              path: conn.request_path,
              query: if(conn.query_string == "", do: nil, else: conn.query_string)
            },
            headers: conn.req_headers
          )

        {_request, response} = adapter.(request)
        conn = %{conn | resp_headers: Req.get_headers_list(response)}
        Plug.Conn.send_resp(conn, response.status, response.body || "")
      end)

    [plug: plug, retry: false]
  end

  def init(agent), do: agent

  def call(conn, agent), do: Agent.get(agent, & &1).(conn)
end

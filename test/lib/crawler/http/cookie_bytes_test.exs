defmodule Crawler.HTTP.CookieBytesTest do
  use ExUnit.Case, async: true

  import Crawler.TestHelpers

  alias Crawler.LoopbackServer

  test "a crawl goes on without a cookie that an HTTP/1 request cannot carry" do
    test = self()

    port =
      LoopbackServer.start(fn path, head ->
        send(test, {:cookie, path, cookie(head)})
        {:raw, page(path)}
      end)

    url = "http://127.0.0.1:#{port}"
    {:ok, opts} = start_crawl(url <> "/first", respect_robots: false, max_depths: 3, workers: 1)
    await_idle(opts)

    assert_received {:cookie, "/first", nil}
    assert_received {:cookie, "/second", "id=1; city=Rome"}
    assert_received {:cookie, "/third", "id=1"}
    assert {:ok, %{state: :succeeded}} = Crawler.run_status(opts)
    assert {:ok, %{status: :ok, rejected: 0}} = Crawler.cookie_outcome(opts)
  end

  defp page("/first"), do: page(["id=1", "city=Rome"], "/second")
  defp page("/second"), do: page(["city=Zürich"], "/third")
  defp page("/third"), do: page([], "/first")

  defp page(cookies, link) do
    body = ~s|<a href="#{link}">next</a>|

    [
      "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: #{byte_size(body)}\r\n",
      for(cookie <- cookies, do: "set-cookie: #{cookie}; Path=/\r\n"),
      "\r\n",
      body
    ]
  end

  defp cookie(head) do
    Enum.find_value(String.split(head, "\r\n"), fn line ->
      with [name, value] <- String.split(line, ": ", parts: 2),
           true <- String.downcase(name) == "cookie",
           do: value,
           else: (_other -> nil)
    end)
  end
end

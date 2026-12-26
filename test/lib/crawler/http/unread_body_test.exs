defmodule Crawler.HTTP.UnreadBodyTest do
  use ExUnit.Case, async: true

  import Crawler.TestHelpers

  alias Crawler.Fetcher
  alias Crawler.LoopbackServer
  alias Crawler.Robots
  alias Crawler.Store

  @corrupt "this is no gzip"
  @unknown String.duplicate("b", 700)

  # An adapter returns the whole body at once, and a connection streams it.
  for transport <- [:adapter, :connection] do
    describe "a body that nothing reads, from a #{transport}," do
      @describetag transport: transport

      test "succeeds and is charged as it came when it cannot be decoded", c do
        for {encoding, body} <- [{"gzip", @corrupt}, {"br", @unknown}, {"gzip, br", @unknown}] do
          answers = %{
            "/robots.txt" => redirect("/moved.txt", encoding, body),
            "/moved.txt" => {404, [{"content-encoding", encoding}], body}
          }

          assert robots(c, answers) == {{:ok, true}, 2 * byte_size(body)}
        end
      end

      test "is charged as decoded when it can be decoded", c do
        body = String.duplicate("moved", 1_000)

        answers = %{
          "/robots.txt" => redirect("/moved.txt", "gzip", :zlib.gzip(body)),
          "/moved.txt" => {404, [{"content-encoding", "gzip"}], :zlib.gzip(body)}
        }

        assert robots(c, answers) == {{:ok, true}, 2 * byte_size(body)}
      end

      test "still fails when it is above the body limit", c do
        for {encoding, body} <- [
              {"br", String.duplicate("b", 1_001)},
              {"gzip", @corrupt <> String.duplicate("b", 1_001)},
              {"gzip", :zlib.gzip(String.duplicate("b", 1_001))},
              {"identity", String.duplicate("b", 1_001)}
            ],
            answers <- [
              %{"/robots.txt" => redirect("/moved.txt", encoding, body)},
              %{"/robots.txt" => {404, [{"content-encoding", encoding}], body}}
            ] do
          assert {{:error, {:limit, :max_body}}, _charge} = robots(c, answers, max_body: 1_000)
        end
      end

      test "is not charged to a page request", c do
        for {encoding, body} <- [{"gzip", @corrupt}, {"br", @unknown}] do
          answers = %{
            "/page" => redirect("/moved", encoding, body),
            "/moved" => {200, [{"content-type", "text/html"}], "moved"}
          }

          assert {%Store.Page{body: "moved"}, 0} = page(c, answers)
        end

        answers = %{"/page" => redirect("/moved", "br", String.duplicate("b", 1_001))}
        assert {{:error, {:limit, :max_body}}, 0} = page(c, answers, max_body: 1_000)
      end
    end
  end

  @tag transport: :adapter
  test "a body that is read still needs a known encoding", c do
    rules = {200, [{"content-encoding", "br"}], "User-agent: *"}
    assert {{:ok, false}, _charge} = robots(c, %{"/robots.txt" => rules})

    # A redirect without a target is an answer of its own.
    for location <- [[], [{"location", " "}]] do
      answer = {302, [{"content-encoding", "br"} | location], @unknown}

      assert {{:warn, message}, 0} = page(c, %{"/page" => answer})
      assert message =~ "unsupported content-encoding: br"
    end
  end

  @tag transport: :connection
  test "a transfer that fails is charged what arrived of its body", c do
    for {raw, charge} <- [
          {"", 0},
          {"HTTP/1.1 200 OK\r\ncontent-length: 500\r\n\r\n", 0},
          {"HTTP/1.1 200 OK\r\ncontent-length: 500\r\n\r\n" <> String.duplicate("#", 120), 120}
        ] do
      assert robots(c, %{"/robots.txt" => {:raw, raw}}) == {{:ok, false}, charge}
    end
  end

  defp redirect(path, encoding, body),
    do: {302, [{"location", path}, {"content-encoding", encoding}], body}

  defp robots(c, answers, opts \\ []) do
    run(c, answers, opts, &Robots.permitted_result(Map.put(&1, :respect_robots, true)))
  end

  defp page(c, answers, opts \\ []) do
    run(c, answers, opts, &Fetcher.fetch(Map.put(&1, :respect_robots, false)))
  end

  # The result, and what the control budget of the run was charged.
  defp run(c, answers, opts, request) do
    scope = unique_scope("unread-body")
    on_exit(fn -> Store.drop_scope(scope) end)
    {origin, options} = serve(c.transport, answers)

    result =
      %{
        url: origin <> "/page",
        scope: scope,
        generation: Store.generation(scope),
        depth: 0,
        html_tag: "a",
        store: Store,
        save_to: nil,
        retries: 0
      }
      |> Map.merge(options)
      |> Map.merge(Map.new(opts))
      |> request.()

    {result, :sys.get_state(Store).scopes[scope].control_bytes}
  end

  defp serve(:adapter, answers) do
    adapter = fn request ->
      {status, headers, body} = Map.fetch!(answers, request.url.path)
      {request, Req.Response.new(status: status, headers: headers, body: body)}
    end

    {"http://unread-body.test", %{req_options: [adapter: adapter]}}
  end

  defp serve(:connection, answers) do
    port = LoopbackServer.start(&{:raw, answers |> Map.fetch!(&1) |> raw()})
    {"http://127.0.0.1:#{port}", %{allow_private_hosts: true}}
  end

  defp raw({:raw, bytes}), do: bytes

  defp raw({status, headers, body}) do
    fields = [{"content-length", byte_size(body)}, {"connection", "close"} | headers]
    lines = Enum.map_join(fields, fn {name, value} -> "#{name}: #{value}\r\n" end)
    "HTTP/1.1 #{status} Status\r\n#{lines}\r\n" <> body
  end
end

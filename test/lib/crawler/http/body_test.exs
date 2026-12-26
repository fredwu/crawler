defmodule Crawler.HTTP.BodyTest do
  use ExUnit.Case, async: false

  import Crawler.TraceHelpers

  alias Crawler.HTTP.Body
  alias Crawler.HTTP.BodyTooLarge
  alias Crawler.HTTP.Exchange
  alias Crawler.HTTP.UnsupportedEncoding

  # One gives the output, and one finds the end of each member.
  @gzip_streams 2

  test "gzip, deflate, and identity bodies decode to the original bytes" do
    html = "<a href=\"/next\">Next</a>"

    assert decode(:zlib.gzip(html), "gzip", 1000) == html
    assert decode(:zlib.gzip(html), "x-gzip", 1000) == html
    assert decode(deflate(html), "deflate", 1000) == html
    assert decode(html, nil, 1000) == html
  end

  test "a body can arrive in chunks" do
    gzip = :zlib.gzip("abcdefghij")
    {head, tail} = String.split_at(gzip, 8)

    assert decode_chunks([head, tail], "gzip", 1000) == "abcdefghij"
  end

  test "every member of a gzip body is decoded, wherever its chunks end" do
    for {parts, padding} <- [
          {["first", "second"], ""},
          {["", "first", "", "second", ""], ""},
          {["first", "second"], <<0::4000>>},
          # zlib gives 16 KB at a time, and these members end at such an output.
          {[random(16_384), random(32_768), "last"], ""}
        ] do
      body = IO.iodata_to_binary(parts)
      gzip = Enum.map_join(parts, &(:zlib.gzip(&1) <> padding))

      assert decode(gzip, "gzip", byte_size(body)) == body
      assert decode(deflate(gzip), "gzip, deflate", 100_000) == body
      assert {_request, %{body: ^body}} = preset(gzip, "gzip", byte_size(body))
      first = byte_size(:zlib.gzip(hd(parts)) <> padding)

      for at <- (first - 10)..(first + 10) do
        <<head::binary-size(at), tail::binary>> = gzip
        assert decode_chunks([head, tail], "gzip", byte_size(body)) == body
      end
    end

    gzip = :zlib.gzip("one") <> :zlib.gzip("two")
    bytes = for <<byte <- gzip>>, do: <<byte>>
    assert decode_chunks(bytes, "gzip", 1000) == "onetwo"

    credit = %{input: byte_size(gzip), funded: 0, fund: fn _capacity -> :ok end}
    assert Body.gunzip(gzip, 1000, nil, credit) == {:ok, "onetwo"}
  end

  test "bytes after a gzip body that are no member are ignored" do
    member = :zlib.gzip("page")

    for rest <- ["garbage", <<31>>, <<0, 0, 31>>, <<31, 8>>, <<0>> <> "garbage" <> member] do
      assert decode(member <> rest, "gzip", 1000) == "page"
      assert decode_chunks([member, rest], "gzip", 1000) == "page"
      assert decode_chunks([member | for(<<byte <- rest>>, do: <<byte>>)], "gzip", 1000) == "page"
    end
  end

  test "a later member that is corrupt or incomplete is rejected" do
    first = :zlib.gzip("first")
    second = :zlib.gzip(random(1_000))

    for size <- [2, 10, 500, byte_size(second) - 1] do
      data = first <> binary_part(second, 0, size)
      assert {_request, %UnsupportedEncoding{encoding: "gzip"}} = finish(data, "gzip", 5_000)
    end

    <<head::binary-size(500), byte, tail::binary>> = second
    data = first <> head <> <<Bitwise.bxor(byte, 1)>> <> tail
    assert {_request, %UnsupportedEncoding{encoding: "gzip"}} = finish(data, "gzip", 5_000)
  end

  test "a body that is not gzip is rejected, even with the trailer of an empty member in it" do
    zeros = <<0::64>>

    for data <- [
          zeros,
          "NOT GZIP" <> zeros <> "trailing",
          "GARBAGE" <> zeros <> :zlib.gzip("injected")
        ] do
      assert {_request, %UnsupportedEncoding{encoding: "gzip"}} = finish(data, "gzip", 1_000)

      credit = %{input: byte_size(data), funded: 0, fund: fn _capacity -> :ok end}
      assert Body.gunzip(data, 1_000, nil, credit) == {:error, :invalid_gzip}
    end
  end

  test "the members of a gzip body share the cap" do
    data = :zlib.gzip("12345") <> :zlib.gzip("67890")

    assert decode(data, "gzip", 10) == "1234567890"
    assert {_request, %BodyTooLarge{max_body: 9}} = finish(data, "gzip", 9)

    empty = String.duplicate(:zlib.gzip(""), 4_000)
    assert {_request, %BodyTooLarge{max_body: 9}} = finish(empty, "gzip", 9)
  end

  test "a truncated gzip body is rejected instead of returned" do
    gzip = :zlib.gzip("partial-page-body")
    chopped = binary_part(gzip, 0, byte_size(gzip) - 5)

    assert {_request, %UnsupportedEncoding{encoding: "gzip"}} = finish(chopped, "gzip", 1000)
  end

  test "bytes above the cap are discarded, including after decompression" do
    assert {_request, %BodyTooLarge{max_body: 4}} = finish("12345", nil, 4)

    assert {_request, %BodyTooLarge{max_body: 4}} =
             finish(:zlib.gzip(:binary.copy(<<0>>, 20)), "gzip", 4)
  end

  test "decompression stops once the decoded cap is passed" do
    gzip = :zlib.gzip(:binary.copy(<<0>>, 200_000))
    request = request(1_000)
    response = response("gzip")

    assert {:halt, {request, response}} = Body.stream({:data, gzip}, {request, response})
    state = Req.Response.get_private(response, :crawler_body)

    assert state.overflow
    assert state.chunks == []
    assert state.size < 50_000
    assert {_request, %BodyTooLarge{max_body: 1_000}} = Body.finish({request, response})
  end

  test "later chunks stop once the cap is passed" do
    request = request(4)
    response = response(nil)

    assert {:cont, {request, response}} = Body.stream({:data, "ab"}, {request, response})
    assert {:halt, {request, response}} = Body.stream({:data, "cdef"}, {request, response})
    assert {_request, %BodyTooLarge{max_body: 4}} = Body.finish({request, response})
  end

  test "layered encodings decode from the outside in" do
    html = "<a href=\"/next\">Next</a>"

    assert decode(:zlib.gzip(:zlib.gzip(html)), "gzip, gzip", 1000) == html
    assert decode(:zlib.gzip(:zlib.gzip(html)), ["gzip", "gzip"], 1000) == html
    assert decode(:zlib.gzip(html), "identity, gzip", 1000) == html
    assert decode(deflate(:zlib.gzip(html)), "gzip, deflate", 1000) == html
    assert decode(:zlib.gzip(deflate(html)), ["deflate", "gzip"], 1000) == html
  end

  test "layered decompression stops once the decoded cap is passed" do
    gzip = :zlib.gzip(:zlib.gzip(:binary.copy(<<0>>, 200_000)))
    request = request(1_000)
    response = response("gzip, gzip")

    assert {:halt, {request, response}} = Body.stream({:data, gzip}, {request, response})
    state = Req.Response.get_private(response, :crawler_body)

    assert state.overflow
    assert state.chunks == []
    assert state.size < 50_000
    assert {_request, %BodyTooLarge{max_body: 1_000}} = Body.finish({request, response})
  end

  test "layered overflow closes every inflate stream" do
    gzip = :zlib.gzip(:zlib.gzip(:binary.copy(<<0>>, 200_000)))

    assert trace_overflow(gzip) == 2 * @gzip_streams
  end

  test "a body with no bytes is empty in any encoding" do
    for encoding <- ["gzip", "deflate", "br", "gzip, deflate", "br, gzip"] do
      request = request(1_000)

      assert {_request, %{body: "", status: 200}} = Body.finish({request, response(encoding)})
      assert {_request, %{body: ""}} = finish("", encoding, 1_000)
      assert {_request, %{body: ""}} = finish("", encoding, 0)
    end
  end

  test "release closes an open inflate stream and can run again" do
    gzip = :zlib.gzip("page-body")
    chunk = binary_part(gzip, 0, byte_size(gzip) - 8)
    request = request(1_000)
    response = response("gzip")

    assert {:cont, {request, response}} = Body.stream({:data, chunk}, {request, response})
    state = Req.Response.get_private(response, :crawler_body)
    refute state.closed?
    [%{z: zlib, follower: follower}] = state.layers

    assert Body.release({request, response}) == :ok
    assert catch_error(:zlib.safeInflate(zlib, <<>>)) == :not_initialized
    assert catch_error(:zlib.safeInflate(follower, <<>>)) == :not_initialized
    assert Body.release({request, response}) == :ok
  end

  test "an unsupported encoding is rejected and a preset body is left unchanged" do
    assert {_request, %UnsupportedEncoding{encoding: "br"}} = finish("bytes", "br", 1000)

    request = request(10)
    response = Req.Response.new(status: 200, body: "ok")
    assert {_request, %{body: "ok"}} = Body.finish({request, response})
  end

  test "preset identity bodies obey the cap before iodata is flattened" do
    for body <- ["12345", ["12", [~c"34", "5"]]] do
      assert {_request, %BodyTooLarge{max_body: 4}} = preset(body, nil, 4)
    end

    assert {_request, %{body: "1234"}} = preset(["12", [~c"34"]], "identity", 4)
    assert {_request, %{body: ""}} = preset([], nil, 0)
    assert {_request, %BodyTooLarge{max_body: 0}} = preset([0], nil, 0)
  end

  test "preset encoded bodies use the same bounded decoder as streamed bodies" do
    body = "a complete page"

    for {encoded, encoding} <- [
          {:zlib.gzip(body), "gzip"},
          {deflate(body), "deflate"},
          {deflate(:zlib.gzip(body)), "gzip, deflate"}
        ] do
      assert {_request, %{body: ^body}} = preset(encoded, encoding, 1000)
      assert {_request, %{body: ^body}} = preset([encoded], encoding, 1000)
    end
  end

  test "preset decompression rejects oversized and incomplete output" do
    gzip = :zlib.gzip(:binary.copy(<<0>>, 200_000))
    truncated = binary_part(gzip, 0, byte_size(gzip) - 5)

    assert {_request, %BodyTooLarge{max_body: 1000}} = preset([gzip], "gzip", 1000)

    assert {_request, %UnsupportedEncoding{encoding: "gzip"}} =
             preset(truncated, "gzip", 300_000)
  end

  test "preset decoding closes every inflate stream on success and failure" do
    gzip = :zlib.gzip(:zlib.gzip(:binary.copy(<<0>>, 200_000)))

    for max <- [1000, 300_000] do
      assert trace_closes(fn -> preset(gzip, "gzip, gzip", max) end) == 2 * @gzip_streams
    end

    assert trace_closes(fn -> preset("invalid gzip", "gzip", 1000) end) == @gzip_streams
  end

  test "streamed iodata obeys the identity and decoded cap" do
    assert decode(["12", [~c"34"]], nil, 4) == "1234"

    assert {_request, %BodyTooLarge{max_body: 4}} = finish(["12", ~c"345"], nil, 4)

    assert {_request, %BodyTooLarge{max_body: 4}} =
             finish([:zlib.gzip("12345")], "gzip", 4)
  end

  defmodule Port do
    @moduledoc false

    # Answers the body's credit requests: grants up to the context's `:allowed`
    # capacity, and reports every request to the test.

    def fund_body(%{allowed: allowed, test: test}, capacity) do
      send(test, {:fund, capacity})
      if capacity <= allowed, do: :ok, else: {:error, {:limit, :max_retained_bytes}}
    end

    def narrow_body(%{test: test}, capacity) do
      send(test, {:narrow, capacity})
      :ok
    end
  end

  # The response structure beyond its body bytes.
  @overhead 16_384

  for encoding <- [nil, "gzip", "gzip, gzip"] do
    test "flattening a #{inspect(encoding)} body is funded beside its chunks, then narrowed" do
      body = random(600_000)
      encoded = encode(body, unquote(encoding))
      acc = {streaming(1_000_000, 10_000_000, 65_536), response(unquote(encoding))}

      acc =
        Enum.reduce(chunks(encoded, 50_000), acc, fn chunk, acc ->
          assert {:cont, acc} = Body.stream({:data, chunk}, acc)
          acc
        end)

      assert {request, %{body: ^body} = response} = Body.finish(acc)
      assert Enum.max(requests(:fund)) >= 2 * byte_size(body) + @overhead

      # The chunks are gone, so only the body itself stays funded.
      assert Req.Response.get_private(response, :crawler_body).chunks == []
      assert {_request, %{body: ^body}} = Body.narrow({request, response})
      assert requests(:narrow) == [byte_size(body) + @overhead]
    end
  end

  test "a body whose copy cannot be funded is refused instead of copied" do
    body = random(600_000)
    # The chunks fit, but not the copy beside them.
    allowed = 1_000_000 + @overhead
    acc = {streaming(1_000_000, allowed, 65_536), response(nil)}

    acc =
      Enum.reduce(chunks(body, 50_000), acc, fn chunk, acc ->
        assert {:cont, acc} = Body.stream({:data, chunk}, acc)
        acc
      end)

    assert {_request, %Crawler.HTTP.Failure{reason: {:limit, :max_retained_bytes}}} =
             Body.finish(acc)
  end

  test "a decoder produces no output before that output is funded" do
    gzip = :zlib.gzip(:binary.copy("output", 100_000))

    # Too little is funded for one decoder output, and no more is granted.
    request = streaming(1_000_000, 0, 1_000)

    events =
      trace_inflates(fn ->
        assert {:halt, acc} = Body.stream({:data, gzip}, {request, response("gzip")})

        assert {_request, %Crawler.HTTP.Failure{reason: {:limit, :max_retained_bytes}}} =
                 Body.finish(acc)
      end)

    assert [{:fund, _}] = events
  end

  test "a decoder's output, its input, and the kept chunks are funded together" do
    body = :binary.copy("output", 50_000)
    gzip = :zlib.gzip(:zlib.gzip(body))
    request = streaming(1_000_000, 10_000_000, 1_000)

    events =
      trace_inflates(fn ->
        assert {:cont, acc} = Body.stream({:data, gzip}, {request, response("gzip, gzip")})
        assert {_request, %{body: ^body}} = Body.finish(acc)
      end)

    # Each call may produce one 16 KB output of either decoder.
    funded =
      Enum.reduce(events, 1_000, fn
        {:fund, capacity}, funded -> max(funded, capacity - @overhead)
        :inflate, funded -> assert(funded >= byte_size(gzip) + 2 * 16_384) && funded
      end)

    assert Enum.count(events, &(&1 == :inflate)) > byte_size(body) / 16_384
    assert funded >= 2 * byte_size(body)
  end

  # An adapter can stream a body and also return it in the response. Flattening
  # must not keep that copy alive beside the chunks and the flattened body.
  for streamed? <- [true, false, :installed] do
    test "the encoded body is dead when the copy is funded (streamed: #{streamed?})" do
      test = self()

      spawn_link(fn ->
        acc = encoded(test, unquote(streamed?))
        result = Body.finish(acc)
        send(test, {:finished, match?({_, %Req.Response{}}, result)})
      end)

      assert_receive {:finished, true}
      assert_received {:encoded, size}
      live = received(:live)
      assert live != []
      refute Enum.any?(List.last(live), &(&1 == size))
    end
  end

  defmodule LivePort do
    def fund_body(%{test: test}, _capacity) do
      :erlang.garbage_collect()
      {:binary, binaries} = Process.info(self(), :binary)
      send(test, {:live, Enum.map(binaries, &elem(&1, 1))})
      :ok
    end
  end

  defp encoded(test, streamed?) do
    # Compressible, so that flattening needs more credit than decoding did.
    gzip = :zlib.gzip([random(400_000), :binary.copy(<<0>>, 400_000)])
    send(test, {:encoded, byte_size(gzip)})

    request =
      900_000
      |> request()
      |> Req.Request.put_private(:crawler_execution_context, %{
        body_receipt: make_ref(),
        body_funded: 1_000,
        port: LivePort,
        streams?: streamed? != false,
        test: test
      })

    response = response("gzip")

    case streamed? do
      # The installed callback also keeps state for a send that never finishes.
      :installed ->
        request = Req.Request.put_private(request, :crawler_cleanup, :body_test_cleanup)
        {:cont, acc} = Exchange.stream({:data, gzip}, {request, %{response | body: gzip}})
        assert Process.get(:body_test_cleanup)
        acc

      true ->
        {:cont, {request, response}} = Body.stream({:data, gzip}, {request, response})
        {request, %{response | body: gzip}}

      false ->
        {request, %{response | body: gzip}}
    end
  end

  defp received(tag) do
    receive do
      {^tag, value} -> [value | received(tag)]
    after
      0 -> []
    end
  end

  test "a gzip payload is funded for its input, its output, and its flattened copy" do
    body = random(200_000)
    gzip = :zlib.gzip(body)
    test = self()

    fund = fn capacity ->
      send(test, {:fund, capacity})
      :ok
    end

    credit = %{input: byte_size(gzip), funded: byte_size(gzip), fund: fund}

    events =
      trace_inflates(fn ->
        assert {:ok, ^body} = Body.gunzip(gzip, 1_000_000, nil, credit)
      end)

    assert {:fund, first} = hd(events)
    assert first >= byte_size(gzip) + 16_384 + @overhead
    assert Enum.max(requests(:fund)) >= byte_size(gzip) + 2 * byte_size(body) + @overhead
  end

  test "a gzip payload that cannot be funded produces no output" do
    gzip = :zlib.gzip(:binary.copy("output", 100_000))
    refusal = {:limit, :max_retained_bytes}
    credit = %{input: 0, funded: 0, fund: fn _capacity -> {:error, refusal} end}

    events =
      trace_inflates(fn ->
        assert Body.gunzip(gzip, 1_000_000, nil, credit) == {:error, refusal}
      end)

    assert events == []
  end

  defp streaming(max, allowed, funded) do
    max
    |> request()
    |> Req.Request.put_private(:crawler_execution_context, %{
      body_receipt: make_ref(),
      body_funded: funded,
      port: Port,
      streams?: true,
      allowed: allowed,
      test: self()
    })
  end

  defp requests(tag) do
    receive do
      {^tag, capacity} -> [capacity | requests(tag)]
    after
      0 -> []
    end
  end

  # The credit requests and decoder calls of `fun`, in order.
  defp trace_inflates(fun) do
    :global.trans({:crawler_zlib_close_trace, self()}, fn ->
      :erlang.trace_pattern({:zlib, :safeInflate, 2}, true, [])
      test = self()

      tracer =
        spawn_link(fn ->
          inflate_events(test, [])
        end)

      try do
        :erlang.trace(test, true, [:call, :send, {:tracer, tracer}])
        fun.()
      after
        :erlang.trace(test, false, [:call, :send])
        :erlang.trace_pattern({:zlib, :safeInflate, 2}, false, [])
      end

      delivered = :erlang.trace_delivered(test)
      assert_receive {:trace_delivered, ^test, ^delivered}
      send(tracer, :report)
      assert_receive {:inflate_events, events}
      events
    end)
  end

  defp inflate_events(test, events) do
    receive do
      {:trace, ^test, :call, {:zlib, :safeInflate, _}} ->
        inflate_events(test, [:inflate | events])

      {:trace, ^test, :send, {:fund, capacity}, _to} ->
        inflate_events(test, [{:fund, capacity} | events])

      :report ->
        send(test, {:inflate_events, Enum.reverse(events)})

      _other ->
        inflate_events(test, events)
    end
  end

  defp random(size), do: :crypto.strong_rand_bytes(size)

  defp chunks(binary, size) when byte_size(binary) <= size, do: [binary]

  defp chunks(binary, size) do
    <<chunk::binary-size(size), rest::binary>> = binary
    [chunk | chunks(rest, size)]
  end

  defp encode(body, nil), do: body
  defp encode(body, "gzip"), do: :zlib.gzip(body)
  defp encode(body, "gzip, gzip"), do: :zlib.gzip(:zlib.gzip(body))

  # StreamHeadersTest traces this same global pattern. :global.trans/2
  # reads {ResourceId, LockRequesterId}. A shared requester id grants the
  # lock to every caller, so this process has to be the requester.
  defp trace_overflow(gzip) do
    trace_closes(fn ->
      Body.stream({:data, gzip}, {request(1_000), response("gzip, gzip")})
    end)
  end

  defp trace_closes(fun) do
    :global.trans({:crawler_zlib_close_trace, self()}, fn ->
      :erlang.trace_pattern({:zlib, :close, 1}, true, [])

      try do
        count_closes(fun)
      after
        :erlang.trace_pattern({:zlib, :close, 1}, false, [])
      end
    end)
  end

  defp count_closes(fun) do
    parent = self()

    pid =
      spawn(fn ->
        :erlang.trace(self(), true, [:call, {:tracer, parent}])
        fun.()
        send(parent, :done)
      end)

    assert_receive :done
    close_count(pid)
  end

  defp decode(data, encoding, max) do
    {_request, response} = finish(data, encoding, max)
    response.body
  end

  defp decode_chunks(chunks, encoding, max) do
    request = request(max)
    response = response(encoding)

    {request, response} =
      Enum.reduce(chunks, {request, response}, fn chunk, acc ->
        assert {:cont, acc} = Body.stream({:data, chunk}, acc)
        acc
      end)

    {_request, response} = Body.finish({request, response})
    response.body
  end

  defp finish(data, encoding, max) do
    request = request(max)
    response = response(encoding)

    {request, response} =
      case Body.stream({:data, data}, {request, response}) do
        {:cont, acc} -> acc
        {:halt, acc} -> acc
      end

    Body.finish({request, response})
  end

  defp preset(data, encoding, max) do
    Body.finish({request(max), %{response(encoding) | body: data}})
  end

  defp request(max) do
    [url: "http://example.test/page"]
    |> Req.new()
    |> Req.Request.register_options([:crawler_max_body])
    |> Req.Request.merge_options(crawler_max_body: max)
  end

  defp response(nil), do: Req.Response.new(status: 200)

  defp response(encodings) do
    headers =
      encodings
      |> List.wrap()
      |> Enum.map(&{"content-encoding", &1})

    Req.Response.new(status: 200, headers: headers)
  end

  defp deflate(data) do
    zlib = :zlib.open()
    :zlib.deflateInit(zlib)
    compressed = :zlib.deflate(zlib, data, :finish)
    :zlib.deflateEnd(zlib)
    :zlib.close(zlib)
    IO.iodata_to_binary(compressed)
  end
end

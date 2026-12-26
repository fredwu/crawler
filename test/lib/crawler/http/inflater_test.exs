defmodule Crawler.HTTP.InflaterTest do
  use ExUnit.Case, async: true

  alias Crawler.Deadline
  alias Crawler.HTTP.Inflater

  @zeros <<0::64>>

  test "input that is not gzip is refused, whatever trailer it seems to have" do
    for data <- [
          @zeros,
          "NOT GZIP" <> @zeros <> "trailing",
          "GARBAGE" <> @zeros <> :zlib.gzip("injected"),
          <<31, 139>> <> @zeros <> @zeros,
          # A header with these zeros in its extra field, then no deflate data.
          header(@zeros) <> <<255>> <> @zeros <> :zlib.gzip("injected")
        ] do
      assert_every_split(data, :error)
    end
  end

  test "a member ends where zlib ends it, not at the first bytes that look like its trailer" do
    for {data, body} <- [
          {empty(@zeros) <> :zlib.gzip("second"), "second"},
          {<<31, 139, 8, 0, 0::48, 0, 0, 0, 255, 255, 3, 0, 0::64>> <> :zlib.gzip("hello"),
           "hello"},
          {empty(<<0::160>>) <> empty(<<1, 0::96, 1>>) <> :zlib.gzip("a"), "a"},
          {empty("") <> <<0::96>> <> empty(@zeros) <> "garbage", ""},
          {:zlib.gzip("one") <> :zlib.gzip("one") <> <<0>> <> :zlib.gzip(""), "oneone"},
          {trailer_in_extra("payload") <> :zlib.gzip("next"), "payloadnext"},
          {trailer_in_name("payload") <> trailer_in_name("page"), "payloadpage"},
          {empty(<<0::size(9_000)-unit(8)>>) <> :zlib.gzip("last"), "last"}
        ] do
      assert_every_split(data, {:ok, body})
    end
  end

  test "a corrupt trailer is refused, and so is one that is cut" do
    for member <- [:zlib.gzip("page"), empty(@zeros), trailer_in_extra("page")],
        rest <- ["", :zlib.gzip("next"), member] do
      size = byte_size(member)

      for at <- (size - 8)..(size - 1) do
        <<head::binary-size(at), byte, tail::binary>> = member
        assert_every_split(head <> <<Bitwise.bxor(byte, 64)>> <> tail <> rest, :error)
        assert_every_split(head, :error)
      end
    end
  end

  # `:zlib.gunzip/1` reads members that touch each other, and refuses anything else.
  test "generated members decode as zlib decodes them, in any chunks" do
    :rand.seed(:exsss, {25, 26, 28})

    for _ <- 1..400 do
      members = for _ <- 1..Enum.random(1..5), do: member()
      data = IO.iodata_to_binary(members)
      {:ok, body} = gunzip(data)

      assert inflate([data]) == {:ok, body}
      assert inflate(cut(data)) == {:ok, body}

      padding = <<0::size(Enum.random(1..99))-unit(8)>>
      assert inflate(cut(data <> padding <> data)) == {:ok, body <> body}

      # A later member that does not begin as one is garbage, which ends the body.
      {whole, [member | rest]} = Enum.split(members, Enum.random(0..(length(members) - 1)))
      {at, damaged} = damage(member)

      expected =
        if at < 2 and whole != [], do: gunzip(whole), else: gunzip([whole, damaged, rest])

      assert inflate(cut(IO.iodata_to_binary([whole, damaged, rest]))) == expected
    end
  end

  test "each output is bounded and each call checks the deadline" do
    zeros = :binary.copy(<<0>>, 1_000_000)
    gzip = :zlib.gzip(zeros) <> :zlib.gzip(zeros)
    decoder = Inflater.open(:gzip, nil)

    {:continue, output, decoder} = Inflater.next(decoder, gzip)
    assert IO.iodata_length(output) == 16_384

    expired = %Deadline{at: Deadline.now() - 1, kind: :run}
    assert Inflater.next(%{decoder | deadline: expired}, []) == {:error, {:deadline, :run}}

    {:ok, outputs, decoder} = drain(decoder, Inflater.next(decoder, []), [])
    assert Enum.all?(outputs, &(IO.iodata_length(&1) <= 16_384))
    assert IO.iodata_length(outputs) == 2_000_000 - 16_384
    assert Inflater.complete?(decoder)
    Inflater.close(decoder)
  end

  test "deflate data ends with its stream" do
    data = :zlib.compress("page")

    for chunks <- [[data], bytes(data), [data, "garbage"], [data <> "garbage"]] do
      assert inflate(chunks, :deflate) == {:ok, "page"}
    end

    assert inflate([binary_part(data, 0, byte_size(data) - 1)], :deflate) == :error
    assert inflate(["garbage"], :deflate) == :error
  end

  defp gunzip(data) do
    {:ok, :zlib.gunzip(data)}
  rescue
    _error -> :error
  end

  defp assert_every_split(data, expected) do
    assert inflate([data]) == expected
    assert inflate(bytes(data)) == expected

    for at <- 1..(byte_size(data) - 1)//1 do
      <<head::binary-size(at), tail::binary>> = data
      assert {at, inflate([head, tail])} == {at, expected}
    end
  end

  defp inflate(chunks, encoding \\ :gzip) do
    decoder = Inflater.open(encoding, nil)

    result =
      Enum.reduce_while(chunks, {:ok, [], decoder}, fn chunk, {:ok, outputs, decoder} ->
        case drain(decoder, Inflater.next(decoder, chunk), outputs) do
          {:ok, _outputs, _decoder} = result -> {:cont, result}
          :error -> {:halt, :error}
        end
      end)

    with {:ok, outputs, decoder} <- result do
      complete? = Inflater.complete?(decoder)
      Inflater.close(decoder)
      if complete?, do: {:ok, outputs |> Enum.reverse() |> IO.iodata_to_binary()}, else: :error
    end
  end

  defp drain(_decoder, {:continue, output, decoder}, outputs),
    do: drain(decoder, Inflater.next(decoder, []), [output | outputs])

  defp drain(_decoder, {:finished, output, decoder}, outputs),
    do: {:ok, [output | outputs], decoder}

  defp drain(decoder, :error, _outputs) do
    Inflater.close(decoder)
    :error
  end

  defp bytes(data), do: for(<<byte <- data>>, do: <<byte>>)

  defp header(extra),
    do: <<31, 139, 8, 4, 0::32, 0, 255, byte_size(extra)::little-16, extra::binary>>

  defp empty(extra), do: header(extra) <> <<3, 0>> <> @zeros

  # These have the bytes of the real trailer before the end of the member too.
  defp trailer_in_extra(body) do
    trailer = trailer(body)
    header(trailer <> trailer) <> :zlib.zip(body) <> trailer
  end

  # The size of a short body has three zeros: the ends of the name and of the comment,
  # and the first byte of an empty block.
  defp trailer_in_name(body) do
    trailer = <<name::binary-size(5), 0, 0, 0>> = trailer(body)
    refute name =~ <<0>>
    <<31, 139, 8, 24, 0::48>> <> name <> <<0, 0, 0, 0, 0, 255, 255>> <> :zlib.zip(body) <> trailer
  end

  defp member do
    body =
      case Enum.random(1..6) do
        1 -> ""
        2 -> :rand.bytes(Enum.random(1..40))
        3 -> :binary.copy(<<Enum.random(0..255)>>, Enum.random(1..70_000))
        4 -> :rand.bytes(Enum.random([8_170, 8_192, 16_384, 20_000]))
        _ -> :binary.copy("page ", Enum.random(1..50))
      end

    case Enum.random(1..3) do
      1 -> :zlib.gzip(body)
      2 -> trailer_in_extra(body)
      3 -> header(<<0::size(Enum.random(0..30))-unit(8)>>) <> stored(body) <> trailer(body)
    end
  end

  defp trailer(body), do: <<:erlang.crc32(body)::little-32, byte_size(body)::little-32>>

  # Stored blocks keep zeros and a trailer in the body as they are. The first is empty.
  defp stored(body) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :none, :deflated, -15, 8, :default)
    blocks = [:zlib.deflate(z, "", :full), :zlib.deflate(z, body, :finish)]
    :zlib.close(z)
    IO.iodata_to_binary([<<0, 0, 0, 255, 255>>, blocks])
  end

  defp cut(data) when byte_size(data) < 2, do: [data]

  defp cut(data) do
    size = min(byte_size(data), Enum.random([1, 10, 100, 8_192, 10_000, 100_000]))
    size = if byte_size(data) > 1_000, do: max(size, 100), else: size
    <<head::binary-size(size), tail::binary>> = data
    [head | cut(tail)]
  end

  defp damage(data) do
    at = Enum.random(0..(byte_size(data) - 1))
    <<head::binary-size(at), byte, tail::binary>> = data
    {at, head <> <<Bitwise.bxor(byte, Enum.random(1..255))>> <> tail}
  end
end

# These tests trace functions of the whole VM.
defmodule Crawler.HTTP.InflaterWorkTest do
  use ExUnit.Case, async: false

  alias Crawler.HTTP.Inflater
  alias Crawler.TraceHelpers

  test "the work grows with the input, not with the members or their extra fields" do
    zeros = <<0::size(60_000)-unit(8)>>
    tiny = :zlib.gzip("a")
    padded = <<31, 139, 8, 4, 0::48, 60_000::little-16, zeros::binary, 3, 0, 0::64>>

    for {member, calls} <- [{tiny, 5}, {padded, 30}], count <- [1, 10, 1_000] do
      data = String.duplicate(member, count)
      decoder = Inflater.open(:gzip, nil)

      assert {_decoder, made} =
               TraceHelpers.calls_to(:zlib, :safeInflate, 2, fn -> run(decoder, data) end)

      assert made <= calls * count
      Inflater.close(decoder)
    end
  end

  defp run(decoder, data) do
    case Inflater.next(decoder, data) do
      {:continue, _output, decoder} -> run(decoder, [])
      {:finished, _output, decoder} -> decoder
    end
  end
end

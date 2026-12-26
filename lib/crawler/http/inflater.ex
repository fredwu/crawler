defmodule Crawler.HTTP.Inflater do
  @moduledoc false

  # One gzip or deflate decoder, fed input by input, with one output for each call.
  #
  # A gzip body can have several members. zlib refuses input after the end of one,
  # and tells neither where that end is nor how it differs from corrupt data. So the
  # end is found by the trailer, which has the checksum and the size of the member's
  # output. Zeros after a member are padding. Anything else that does not begin a
  # member ends the body, as in browsers and gzip.

  alias Crawler.Deadline

  @trailer 8

  def open(encoding, deadline) when encoding in [:gzip, :deflate] do
    z = :zlib.open()
    if encoding == :gzip, do: :zlib.inflateInit(z, 16 + 15, :error), else: :zlib.inflateInit(z)
    member(%{z: z, encoding: encoding, deadline: deadline, state: :open, fed?: false})
  end

  # `chunk` is the input that zlib has not consumed yet, from the start of the member
  # if that is in it. `tail` is the end of the input before, where a trailer can begin.
  defp member(decoder),
    do: Map.merge(decoder, %{state: :open, checksum: 0, size: 0, tail: <<>>, chunk: <<>>})

  @doc """
  Decodes `data`, and with `[]` what is left of the earlier input. `:continue` means
  that more of it is left.
  """
  def next(decoder, data) do
    data = if is_binary(data), do: data, else: IO.iodata_to_binary(data)

    with :ok <- check(decoder.deadline) do
      case decode(%{decoder | fed?: decoder.fed? or data != <<>>}, data) do
        {:continue, [], decoder} -> next(decoder, <<>>)
        {:member, rest, decoder} -> next(decoder, rest)
        result -> result
      end
    end
  end

  defp check(nil), do: :ok
  defp check(deadline), do: Deadline.check(deadline)

  defp decode(%{state: :ended} = decoder, _data), do: {:finished, [], decoder}

  defp decode(%{state: {:between, held}} = decoder, data) do
    case skip_padding(if held == <<>>, do: data, else: held <> data) do
      <<31, 139, _rest::binary>> = rest ->
        :ok = :zlib.inflateReset(decoder.z)
        {:member, rest, member(decoder)}

      held when held in [<<>>, <<31>>] ->
        {:finished, [], %{decoder | state: {:between, held}}}

      _garbage ->
        {:finished, [], %{decoder | state: :ended}}
    end
  end

  defp decode(%{encoding: :deflate} = decoder, data) do
    with {status, output} <- inflate(decoder.z, data), do: {status, output, decoder}
  end

  defp decode(%{encoding: :gzip} = decoder, data) do
    decoder = if data == <<>>, do: decoder, else: %{decoder | chunk: data}

    case inflate(decoder.z, data) do
      {status, output} ->
        checksum = :erlang.crc32(decoder.checksum, output)
        size = decoder.size + IO.iodata_length(output)
        decoder = %{decoder | checksum: checksum, size: size}
        {status, output, if(status == :finished, do: consumed(decoder), else: decoder)}

      :error ->
        with {:ok, rest} <- after_trailer(decoder),
             do: {:member, rest, %{decoder | state: {:between, <<>>}}}
    end
  end

  defp inflate(z, data) do
    case :zlib.safeInflate(z, data) do
      {status, output} when status in [:finished, :continue] -> {status, output}
      {:need_dictionary, _dictionary, _output} -> :error
    end
  catch
    _kind, _reason -> :error
  end

  defp consumed(%{tail: tail, chunk: chunk} = decoder),
    do: %{decoder | tail: last_bytes(tail <> last_bytes(chunk)), chunk: <<>>}

  defp last_bytes(binary) do
    size = min(byte_size(binary), @trailer)
    :binary.copy(binary_part(binary, byte_size(binary), -size))
  end

  defp after_trailer(%{tail: tail, chunk: chunk} = decoder) do
    trailer = <<decoder.checksum::little-32, decoder.size::little-32>>
    head = binary_part(chunk, 0, min(byte_size(chunk), @trailer))

    case :binary.match(tail <> head, trailer) do
      {at, @trailer} ->
        {:ok, drop(chunk, at + @trailer - byte_size(tail))}

      :nomatch ->
        case :binary.match(chunk, trailer) do
          {at, @trailer} -> {:ok, drop(chunk, at + @trailer)}
          :nomatch -> :error
        end
    end
  end

  defp drop(binary, size), do: binary_part(binary, size, byte_size(binary) - size)

  defp skip_padding(<<0, rest::binary>>), do: skip_padding(rest)
  defp skip_padding(rest), do: rest

  @doc "Whether the input ended with its encoding. No input is an empty body."
  def complete?(%{fed?: false}), do: true
  def complete?(%{state: state}) when state != :open, do: true

  # `:finished` only says that the input is consumed. This checks the trailer.
  def complete?(%{z: z}) do
    :zlib.inflateEnd(z)
    true
  catch
    _kind, _reason -> false
  end

  # A stream that is closed already raises.
  def close(%{z: z}) do
    :zlib.close(z)
  catch
    _kind, _reason -> :ok
  end
end

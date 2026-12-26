defmodule Crawler.HTTP.Inflater do
  @moduledoc false

  # One gzip or deflate decoder, fed input by input, with one output for each call.
  #
  # A gzip body can have several members, and `:zlib` does not tell where one ends.
  # So a gzip decoder has two streams that read the same input, piece by piece:
  #
  #   * `z` gives the output. It ignores input after the end of the member, so its
  #     errors always mean corrupt data.
  #   * `follower` reads a piece after `z` accepted it, and refuses input after the
  #     end of the member. So its errors always mean that the member ended before.
  #
  # A member ends with the checksum and the size of its output. These bytes can also
  # occur before the end. So the follower stops after each place where they occur,
  # and gets the next byte alone: it refuses that byte only at the true end. The extra
  # field of a header can be full of such places, so the follower reads it at once.
  #
  # Zeros after a member are padding. Anything else that does not begin a member
  # ends the body, as in browsers and gzip.

  import Bitwise

  alias Crawler.Deadline

  # The fixed part of a header, with the length of the extra field, if it has one.
  @header 12
  @trailer 8
  # Bounds the work between two deadline checks.
  @piece 8192

  def open(encoding, deadline) when encoding in [:gzip, :deflate] do
    member(%{
      z: stream(encoding, :cut),
      follower: if(encoding == :gzip, do: stream(encoding, :error)),
      encoding: encoding,
      deadline: deadline,
      fed?: false,
      input: <<>>
    })
  end

  defp stream(encoding, after_end) do
    z = :zlib.open()
    :zlib.inflateInit(z, if(encoding == :gzip, do: 16 + 15, else: 15), after_end)
    z
  end

  # `skip` is what `input` still has of the header up to the end of its extra field.
  # `tail` is the end of the member's input before `input`, where a trailer can begin.
  defp member(decoder),
    do: Map.merge(decoder, %{state: :header, checksum: 0, size: 0, skip: 0, tail: <<>>})

  @doc """
  Decodes `data`, and with `[]` what is left of the earlier input. `:continue` means
  that more of it is left.
  """
  def next(decoder, data) do
    data = if is_binary(data), do: data, else: IO.iodata_to_binary(data)
    decoder |> feed(data) |> advance()
  end

  defp feed(decoder, <<>>), do: decoder
  defp feed(%{input: <<>>} = decoder, data), do: %{decoder | input: data, fed?: true}
  defp feed(%{input: held} = decoder, data), do: %{decoder | input: held <> data}

  defp advance(decoder) do
    with :ok <- check(decoder.deadline) do
      case decode(decoder) do
        {:continue, [], decoder} -> advance(decoder)
        result -> result
      end
    end
  end

  defp check(nil), do: :ok
  defp check(deadline), do: Deadline.check(deadline)

  defp decode(%{encoding: :deflate} = decoder) do
    with {status, output} <- inflate(decoder.z, decoder.input),
         do: {status, output, %{decoder | input: <<>>}}
  end

  defp decode(%{state: :header, input: input} = decoder) when byte_size(input) < @header,
    do: {:finished, [], %{decoder | input: :binary.copy(input)}}

  defp decode(
         %{state: :header, input: <<_::24, flags, _::48, length::little-16, _::binary>>} = decoder
       ) do
    skip = if (flags &&& 4) == 0, do: 0, else: @header + length
    {:continue, [], %{decoder | state: :open, skip: skip}}
  end

  defp decode(%{state: :open, input: <<>>} = decoder), do: {:finished, [], decoder}
  defp decode(%{state: :open} = decoder), do: produce(decoder, piece(decoder))
  defp decode(%{state: :producing} = decoder), do: produce(decoder, <<>>)

  defp decode(%{state: :following, input: input, tail: tail} = decoder) do
    piece = piece(decoder)
    skip = min(decoder.skip, byte_size(piece))
    :ok = discard(decoder.follower, binary_part(piece, 0, skip))
    window = if tail == <<>>, do: piece, else: tail <> piece

    case follow(decoder, window, byte_size(tail) + skip) do
      {:ended, at} ->
        {:continue, [], %{decoder | state: :between, input: drop(input, at - byte_size(tail))}}

      :open ->
        input = drop(input, byte_size(piece))
        decoder = %{decoder | state: :open, input: input, skip: decoder.skip - skip}
        {:continue, [], %{decoder | tail: last_bytes(window)}}
    end
  end

  defp decode(%{state: :between} = decoder) do
    case skip_padding(decoder.input) do
      <<31, 139, _rest::binary>> = input ->
        :ok = :zlib.inflateReset(decoder.z)
        :ok = :zlib.inflateReset(decoder.follower)
        {:continue, [], member(%{decoder | input: input})}

      held when held in [<<>>, <<31>>] ->
        {:finished, [], %{decoder | input: :binary.copy(held)}}

      _garbage ->
        {:finished, [], %{decoder | state: :ended, input: <<>>}}
    end
  end

  defp decode(%{state: :ended} = decoder), do: {:finished, [], %{decoder | input: <<>>}}

  defp piece(%{input: input}), do: binary_part(input, 0, min(byte_size(input), @piece))

  # The follower waits for the next step, when this output is no longer live here.
  defp produce(decoder, data) do
    with {status, output} <- inflate(decoder.z, data) do
      checksum = :erlang.crc32(decoder.checksum, output)
      size = decoder.size + IO.iodata_length(output)
      state = if status == :finished, do: :following, else: :producing
      {:continue, output, %{decoder | state: state, checksum: checksum, size: size}}
    end
  end

  # Finds the end of the member in `window`, of which the follower has read `at` bytes.
  # If the member ends there, `checksum` and `size` are those of its whole output.
  defp follow(_decoder, window, at) when at == byte_size(window), do: :open

  defp follow(decoder, window, at) do
    case discard(decoder.follower, binary_part(window, at, 1)) do
      :ok ->
        next = next_trailer_end(decoder, window, at + 1)
        :ok = discard(decoder.follower, binary_part(window, at + 1, next - at - 1))
        follow(decoder, window, next)

      :error ->
        {:ended, at}
    end
  end

  defp next_trailer_end(decoder, window, from) do
    trailer = <<decoder.checksum::little-32, decoder.size::little-32>>
    start = max(from - @trailer, 0)

    case :binary.match(window, trailer, scope: {start, byte_size(window) - start}) do
      {at, @trailer} -> at + @trailer
      :nomatch -> byte_size(window)
    end
  end

  defp discard(_z, <<>>), do: :ok
  defp discard(z, data), do: z |> inflate(data) |> drain(z)

  defp drain({:continue, _output}, z), do: z |> inflate(<<>>) |> drain(z)
  defp drain({:finished, _output}, _z), do: :ok
  defp drain(:error, _z), do: :error

  defp inflate(z, data) do
    case :zlib.safeInflate(z, data) do
      {status, output} when status in [:finished, :continue] -> {status, output}
      {:need_dictionary, _dictionary, _output} -> :error
    end
  catch
    _kind, _reason -> :error
  end

  defp last_bytes(binary) do
    size = min(byte_size(binary), @trailer - 1)
    :binary.copy(binary_part(binary, byte_size(binary), -size))
  end

  defp drop(binary, size), do: binary_part(binary, size, byte_size(binary) - size)

  defp skip_padding(<<0, rest::binary>>), do: skip_padding(rest)
  defp skip_padding(rest), do: rest

  @doc "Whether the input ended with its encoding. No input is an empty body."
  def complete?(%{fed?: false}), do: true
  def complete?(%{state: state}) when state in [:between, :ended], do: true

  # `:finished` only says that the input is consumed. This checks the trailer.
  def complete?(%{z: z}) do
    :zlib.inflateEnd(z)
    true
  catch
    _kind, _reason -> false
  end

  def close(%{z: z, follower: follower}) do
    close_stream(z)
    if follower, do: close_stream(follower)
    :ok
  end

  # A stream that is closed already raises.
  defp close_stream(z) do
    :zlib.close(z)
  catch
    _kind, _reason -> :ok
  end
end

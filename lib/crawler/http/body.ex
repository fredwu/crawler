defmodule Crawler.HTTP.BodyTooLarge do
  @moduledoc false

  defexception max_body: nil

  @impl true
  def message(%{max_body: max_body}), do: "response exceeded #{max_body} bytes"
end

defmodule Crawler.HTTP.UnsupportedEncoding do
  @moduledoc false

  defexception encoding: nil

  @impl true
  def message(%{encoding: encoding}), do: "unsupported content-encoding: #{encoding}"
end

defmodule Crawler.HTTP.Body do
  @moduledoc false

  # Decodes and bounds a response body. A response with a receipt asks the
  # port to fund more credit before it allocates past what is funded:
  #
  #   * an adapter that delivers the whole body at once has the body bound
  #     (`max_body`) reserved before its request runs, on every hop;
  #   * a streaming adapter (the default Finch) is funded per chunk, before the
  #     chunk is kept;
  #   * a decoder is funded for its next output before it produces it, beside
  #     the encoded input it reads;
  #   * the flattened body is funded beside the chunks it copies.
  #
  # Once the chunk state is dropped, `narrow/1` returns the credit that the
  # finished body does not need.
  #
  # A body with no bytes is empty in any encoding. One that nothing reads, and that
  # cannot be decoded, is dropped: only its encoded bytes count, up to `max_body`.

  alias Crawler.Deadline
  alias Crawler.HTTP.BodyLimitExceeded
  alias Crawler.HTTP.Context
  alias Crawler.HTTP.DeadlineExceeded
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.Inflater

  @default_max 10_485_760
  # The response structure beyond its body bytes, as the fetch layer reserves it.
  @receipt_overhead 16_384
  # `:zlib.safeInflate/2` produces at most this much output per call.
  @inflate_output 16_384
  # These caps bound header tokenization and native decoder allocation before body decoding.
  @max_content_encoding_bytes 8192
  @max_content_encoding_layers 8
  # Minimum cumulative compressed input allowance before aborting zero-output floods.
  @min_encoded_input 65_536

  @doc """
  Reserves the body bound before a request whose adapter delivers the whole
  body at once. A streaming adapter needs no reservation.
  """
  def reserve(request) do
    case funding(request) do
      %{streams?: false, port: port} = context ->
        port.fund_body(context, bound(request, context) + @receipt_overhead)

      _ ->
        :ok
    end
  end

  @doc """
  Returns the credit that the hop's outcome does not need, after the chunk
  state is dropped. A kept body keeps its own bytes funded, and never less than
  the fetch layer reserved first.
  """
  def narrow({request, outcome} = result) do
    case funding(request) do
      nil ->
        result

      %{port: port, body_funded: initial} = context ->
        kept = max(initial, kept_bytes(outcome))

        # A hop that ended without a body did not record what it had funded.
        if funded_bytes(outcome) != kept,
          do: port.narrow_body(context, kept + @receipt_overhead)

        {request, put_funded(outcome, kept)}
    end
  end

  @doc "`read?` tells from the request and the response whether anything reads the body."
  def stream({:data, data}, {request, response}, read? \\ &read?/2) do
    case check_deadline(request, response) do
      :ok -> stream_data(data, request, response, read?)
      {:error, error} -> {:halt, Req.Request.halt(request, error)}
    end
  end

  defp read?(_request, _response), do: true

  defp stream_data(data, request, response, read?) do
    data = iodata(data)

    with {:ok, state} <- stream_state(request, response, data, read?),
         {:ok, state} <- consume(state, data) do
      {:cont, {request, put(response, state)}}
    else
      {:stop, state} -> {:halt, {request, put(response, close(state))}}
    end
  end

  defp stream_state(request, response, data, read?) do
    case state(response) do
      nil -> request |> open_body(response, read?) |> fund_length(response, data)
      state -> {:ok, state}
    end
  end

  # A body that names its length is funded, with the copy that flattens it, before
  # the rest arrives. It then waits for credit while it holds almost none. One
  # that arrives whole, in a binary of its own, needs no copy.
  defp fund_length(%{encoding: :identity, fund: fund, max: max} = state, response, data)
       when is_function(fund, 1) do
    with [value] <- Req.Response.get_header(response, "content-length"),
         {length, ""} when length >= 0 and length <= max <- Integer.parse(value),
         present = IO.iodata_length(data),
         true <- present <= max do
      whole? = is_binary(data) and present >= length and not shared?(data)
      fund_exactly(state, if(whole?, do: present, else: 2 * max(present, length)))
    else
      _ -> {:ok, state}
    end
  end

  defp fund_length(state, _response, _data), do: {:ok, state}

  def finish(result, read? \\ &read?/2)

  def finish({request, %Req.Response{} = response}, read?) do
    case state(response) do
      %{overflow: true} = state ->
        close(state)
        halt_stream(request, state)

      %{error: error} = state when not is_nil(error) ->
        close(state)
        halt_stream(request, state)

      state ->
        finish_response(request, response, state, read?)
    end
  end

  def finish(result, _read?), do: result

  @doc "The size of a finished body: decoded, or as it came if it was dropped."
  def size(%Req.Response{body: body} = response) do
    case state(response) do
      %{dropped?: true, input_total: bytes} -> bytes
      _ -> byte_size(body)
    end
  end

  @doc "What has arrived of a body that is not finished: its encoded or decoded size."
  def received(response) do
    case state(response) do
      nil -> 0
      state -> max(state.size, state.input_total)
    end
  end

  @doc """
  Inflates one gzip payload that arrived without `Content-Encoding`.

  Output is bounded by `max` bytes and by `deadline`, like a streamed body.
  `credit` funds it before it is allocated: `:input` bytes and `:funded` bytes
  are paid already, and `:fund` raises the paid capacity.
  """
  def gunzip(data, max, deadline, %{input: input, funded: funded, fund: fund}) do
    bytes = IO.iodata_length(data)

    if bytes > max_encoded_input(max) do
      {:error, {:limit, :max_body}}
    else
      state = %{
        blank(max, deadline)
        | layers: [layer(:gzip, deadline)],
          encoding: :gzip,
          whole?: true,
          input: input,
          input_total: bytes,
          funded: funded,
          fund: fund
      }

      result =
        case pull(state, data) do
          {:ok, state} -> flush(state)
          stop -> stop
        end

      result =
        case result do
          {:ok, state} -> state |> close() |> flatten()
          stop -> stop
        end

      case result do
        {:ok, body, _state} ->
          {:ok, body}

        {:stop, state} ->
          close(state)
          {:error, gunzip_error(state)}
      end
    end
  end

  defp gunzip_error(%{overflow: true}), do: {:limit, :max_body}
  defp gunzip_error(%{error: {:deadline, _kind} = reason}), do: reason
  defp gunzip_error(%{error: {:funding, reason}}), do: reason
  defp gunzip_error(_state), do: :invalid_gzip

  def check_deadline(request, response) do
    case check(deadline(request)) do
      :ok ->
        :ok

      {:error, {:deadline, kind}} ->
        release({request, response})
        {:error, %DeadlineExceeded{kind: kind, reason: {:deadline, kind}}}
    end
  end

  defp finish_response(request, response, state, read?) do
    case check_deadline(request, response) do
      :ok when is_nil(state) -> finish_unstreamed(request, response, read?)
      # An adapter can also return the encoded body that it streamed.
      :ok -> finish_stream(request, %{response | body: ""}, state)
      {:error, error} -> Req.Request.halt(request, error)
    end
  end

  # Redirect hops and failed transfers never reach finish/1.
  def release({_request, %Req.Response{} = response}) do
    response
    |> state()
    |> release_state()
  end

  def release(_other), do: :ok

  defp finish_unstreamed(request, response, read?) do
    state = open_body(request, response, read?)
    data = body_data(response.body)

    case consume(state, data) do
      {:ok, state} ->
        finish_stream(request, %{response | body: ""}, state)

      {:stop, state} ->
        close(state)
        halt_stream(request, state)
    end
  end

  defp release_state(nil), do: :ok
  defp release_state(%{closed?: true}), do: :ok

  defp release_state(state) when is_map(state) do
    close(state)
    :ok
  end

  defp release_state(_state), do: :ok

  # The transport has returned, so the encoded input is no longer live.
  defp finish_stream(request, response, state) do
    case %{state | input: 0} |> flush() |> drop_unread() do
      {:ok, state} ->
        state = close(state)

        with :ok <- check_deadline(request, response),
             {:ok, body, state} <- flatten(state) do
          {request, finished(response, body, state)}
        else
          {:stop, state} -> halt_stream(request, state)
          {:error, error} -> Req.Request.halt(request, error)
        end

      {:stop, state} ->
        close(state)
        halt_stream(request, state)
    end
  end

  defp halt_stream(request, %{overflow: true, max: max}) do
    Req.Request.halt(request, %Crawler.HTTP.BodyTooLarge{max_body: max})
  end

  defp halt_stream(request, %{error: {:limit, key}}) do
    Req.Request.halt(request, %BodyLimitExceeded{
      key: key,
      limit: encoding_limit(key),
      reason: {:limit, key}
    })
  end

  defp halt_stream(request, %{error: {:funding, reason}}),
    do: Req.Request.halt(request, Failure.new(reason))

  defp halt_stream(request, %{error: {:deadline, kind}}) do
    Req.Request.halt(request, %DeadlineExceeded{kind: kind, reason: {:deadline, kind}})
  end

  defp halt_stream(request, state) do
    Req.Request.halt(request, %Crawler.HTTP.UnsupportedEncoding{encoding: state.error})
  end

  # The flattened copy and the chunks it copies are live at once. A body that
  # arrived as one binary of its own is kept as it is.
  defp flatten(%{chunks: [[], body]} = state) when is_binary(body) do
    if shared?(body), do: copy(state), else: {:ok, body, state}
  end

  defp flatten(state), do: copy(state)

  # A part of a larger binary keeps all of it, for example the buffer of the
  # transport. The copy is funded beside the data that the adapter delivered.
  defp own(state, data) do
    if is_binary(data) and not shared?(data) do
      {:ok, data, state}
    else
      size = IO.iodata_length(data)

      cond do
        state.size + size > state.max -> {:ok, data, state}
        stop = deadline_stop(state) -> stop
        true -> own_copy(state, data, size)
      end
    end
  end

  defp deadline_stop(state) do
    case check(state.deadline) do
      :ok -> nil
      {:error, reason} -> {:stop, %{state | error: reason, chunks: []}}
    end
  end

  defp own_copy(state, data, size) do
    with {:ok, state} <- ensure(state, state.input + state.size + 2 * size),
         do: {:ok, copied(data), state}
  end

  # A list of one binary is that binary.
  defp copied(data) do
    binary = IO.iodata_to_binary(data)
    if shared?(binary), do: :binary.copy(binary), else: binary
  end

  defp shared?(body), do: :binary.referenced_byte_size(body) != byte_size(body)

  defp copy(state) do
    with {:ok, state} <- ensure(state, state.input + 2 * state.size),
         do: {:ok, IO.iodata_to_binary(state.chunks), state}
  end

  # The finished response no longer references the chunks.
  defp finished(response, body, state) do
    response = %{response | body: body}
    response |> put(%{state | chunks: []}) |> put_funded(state.funded)
  end

  defp put_funded(%Req.Response{} = response, funded) when is_integer(funded),
    do: Req.Response.put_private(response, :crawler_body_funded, funded)

  defp put_funded(outcome, _funded), do: outcome

  defp funded_bytes(%Req.Response{private: %{crawler_body_funded: funded}}), do: funded
  defp funded_bytes(_outcome), do: nil

  defp kept_bytes(%Req.Response{body: body}) when is_binary(body), do: byte_size(body)
  defp kept_bytes(_outcome), do: 0

  defp open_body(request, response, read?) do
    response
    |> open(max_body(request), deadline(request))
    |> Map.put(:read?, read?.(request, response))
    |> fund_with(request)
  end

  # A response with a receipt holds credit for `body_funded` bytes, or for the
  # body bound once `reserve/1` raised it.
  defp fund_with(state, request) do
    case funding(request) do
      nil ->
        state

      %{port: port} = context ->
        whole? = not context.streams?
        funded = if whole?, do: bound(request, context), else: context.body_funded
        %{state | whole?: whole?, funded: funded, fund: &port.fund_body(context, &1)}
    end
  end

  defp funding(request) do
    case Context.get(request) do
      %{body_receipt: receipt, body_funded: funded, port: _} = context
      when is_reference(receipt) and is_integer(funded) ->
        context

      _ ->
        nil
    end
  end

  defp bound(request, context), do: max(max_body(request), context.body_funded)

  defp open(response, max, deadline) do
    case codings(response) do
      {:error, {:limit, _key} = reason} ->
        %{blank(max, deadline) | error: reason}

      {:error, name} ->
        %{blank(max, deadline) | encoding: name}

      [] ->
        blank(max, deadline)

      codings ->
        layers = Enum.map(codings, &layer(&1, deadline))
        %{blank(max, deadline) | layers: layers, encoding: hd(layers).encoding}
    end
  end

  # A name instead of an atom in `:encoding` is one that no decoder supports.
  defp blank(max, deadline) do
    %{
      layers: [],
      deadline: deadline,
      encoding: :identity,
      read?: true,
      dropped?: false,
      chunks: [],
      size: 0,
      max: max,
      overflow: false,
      error: nil,
      closed?: false,
      finished?: false,
      # Encoded input that is live beside the output: the whole body, or the
      # chunk that a streaming adapter delivered last.
      input: 0,
      # Cumulative encoded input bytes read across all chunks.
      input_total: 0,
      whole?: false,
      funded: nil,
      fund: nil
    }
  end

  defp layer(encoding, deadline),
    do: Map.merge(Inflater.open(encoding, deadline), %{finished?: false, produced: 0})

  # RFC 9110 applies content-codings in listed order, so the last one is outermost.
  defp codings(response) do
    headers = Req.Response.get_header(response, "content-encoding")

    case encoding_header_size(headers, 0, 0) do
      :ok ->
        headers
        |> Enum.flat_map(&split_codings/1)
        |> decode_codings([], 0)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encoding_header_size([], _size, _count), do: :ok

  defp encoding_header_size([value | rest], size, count) do
    size = size + byte_size(value) + if(count == 0, do: 0, else: 1)

    if size > @max_content_encoding_bytes do
      {:error, {:limit, :content_encoding_bytes}}
    else
      encoding_header_size(rest, size, count + 1)
    end
  end

  defp split_codings(value) do
    value
    |> String.downcase()
    |> String.split(",")
    |> Enum.map(&String.trim/1)
  end

  defp decode_codings([], acc, _count), do: acc

  defp decode_codings([token | rest], acc, count) when token in ["", "identity"],
    do: decode_codings(rest, acc, count)

  defp decode_codings([token | rest], acc, count) do
    case classify_coding(token) do
      {:ok, _coding} when count == @max_content_encoding_layers ->
        {:error, {:limit, :content_encoding_layers}}

      {:ok, coding} ->
        decode_codings(rest, [coding | acc], count + 1)

      {:error, name} ->
        {:error, name}
    end
  end

  defp encoding_limit(:content_encoding_bytes), do: @max_content_encoding_bytes
  defp encoding_limit(:content_encoding_layers), do: @max_content_encoding_layers

  defp classify_coding("gzip"), do: {:ok, :gzip}
  defp classify_coding("x-gzip"), do: {:ok, :gzip}
  defp classify_coding("deflate"), do: {:ok, :deflate}
  defp classify_coding(other), do: {:error, other}

  defp all_finished?(layers), do: Enum.all?(layers, & &1.finished?)

  defp consume(%{overflow: true} = state, _data), do: {:stop, state}
  defp consume(%{error: error} = state, _data) when not is_nil(error), do: {:stop, state}

  defp consume(%{encoding: :identity} = state, data) do
    with {:ok, data, state} <- own(state, data), do: take(state, data)
  end

  defp consume(state, data) do
    bytes = IO.iodata_length(data)
    input_total = state.input_total + bytes

    if input_total > max_encoded_input(state.max) do
      {:stop, %{state | overflow: true, chunks: [], input_total: input_total}}
    else
      state
      |> with_input(bytes)
      |> Map.put(:input_total, input_total)
      |> decode(data)
      |> drop_unread()
    end
  end

  defp decode(%{dropped?: true} = state, _data), do: drop(state)

  defp decode(%{encoding: name, input_total: 0} = state, _data) when is_binary(name),
    do: {:ok, state}

  defp decode(%{encoding: name} = state, _data) when is_binary(name),
    do: {:stop, %{state | error: name}}

  defp decode(state, data), do: pull(state, data)

  # An encoding error of a body that nothing reads.
  defp drop_unread({:stop, %{read?: false, error: name} = state}) when is_binary(name),
    do: drop(%{close(state) | error: nil, dropped?: true, chunks: [], size: 0})

  defp drop_unread(result), do: result

  defp drop(%{input_total: bytes, max: max} = state) when bytes > max,
    do: {:stop, %{state | overflow: true}}

  defp drop(state), do: {:ok, state}

  defp max_encoded_input(max), do: max(max * 2, @min_encoded_input)

  defp with_input(%{whole?: true} = state, bytes),
    do: %{state | input: state.input + bytes}

  defp with_input(state, bytes), do: %{state | input: bytes}

  # Feeds one input through the decoders and keeps what comes out. Each output
  # passes through the inner layers before the next one is produced, so at most
  # one output per layer is live besides the kept chunks.
  defp pull(state, data) do
    case step(state.layers, data, state, true) do
      {:ok, layers, state} ->
        {:ok, %{state | layers: layers, finished?: all_finished?(layers)}}

      {:stop, state} ->
        {:stop, state}
    end
  end

  defp step([], data, state, _outer?) do
    with {:ok, state} <- take(state, data), do: {:ok, [], state}
  end

  # `:finished` means this input was consumed, not that the member is closed.
  # A later chunk still belongs to the same decoder.
  defp step([layer | rest], data, state, outer?) do
    with {:ok, state} <- ensure(state, state.input + state.size + workspace(state)),
         {status, output, layer} <- Inflater.next(layer, data) do
      bytes = IO.iodata_length(output)
      finished? = status == :finished or (not outer? and layer.finished?)
      layer = %{layer | produced: layer.produced + bytes, finished?: finished?}

      if layer.produced > state.max do
        size = max(state.size, layer.produced)
        {:stop, %{state | overflow: true, chunks: [], size: size}}
      else
        case step(rest, output, state, false) do
          {:ok, rest, state} when status == :continue -> step([layer | rest], [], state, outer?)
          {:ok, rest, state} -> {:ok, [layer | rest], state}
          stop -> stop
        end
      end
    else
      :error -> {:stop, %{state | error: Atom.to_string(layer.encoding), chunks: []}}
      {:error, reason} -> {:stop, %{state | error: reason, chunks: []}}
      {:stop, state} -> {:stop, state}
    end
  end

  defp workspace(state), do: @inflate_output * length(state.layers)

  defp take(state, output), do: deadline_stop(state) || take_output(state, output)

  defp take_output(state, output) do
    size = state.size + IO.iodata_length(output)

    if size > state.max do
      {:stop, %{state | overflow: true, chunks: [], size: size}}
    else
      with {:ok, state} <- ensure(state, state.input + size),
           do: {:ok, %{state | chunks: [state.chunks, output], size: size}}
    end
  end

  # Asks the port to fund `bytes` before they are allocated. Funding doubles
  # toward `max`, so a large body costs few Store calls.
  defp ensure(%{funded: funded} = state, bytes) when is_nil(funded) or bytes <= funded,
    do: {:ok, state}

  defp ensure(state, bytes), do: fund(state, max(min(2 * state.funded, state.max), bytes))

  defp fund_exactly(%{funded: funded} = state, bytes) when bytes <= funded, do: {:ok, state}
  defp fund_exactly(state, bytes), do: fund(state, bytes)

  defp fund(state, funded) do
    case state.fund.(funded + @receipt_overhead) do
      :ok -> {:ok, %{state | funded: funded}}
      {:error, reason} -> {:stop, %{state | error: {:funding, reason}, chunks: []}}
    end
  end

  defp flush(%{layers: []} = state), do: {:ok, state}

  defp flush(%{finished?: true} = state), do: commit(state)

  defp flush(state) do
    case pull(state, <<>>) do
      {:ok, %{finished?: true} = state} ->
        commit(state)

      {:ok, state} ->
        {:stop, %{state | error: layer_name(state), chunks: []}}

      {:stop, state} ->
        {:stop, state}
    end
  end

  defp commit(state) do
    if Enum.all?(state.layers, &Inflater.complete?/1) do
      {:ok, state}
    else
      {:stop, %{state | error: layer_name(state), chunks: []}}
    end
  end

  defp close(%{closed?: true} = state), do: state

  defp close(%{layers: layers} = state) do
    Enum.each(layers, &Inflater.close/1)
    %{state | layers: [], closed?: true}
  end

  defp layer_name(%{layers: [%{encoding: encoding} | _]}), do: Atom.to_string(encoding)
  defp layer_name(%{encoding: encoding}), do: Atom.to_string(encoding)

  defp max_body(request) do
    case Req.Request.get_option(request, :crawler_max_body) do
      max when is_integer(max) and max >= 0 -> max
      _ -> @default_max
    end
  end

  defp deadline(request), do: Req.Request.get_option(request, :crawler_deadline)

  defp check(nil), do: :ok
  defp check(%Deadline{} = deadline), do: Deadline.check(deadline)

  defp state(response), do: Req.Response.get_private(response, :crawler_body)

  defp put(response, state), do: Req.Response.put_private(response, :crawler_body, state)

  defp body_data(body) when is_binary(body) or is_list(body), do: body
  defp body_data(_body), do: <<>>

  defp iodata(data) when is_binary(data) or is_list(data), do: data
  defp iodata(nil), do: <<>>
  defp iodata(data), do: to_string(data)
end

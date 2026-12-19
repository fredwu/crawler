defmodule Crawler.Charset do
  @moduledoc """
  Decodes textual response and control-document bytes to UTF-8.

  Encoding selection checks byte-order marks (UTF-8 and UTF-16) first, then the
  HTTP `Content-Type` charset parameter, and finally in-document declarations
  (HTML `<meta charset>`, XML encoding declarations, and CSS `@charset`).
  Non-textual bodies are returned unchanged.
  """

  alias Crawler.Analysis.Budget
  alias Crawler.Charset.CSS
  alias Crawler.Charset.Encoding
  alias Crawler.Charset.HTML
  alias Crawler.Charset.Labels
  alias Crawler.Deadline
  alias Crawler.MediaType

  # Even chunk size so UTF-16 code units align on 2-byte boundaries.
  @control_chunk_bytes 16_384

  @doc """
  Decodes a textual `body` to UTF-8 using BOM, HTTP headers, or document
  encoding declarations, returning non-textual bodies unchanged.

  Relevant `opts` keys: `:content_type` and `:headers`.
  """
  def decode(body, opts) do
    {:ok, decoded, _budget, _ownership} = decode_owned(body, opts, Budget.unlimited(), :infinity)
    decoded
  end

  @doc """
  Budgeted variant of `decode/2` that enforces `opts[:max_body]` and charges
  allocations against `budget`.

  Returns `{:ok, decoded, budget}` or `{:error, reason}`.
  """
  def decode_result(body, opts, budget) do
    with {:ok, decoded, budget, _ownership} <- decode_owned_result(body, opts, budget),
         do: {:ok, decoded, budget}
  end

  @doc false
  def decode_owned_result(body, opts, budget) do
    cap =
      case opts[:max_body] do
        nil -> :infinity
        cap -> cap
      end

    if cap == :infinity or (is_integer(cap) and cap >= 0),
      do: decode_owned(body, opts, budget, cap),
      else: {:error, :invalid_limits}
  end

  defp decode_owned("", _opts, budget, _cap), do: {:ok, "", budget, :borrowed}

  defp decode_owned(body, opts, budget, cap) when is_binary(body) do
    type = opts[:content_type]
    scratch = Budget.cost(:frame, 2) + if(is_binary(type), do: byte_size(type) * 16, else: 0)

    with {:ok, budget} <- Budget.reserve(budget, scratch) do
      result =
        if textual?(type),
          do: transcode(body, opts, budget, cap),
          else: {:ok, body, budget, 0, :borrowed}

      with {:ok, decoded, budget, _owned, ownership} <- result,
           :ok <- output_limit(decoded, cap),
           {:ok, budget} <- Budget.release(budget, scratch),
           do: {:ok, decoded, budget, ownership}
    end
  end

  defp decode_owned(body, _opts, budget, _cap), do: {:ok, body, budget, :borrowed}

  @doc """
  Decodes a control document (sitemap, feed, or URL list) from its bytes alone.

  A control document can arrive without an XML media type, so the byte-order
  mark, the UTF-16 `<?xml` prefix, and the XML declaration choose the encoding.
  A body that is already valid UTF-8 stays as it is, whatever it declares.
  Returns `:error` when no encoding fits or a configured limit or deadline fails.
  """
  def control_document(body, opts \\ %{}) when is_binary(body) do
    case control_document_result(body, opts, Budget.unlimited()) do
      {:ok, decoded, _budget} -> decoded
      {:error, _reason} -> :error
    end
  end

  @doc """
  Budgeted variant of `control_document/2` enforcing `:max_body`, `:deadline`,
  and analysis `budget`.
  """
  def control_document_result(body, opts \\ %{}, budget \\ Budget.unlimited())

  def control_document_result(body, opts, %Budget{} = budget) when is_binary(body) do
    opts = if is_list(opts), do: Map.new(opts), else: opts

    with {:ok, cap} <- body_cap(opts),
         {:ok, deadline} <- control_deadline(opts),
         :ok <- check_deadline(deadline),
         {:ok, source, recipe, bom?} <- control_recipe(body, cap) do
      decode_control(source, recipe, bom?, cap, deadline, budget)
    end
  end

  defp body_cap(opts) when is_map(opts) do
    case Map.get(opts, :max_body) do
      nil -> {:ok, :infinity}
      :infinity -> {:ok, :infinity}
      cap when is_integer(cap) and cap >= 0 -> {:ok, cap}
      _invalid -> {:error, :invalid_limits}
    end
  end

  defp body_cap(_opts), do: {:error, :invalid_limits}

  defp control_deadline(opts) when is_map(opts) do
    case Map.get(opts, :deadline) do
      nil -> {:ok, nil}
      %Deadline{} = deadline -> {:ok, deadline}
      _invalid -> {:error, :invalid_limits}
    end
  end

  defp check_deadline(nil), do: :ok
  defp check_deadline(%Deadline{} = deadline), do: Deadline.check(deadline)

  defp control_recipe(body, cap) do
    case Encoding.bom(body) do
      {:utf8, rest} -> {:ok, rest, :utf8, true}
      {:utf16, endian, rest} -> {:ok, rest, {:utf16, endian}, true}
      :none -> control_bomless_recipe(body, cap)
    end
  end

  defp control_bomless_recipe(body, cap) do
    case utf16_endian(body) do
      nil ->
        if cap != :infinity and byte_size(body) > cap do
          {:error, {:limit, :max_body}}
        else
          declared_control_recipe(body)
        end

      endian ->
        {:ok, body, {:utf16, endian}, false}
    end
  end

  defp declared_control_recipe(body) do
    if String.valid?(body) do
      {:ok, body, :keep, false}
    else
      case control_declaration(ascii_prefix(body)) do
        {:known, label} -> non_utf16_control_recipe(body, label)
        _unknown_or_missing -> {:error, :invalid_encoding}
      end
    end
  end

  # Raw UTF-16 has its own prefix sniff above, so a UTF-16 label here is wrong.
  defp non_utf16_control_recipe(body, label) do
    case Encoding.encoding(label) do
      {:utf16, _endian} -> {:error, :invalid_encoding}
      encoding -> {:ok, body, encoding, false}
    end
  end

  defp decode_control(source, recipe, bom?, cap, deadline, budget) do
    with :ok <- min_output_limit(source, recipe, cap),
         :ok <- check_deadline(deadline) do
      previous = if bom?, do: view_owned(source), else: 0

      with {:ok, budget} <-
             if(previous > 0, do: Budget.charge(budget, previous), else: {:ok, budget}) do
        cond do
          recipe == :keep or source == "" ->
            with :ok <- output_limit(source, cap), do: {:ok, source, budget}

          unchanged_control?(source, recipe) ->
            with :ok <- check_deadline(deadline),
                 :ok <- output_limit(source, cap),
                 do: {:ok, source, budget}

          deadline == nil and (cap == :infinity or max_output_bytes(source, recipe) <= cap) ->
            decode_control_whole(source, recipe, previous, cap, budget)

          true ->
            decode_control_chunks(source, 0, recipe, previous, cap, deadline, [], 0, 0, 0, budget)
        end
      end
    end
  end

  defp decode_control_whole(source, recipe, previous, cap, budget) do
    with {:ok, decoded, budget, owned} <- Encoding.decode_result(source, recipe, budget),
         :ok <- output_limit(decoded, cap),
         {:ok, budget} <- if(owned > 0, do: Budget.refund(budget, previous), else: {:ok, budget}),
         do: {:ok, decoded, budget}
  end

  defp decode_control_chunks(
         source,
         offset,
         _recipe,
         previous,
         _cap,
         deadline,
         parts,
         size,
         count,
         owned,
         budget
       )
       when offset == byte_size(source) do
    with :ok <- check_deadline(deadline) do
      case parts do
        [single] ->
          with {:ok, budget} <-
                 if(owned > 0, do: Budget.refund(budget, previous), else: {:ok, budget}),
               do: {:ok, single, budget}

        _multiple ->
          scratch = Budget.cost(:binary) + max(size, owned) + Budget.cost(:list_cell, count)

          with {:ok, budget} <- Budget.reserve(budget, scratch) do
            decoded = parts |> Enum.reverse() |> IO.iodata_to_binary()

            decoded =
              if :binary.referenced_byte_size(decoded) > size,
                do: :binary.copy(decoded),
                else: decoded

            retained = Budget.cost(:binary) + :binary.referenced_byte_size(decoded)

            with {:ok, budget} <- Budget.settle(budget, scratch, retained),
                 {:ok, budget} <- Budget.refund(budget, owned + previous),
                 :ok <- check_deadline(deadline),
                 do: {:ok, decoded, budget}
          end
      end
    end
  end

  defp decode_control_chunks(
         source,
         offset,
         recipe,
         previous,
         cap,
         deadline,
         parts,
         size,
         count,
         owned,
         budget
       ) do
    with :ok <- check_deadline(deadline) do
      length = control_chunk_length(source, offset, recipe)
      chunk = binary_part(source, offset, length)

      with {:ok, piece, budget, piece_owned} <- Encoding.decode_result(chunk, recipe, budget) do
        next_size = size + byte_size(piece)

        if cap != :infinity and next_size > cap do
          {:error, {:limit, :max_body}}
        else
          decode_control_chunks(
            source,
            offset + length,
            recipe,
            previous,
            cap,
            deadline,
            [piece | parts],
            next_size,
            count + 1,
            owned + piece_owned,
            budget
          )
        end
      end
    end
  end

  defp min_output_limit(_source, _recipe, :infinity), do: :ok

  defp min_output_limit(source, {:utf16, _endian}, cap) do
    if div(byte_size(source), 2) > cap, do: {:error, {:limit, :max_body}}, else: :ok
  end

  defp min_output_limit(source, _recipe, cap) do
    if byte_size(source) > cap, do: {:error, {:limit, :max_body}}, else: :ok
  end

  defp max_output_bytes(source, {:utf16, _endian}),
    do: div(byte_size(source) + 1, 2) * 3 + 3

  defp max_output_bytes(source, _recipe), do: byte_size(source) * 3

  defp unchanged_control?(source, :utf8), do: String.valid?(source)
  defp unchanged_control?(source, :unknown), do: String.valid?(source)
  defp unchanged_control?(source, :windows_1252), do: ascii_only?(source)
  defp unchanged_control?(_source, _recipe), do: false

  defp ascii_only?(<<byte, rest::binary>>) when byte < 128, do: ascii_only?(rest)
  defp ascii_only?(<<>>), do: true
  defp ascii_only?(_binary), do: false

  defp control_chunk_length(source, offset, recipe) do
    remaining = byte_size(source) - offset

    if remaining <= @control_chunk_bytes do
      remaining
    else
      case recipe do
        {:utf16, endian} -> utf16_chunk_length(source, offset, remaining, endian)
        :windows_1252 -> @control_chunk_bytes
        _utf8 -> utf8_chunk_length(source, offset, @control_chunk_bytes)
      end
    end
  end

  defp utf16_chunk_length(source, offset, remaining, endian) do
    base = @control_chunk_bytes

    if base + 2 <= remaining and
         utf16_high_surrogate?(source, offset + base - 2, endian) and
         utf16_low_surrogate?(source, offset + base, endian) do
      base + 2
    else
      base
    end
  end

  defp utf16_high_surrogate?(source, at, :big) do
    <<unit::big-unsigned-16>> = binary_part(source, at, 2)
    unit in 0xD800..0xDBFF
  end

  defp utf16_high_surrogate?(source, at, :little) do
    <<unit::little-unsigned-16>> = binary_part(source, at, 2)
    unit in 0xD800..0xDBFF
  end

  defp utf16_low_surrogate?(source, at, :big) do
    <<unit::big-unsigned-16>> = binary_part(source, at, 2)
    unit in 0xDC00..0xDFFF
  end

  defp utf16_low_surrogate?(source, at, :little) do
    <<unit::little-unsigned-16>> = binary_part(source, at, 2)
    unit in 0xDC00..0xDFFF
  end

  defp utf8_chunk_length(source, offset, limit) do
    cut = utf8_cut(source, offset, offset + limit, 0)
    if cut > offset, do: cut - offset, else: limit
  end

  defp utf8_cut(source, offset, pos, cont) when pos > offset and cont < 3 do
    byte = :binary.at(source, pos - 1)

    cond do
      byte < 0x80 -> pos
      byte in 0x80..0xBF -> utf8_cut(source, offset, pos - 1, cont + 1)
      true -> pos - 1
    end
  end

  defp utf8_cut(source, offset, pos, 3) when pos > offset do
    if :binary.at(source, pos - 1) >= 0xC0, do: pos - 1, else: pos
  end

  defp utf8_cut(_source, _offset, pos, _cont), do: pos

  defp view_owned(""), do: 0

  defp view_owned(body) do
    Budget.cost(:binary) +
      if(:binary.referenced_byte_size(body) > byte_size(body), do: 0, else: byte_size(body))
  end

  defp ascii_prefix(body) do
    size = ascii_size(body, 0, min(byte_size(body), 512))
    binary_part(body, 0, size)
  end

  defp ascii_size(_body, size, limit) when size >= limit, do: size

  defp ascii_size(body, size, limit) do
    if :binary.at(body, size) < 128, do: ascii_size(body, size + 1, limit), else: size
  end

  defp control_declaration(prefix) do
    prefix = String.trim_leading(prefix)

    if String.starts_with?(String.downcase(prefix, :ascii), "<?xml") do
      prefix |> String.split("?>", parts: 2) |> hd() |> declared_label()
    else
      :none
    end
  end

  defp declared_label(prolog) do
    case Regex.run(~r/encoding\s*=\s*["']([^"']+)["']/i, prolog) do
      [_, label] -> known_label(Labels.normalize(label))
      _none -> :none
    end
  end

  defp known_label(label) when is_binary(label) do
    if Encoding.encoding(label) == :unknown, do: :unknown, else: {:known, label}
  end

  defp known_label(_label), do: :unknown

  # The existing XML prefix is the only BOM-less UTF-16 byte-order sniff.
  defp utf16_endian(<<0x3C, 0x00, 0x3F, 0x00, 0x78, 0x00, 0x6D, 0x00, 0x6C, 0x00, _::binary>>),
    do: :little

  defp utf16_endian(<<0x00, 0x3C, 0x00, 0x3F, 0x00, 0x78, 0x00, 0x6D, 0x00, 0x6C, _::binary>>),
    do: :big

  defp utf16_endian(_body), do: nil

  @doc "Whether a body of this type is text, and is converted to UTF-8."
  def textual?(nil), do: false

  def textual?(type) when is_binary(type) do
    normalized = MediaType.normalize(type)
    MediaType.text?(normalized) or MediaType.javascript?(normalized) or xml_document?(normalized)
  end

  def textual?(type) do
    MediaType.text?(type) or MediaType.javascript?(type) or xml_document?(type)
  end

  defp transcode(body, opts, budget, cap) do
    converted =
      case Encoding.bom(body) do
        {:utf8, rest} ->
          convert_view(rest, :utf8, budget)

        {:utf16, endian, rest} ->
          convert_view(rest, {:utf16, endian}, budget)

        :none ->
          with {:ok, recipe, budget} <- recipe(body, opts, budget),
               do: convert(body, recipe, budget, 0, :borrowed)
      end

    with {:ok, converted, budget, owned, ownership} <- converted,
         {:ok, decoded, budget, owned} <-
           declare_document(converted, opts[:content_type], budget, cap, owned) do
      ownership = if :erts_debug.same(decoded, converted), do: ownership, else: :retained
      {:ok, decoded, budget, owned, ownership}
    end
  end

  defp declare_document(converted, type, budget, cap, owned) do
    case MediaType.document_mode(type) do
      :xml ->
        HTML.declare_xml_result(converted, budget, cap, owned)

      :html ->
        HTML.declare_result(converted, budget, cap, owned)

      nil ->
        if MediaType.css?(type),
          do: CSS.declare_result(converted, budget, cap, owned),
          else: {:ok, converted, budget, owned}
    end
  end

  defp convert_view(body, recipe, budget) do
    # A slice of the borrowed input may share its backing, or be a small copied binary.
    owned =
      if body == "",
        do: 0,
        else:
          Budget.cost(:binary) +
            if(:binary.referenced_byte_size(body) > byte_size(body), do: 0, else: byte_size(body))

    ownership =
      if body == "" or :binary.referenced_byte_size(body) > byte_size(body),
        do: :borrowed,
        else: :retained

    with {:ok, budget} <- Budget.charge(budget, owned),
         do: convert(body, recipe, budget, owned, ownership)
  end

  defp convert(body, :keep, budget, owned, ownership),
    do: {:ok, body, budget, owned, ownership}

  defp convert(body, recipe, budget, previous, ownership) do
    with {:ok, decoded, budget, owned} <- Encoding.decode_result(body, recipe, budget) do
      if owned == 0 do
        {:ok, decoded, budget, previous, ownership}
      else
        with {:ok, budget} <- Budget.refund(budget, previous),
             do: {:ok, decoded, budget, owned, :retained}
      end
    end
  end

  defp output_limit(body, cap) do
    if cap == :infinity or byte_size(body) <= cap, do: :ok, else: {:error, {:limit, :max_body}}
  end

  defp recipe(body, opts, budget) do
    with {:ok, label, budget} <- Labels.http_charset_result(opts[:headers], budget) do
      if is_binary(label) do
        recipe = declared_recipe(body, label, opts)

        with {:ok, budget} <- Budget.refund(budget, Budget.cost(:binary) + byte_size(label)),
             do: {:ok, recipe, budget}
      else
        document_recipe(body, opts, budget)
      end
    end
  end

  defp document_recipe(body, opts, budget) do
    type = opts[:content_type]

    if xml_document?(type) or MediaType.html?(type) or MediaType.css?(type) do
      scratch = 2_048 + min(byte_size(body), 1_024) * 512

      with {:ok, budget} <- Budget.reserve(budget, scratch) do
        recipe =
          case document_charset(body, type) do
            label when is_binary(label) -> declared_recipe(body, label, opts)
            _none -> default_recipe(body, opts)
          end

        with {:ok, budget} <- Budget.release(budget, scratch), do: {:ok, recipe, budget}
      end
    else
      {:ok, default_recipe(body, opts), budget}
    end
  end

  defp default_recipe(body, opts) do
    cond do
      MediaType.xml?(opts[:content_type]) -> utf16_recipe(body, :keep)
      xml_document?(opts[:content_type]) -> utf16_recipe(body, :utf8)
      true -> :utf8
    end
  end

  defp declared_recipe(body, "utf-16", opts) do
    if MediaType.xml?(opts[:content_type]) or xml_document?(opts[:content_type]),
      do: utf16_recipe(body, :keep),
      else: {:utf16, :big}
  end

  defp declared_recipe(_body, label, _opts), do: Encoding.encoding(label)

  defp utf16_recipe(body, fallback) do
    case utf16_endian(body) do
      nil -> fallback
      endian -> {:utf16, endian}
    end
  end

  defp document_charset(body, type) do
    cond do
      xml_document?(type) -> HTML.xml_charset(body)
      MediaType.html?(type) -> HTML.charset(body)
      MediaType.css?(type) -> CSS.charset(body)
      true -> nil
    end
  end

  defp xml_document?(type), do: MediaType.document_mode(type) == :xml
end

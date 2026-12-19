defmodule Crawler.HTMLSpans.Tags do
  @moduledoc false

  # The tags of a page that reference policy reads. A tag is kept as its place and
  # what the scan knows about the elements around it, and is read again from the
  # source when it is needed. `headers` are the tags of response headers. `policy`
  # and `read` are what the policy of a tag and its reading can take.

  import Bitwise

  alias Crawler.HTMLSpans.Markup
  alias Crawler.HTMLSpans.Util

  defstruct index: <<>>, headers: [], policy: 0, read: 0, last: 0

  # The place, the length of the content, and the flags.
  @record 13
  @namespaces [:html, :svg, :math]
  @shadow_root 4
  @content 8
  @meta 16
  @base 32

  @doc "The bytes that a kept tag takes while the index grows, and at its end."
  def record_bytes, do: 3 * @record

  def put(index, tag) do
    {start, length} = tag.span
    {content, flag} = content(tag.content_span)
    flags = namespace(tag.namespace) + flag + name_flag(tag)
    flags = if tag.in_shadow_root?, do: flags + @shadow_root, else: flags
    <<index::binary, start::32, length::32, content::32, flags>>
  end

  defp content({_at, size}), do: {size, @content}
  defp content(nil), do: {0, 0}

  defp namespace(namespace), do: Enum.find_index(@namespaces, &(&1 == namespace))

  defp name_flag(%{name: "meta"}), do: @meta
  defp name_flag(%{name: "base"}), do: @base
  defp name_flag(_tag), do: 0

  @doc "The tags in source order, after those of the response headers."
  def stream(%__MODULE__{} = tags, source),
    do: Stream.concat(tags.headers, places(tags.index, source, 0))

  @doc "The tags of this name, which is `base` or `meta`."
  def named(%__MODULE__{} = tags, source, name) do
    flag = if name == "base", do: @base, else: @meta

    Stream.concat(
      Enum.filter(tags.headers, &(&1.name == name)),
      places(tags.index, source, flag)
    )
  end

  defp places(index, source, flag) do
    Stream.unfold(index, &next(&1, source, flag))
  end

  defp next(<<start::32, length::32, content::32, flags, rest::binary>>, source, flag)
       when (flags &&& flag) == flag,
       do: {tag(source, start, length, content, flags), rest}

  defp next(<<_record::binary-size(@record), rest::binary>>, source, flag),
    do: next(rest, source, flag)

  defp next(<<>>, _source, _flag), do: nil

  @doc "The tag of the source with this number."
  def at(%__MODULE__{index: index}, source, number) do
    <<_::binary-size(@record * number), start::32, length::32, content::32, flags, _::binary>> =
      index

    tag(source, start, length, content, flags)
  end

  @doc "Raw value_span of the `attr_index`-th active HTML attribute of tag `number`."
  def attribute_value_span(%__MODULE__{index: index}, source, number, attr_index) do
    <<_::binary-size(@record * number), start::32, _length::32, _content::32, _flags, _::binary>> =
      index

    Markup.attribute_value_span_fast(source, start, attr_index, &Util.reference_attribute_name?/1)
  end

  defp tag(source, start, length, content, flags) do
    facts = %{
      namespace: Enum.at(@namespaces, flags &&& 3),
      in_shadow_root?: (flags &&& @shadow_root) != 0,
      content_span: if((flags &&& @content) != 0, do: {start + length, content})
    }

    Util.reference_tag_at(source, {start, length}, facts)
  end
end

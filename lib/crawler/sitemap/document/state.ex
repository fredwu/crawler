defmodule Crawler.Sitemap.Document.State do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Deadline
  alias Crawler.Site
  alias Crawler.URL

  @text_elements ["loc", "link", "thumbnail_loc", "content_loc", "guid"]
  @image_elements ["thumbnail_loc", "content_loc"]
  @prose_elements ["title", "description", "summary", "subtitle", "caption", "keywords"]
  @catalogs %{
    "urlset" => :urlset,
    "sitemapindex" => :sitemapindex,
    "rss" => :rss,
    "feed" => :atom,
    "rdf" => :rdf
  }
  @limit_keys [
    :max_body,
    :max_control_entries,
    :max_control_token_bytes,
    :max_xml_depth,
    :max_xml_tokens,
    :max_xml_attributes,
    :max_analysis_bytes
  ]

  # The shared analysis charge includes output, the document URL, active frames and operation
  # workspace. Binary occurrences are charged independently, without identity
  # tracking. Retained frame/output binaries are detached from their backing.
  # Fixed charges cover maps, list cells, spans, binary headers and alignment
  # on the 64-bit BEAM. Local scanner workspace allows 128 bytes per input
  # byte plus 4096 for attribute/scalar buffers, lists and small terms. URL
  # resolution owns its allocations through the same carried Budget value.
  # Input/transcoding buffers remain under max_body and the request envelope.
  @result_metadata_bytes 4_096
  @entry_metadata_bytes 1_024
  @frame_metadata_bytes 1_024
  @workspace_metadata_bytes 4_096
  @workspace_bytes_per_byte 128
  @deadline_stride 64

  def text_element?(local), do: local in @text_elements

  def prose?(local, attrs),
    do: local in @prose_elements or (local == "content" and blank(attrs["url"]) == nil)

  def text_candidate?("loc", parent, _attrs), do: parent in ["url", "sitemap", "image"]
  def text_candidate?(local, _parent, _attrs) when local in @image_elements, do: true

  def text_candidate?("link", "item", attrs),
    do: not (is_binary(blank(attrs["href"])) and enclosure?(attrs["rel"]))

  def text_candidate?("guid", "item", attrs), do: permalink?(attrs)
  def text_candidate?(_local, _parent, _attrs), do: false

  def document_limits(opts) do
    limits = Map.take(opts, @limit_keys)
    Enum.each(@limit_keys, &Map.fetch!(limits, &1))
    limits
  end

  def lexical_limits!(%{document_summary: stats}, limits) do
    for {field, key} <- [
          tokens: :max_xml_tokens,
          max_token_bytes: :max_control_token_bytes,
          max_scalar_bytes: :max_control_token_bytes,
          max_depth: :max_xml_depth,
          max_attributes: :max_xml_attributes
        ] do
      bound!(Map.fetch!(stats, field), Map.fetch!(limits, key), key)
    end
  end

  def lexical_stats(state, %{document_summary: stats}) do
    %{
      state
      | tokens: stats.tokens,
        max_token_bytes: stats.max_token_bytes,
        max_scalar_bytes: stats.max_scalar_bytes,
        max_depth: stats.max_depth,
        attributes: stats.attributes,
        max_attributes: stats.max_attributes
    }
  end

  # Native XML/entry counters keep their existing semantics; URL work uses bytes.
  def new_budget(limits) do
    Budget.new(%{
      max_total_bytes: limits.max_analysis_bytes,
      max_facts: limits.max_xml_tokens,
      max_regions: limits.max_xml_tokens,
      max_occurrences: limits.max_control_entries,
      max_edits: 0
    })
  end

  def initial(limits, document_url, budget, deadline) do
    prior_retained = budget.retained
    context_bytes = byte_size(document_url)
    budget = budget!(Budget.charge(budget, @result_metadata_bytes))
    budget = budget!(Budget.reserve(budget, context_bytes))
    document_url = :binary.copy(document_url)

    %{
      entries: [],
      budget: budget,
      prior_retained: prior_retained,
      context_bytes: context_bytes,
      frame_bytes: 0,
      working_bytes: context_bytes,
      peak_working_bytes:
        max(context_bytes, budget.peak - prior_retained - @result_metadata_bytes),
      peak_analysis_bytes: budget.peak,
      output_bytes: @result_metadata_bytes,
      output_binary_bytes: 0,
      output_metadata_bytes: @result_metadata_bytes,
      entry_count: 0,
      tokens: 0,
      frames: 0,
      max_depth: 0,
      consumed_bytes: 0,
      base_resolutions: 0,
      max_scalar_bytes: 0,
      max_token_bytes: 0,
      attributes: 0,
      max_attributes: 0,
      kind: nil,
      stack: [],
      depth: 0,
      limits: limits,
      deadline: deadline,
      document_url: document_url
    }
  end

  def document(state, input_bytes, decoded_bytes) do
    %{
      kind: state.kind || :xml,
      entries: Enum.reverse(state.entries),
      span_source: :decoded_utf8,
      stats: %{
        input_bytes: input_bytes,
        prior_analysis_bytes: state.prior_retained,
        analysis_bytes: state.budget.retained,
        decoded_bytes: decoded_bytes,
        consumed_bytes: state.consumed_bytes,
        xml_tokens: state.tokens,
        frames_created: state.frames,
        max_depth: state.max_depth,
        base_resolutions: state.base_resolutions,
        entries: length(state.entries),
        entry_candidates: state.entry_count,
        working_bytes: state.working_bytes,
        peak_working_bytes: state.peak_working_bytes,
        peak_analysis_bytes: state.peak_analysis_bytes,
        output_bytes: state.output_bytes,
        output_binary_bytes: state.output_binary_bytes,
        output_metadata_bytes: state.output_metadata_bytes,
        attributes: state.attributes,
        max_attributes: state.max_attributes,
        max_scalar_bytes: state.max_scalar_bytes,
        max_token_bytes: state.max_token_bytes
      }
    }
  end

  def element_attributes([]), do: %{}

  def element_attributes(located_attrs) do
    Enum.reduce(located_attrs, %{}, fn {key, value, _span}, attrs ->
      Map.put_new(attrs, key, value)
    end)
  end

  def begin_element(local, attrs, attribute_count, state) do
    state = attributes(state, attribute_count)
    depth = state.depth + 1
    state = record_depth(state, depth)

    parent =
      case state.stack do
        [frame | _] -> frame.local
        [] -> ""
      end

    inherited =
      case state.stack do
        [frame | _] -> frame.base
        [] -> state.document_url
      end

    {frame, state} = new_frame(local, attrs["xml:base"], inherited, state)
    state = if state.kind, do: state, else: %{state | kind: Map.get(@catalogs, local, :xml)}
    {frame, parent, depth, state}
  end

  def pop_frame(%{stack: [frame | tail]} = state) do
    state = release_frame(state, frame)
    %{state | stack: tail, depth: state.depth - 1}
  end

  def pop_frame(state), do: state

  def release_frame(state, frame) do
    budget = budget!(Budget.release(state.budget, frame.charge))
    update_budget(%{state | frame_bytes: state.frame_bytes - frame.charge}, budget)
  end

  def finish(
        %{working_bytes: working, frame_bytes: frames, context_bytes: context} = state,
        offset
      )
      when working == frames + context do
    budget = budget!(Budget.release(state.budget, working))

    state = %{
      state
      | stack: [],
        depth: 0,
        frame_bytes: 0,
        context_bytes: 0,
        document_url: nil,
        consumed_bytes: offset
    }

    update_budget(state, budget)
  end

  def add_entry(state, local, parent, attrs, text, base, located_attrs, text_span) do
    case classify(local, parent, attrs, text) do
      {kind, raw} ->
        attribute = entry_attribute(local, parent, attrs)
        span = entry_span(attribute, located_attrs, text_span)
        source = %{element: local, parent: parent, attribute: attribute}
        resolved_entry(state, kind, raw, base, source, span)

      :skip ->
        state
    end
  end

  def resolved_entry(state, kind, raw, base, source, span) do
    # Count candidates before resolution so invalid URLs cannot evade the work budget.
    count = state.entry_count + 1
    bound!(count, state.limits.max_control_entries, :max_control_entries)
    check_periodic_deadline!(state.deadline, count)
    state = %{state | entry_count: count}

    bound!(byte_size(raw), state.limits.max_control_token_bytes, :max_control_token_bytes)
    bound!(byte_size(base), state.limits.max_control_token_bytes, :max_control_token_bytes)

    case resolve_url(raw, base, state) do
      {:ok, url, state, url_charge} ->
        commit_entry(state, kind, url, raw, base, source, span, url_charge)

      {:skip, state} ->
        state
    end
  end

  def reserve_workspace(state, bytes) do
    charge = workspace_bytes(bytes)
    {reserve_working(state, charge), charge}
  end

  def reserve_working(state, bytes) do
    update_budget(state, budget!(Budget.reserve(state.budget, bytes)))
  end

  def release_working(state, 0), do: state

  def release_working(
        %{working_bytes: working, frame_bytes: frames, context_bytes: context} = state,
        bytes
      )
      when bytes > 0 and bytes <= working - frames - context do
    update_budget(state, budget!(Budget.release(state.budget, bytes)))
  end

  def token(state, bytes) do
    bound!(bytes, state.limits.max_control_token_bytes, :max_control_token_bytes)
    bound!(state.tokens + 1, state.limits.max_xml_tokens, :max_xml_tokens)
    %{state | tokens: state.tokens + 1, max_token_bytes: max(state.max_token_bytes, bytes)}
  end

  def scalar(state, bytes) do
    bound!(bytes, state.limits.max_control_token_bytes, :max_control_token_bytes)
    %{state | max_scalar_bytes: max(state.max_scalar_bytes, bytes)}
  end

  def attributes(state, 0), do: state

  def attributes(state, n),
    do: %{state | attributes: state.attributes + n, max_attributes: max(state.max_attributes, n)}

  def record_depth(state, n) do
    bound!(n, state.limits.max_xml_depth, :max_xml_depth)
    %{state | max_depth: max(state.max_depth, n)}
  end

  def bound!(n, max, key) do
    if n > max, do: throw({:document_error, {:limit, key}})
  end

  def check_deadline!(nil), do: :ok

  def check_deadline!(deadline) do
    case Deadline.check(deadline) do
      :ok -> :ok
      {:error, reason} -> throw({:document_error, reason})
    end
  end

  def check_periodic_deadline!(nil, _step), do: :ok

  def check_periodic_deadline!(deadline, step) when rem(step, @deadline_stride) == 0,
    do: check_deadline!(deadline)

  def check_periodic_deadline!(_deadline, _step), do: :ok

  @spec document_error(term()) :: no_return()
  def document_error({:limit, :analysis_bytes}),
    do: throw({:document_error, {:limit, :max_analysis_bytes}})

  def document_error(reason), do: throw({:document_error, reason})

  def local_name(name) do
    local =
      case :binary.match(name, ":") do
        {at, 1} -> binary_part(name, at + 1, byte_size(name) - at - 1)
        :nomatch -> name
      end

    downcase_ascii(local)
  end

  def downcase_ascii(binary) do
    if has_upper?(binary), do: String.downcase(binary, :ascii), else: binary
  end

  def blank(nil), do: nil

  def blank(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp has_upper?(<<c, _rest::binary>>) when c in ?A..?Z, do: true
  defp has_upper?(<<_c, rest::binary>>), do: has_upper?(rest)
  defp has_upper?(<<>>), do: false

  defp new_frame(local, nil, inherited, state) do
    charge = @frame_metadata_bytes + byte_size(local) + byte_size(inherited)
    state = reserve_working(state, charge)
    frame = %{local: :binary.copy(local), base: inherited, charge: charge}
    {frame, %{state | frames: state.frames + 1, frame_bytes: state.frame_bytes + charge}}
  end

  defp new_frame(local, raw, inherited, state) do
    case blank(raw) do
      nil ->
        new_frame(local, nil, inherited, state)

      value ->
        new_base_frame(local, value, inherited, state)
    end
  end

  defp new_base_frame(local, value, inherited, state) do
    max_token = state.limits.max_control_token_bytes
    bound!(byte_size(value), max_token, :max_control_token_bytes)
    bound!(byte_size(inherited), max_token, :max_control_token_bytes)

    reservation = @frame_metadata_bytes + byte_size(local) + max_token
    state = reserve_working(state, reservation)
    {base, state, url_charge} = resolve_base(value, inherited, state)
    charge = @frame_metadata_bytes + byte_size(local) + byte_size(base)
    frame = %{local: :binary.copy(local), base: :binary.copy(base), charge: charge}
    state = state |> release_working(reservation - charge) |> release_url(url_charge)
    {frame, %{state | frames: state.frames + 1, frame_bytes: state.frame_bytes + charge}}
  end

  defp resolve_base(value, inherited, state) do
    state = %{state | base_resolutions: state.base_resolutions + 1}

    case resolve_url(value, inherited, state) do
      {:ok, base, state, charge} ->
        bound!(byte_size(base), state.limits.max_control_token_bytes, :max_control_token_bytes)
        {base, state, charge}

      {:skip, state} ->
        {inherited, state, 0}
    end
  end

  defp commit_entry(state, kind, url, raw, base, source, span, url_charge) do
    max_token = state.limits.max_control_token_bytes
    binary_bytes = entry_binary_bytes(url, raw, base, source, max_token)
    output_bytes = state.output_bytes + @entry_metadata_bytes + binary_bytes
    budget = budget!(Budget.charge(state.budget, @entry_metadata_bytes + binary_bytes))
    state = update_budget(%{state | output_bytes: output_bytes}, budget)

    # Detach every binary field so its charged size also bounds its backing.
    entry = %{
      url: :binary.copy(url),
      raw: :binary.copy(raw),
      role: if(kind == :child, do: :control, else: kind),
      control_kind: if(kind == :child, do: :sitemap, else: nil),
      source: copy_source(source),
      span: span,
      effective_base: :binary.copy(base)
    }

    state = %{
      state
      | entries: [entry | state.entries],
        output_binary_bytes: state.output_binary_bytes + binary_bytes,
        output_metadata_bytes: state.output_metadata_bytes + @entry_metadata_bytes
    }

    release_url(state, url_charge)
  end

  defp entry_binary_bytes(
         url,
         raw,
         base,
         %{element: element, parent: parent, attribute: attr},
         max
       ) do
    charge_binary(url, max) +
      charge_binary(raw, max) +
      charge_binary(base, max) +
      charge_optional_binary(element, max) +
      charge_optional_binary(parent, max) +
      charge_optional_binary(attr, max)
  end

  defp entry_binary_bytes(url, raw, base, %{element: element, attribute: attr}, max) do
    charge_binary(url, max) +
      charge_binary(raw, max) +
      charge_binary(base, max) +
      charge_optional_binary(element, max) +
      charge_optional_binary(attr, max)
  end

  defp charge_binary(value, max) do
    size = byte_size(value)
    bound!(size, max, :max_control_token_bytes)
    size
  end

  defp charge_optional_binary(nil, _max), do: 0
  defp charge_optional_binary(value, max), do: charge_binary(value, max)

  defp copy_source(%{element: element, parent: parent, attribute: attr}) do
    %{
      element: copy_optional(element),
      parent: copy_optional(parent),
      attribute: copy_optional(attr)
    }
  end

  defp copy_source(%{element: element, attribute: attr}) do
    %{element: copy_optional(element), attribute: copy_optional(attr)}
  end

  defp copy_optional(nil), do: nil
  defp copy_optional(value), do: :binary.copy(value)

  defp resolve_url(raw, base, state) do
    retained = state.budget.retained

    case URL.resolve_result(raw, base, state.budget) do
      {:ok, url, budget} ->
        {:ok, url, update_budget(state, budget), budget.retained - retained}

      {:skip, budget} ->
        {:skip, update_budget(state, budget)}

      {:error, reason} ->
        document_error(reason)
    end
  end

  defp release_url(state, 0), do: state

  defp release_url(state, charge),
    do: update_budget(state, budget!(Budget.refund(state.budget, charge)))

  defp workspace_bytes(bytes), do: @workspace_metadata_bytes + @workspace_bytes_per_byte * bytes

  defp update_budget(state, budget) do
    # The kernel peak includes released URL scratch and can predate this continuation.
    working = budget.retained + budget.scratch - state.prior_retained - state.output_bytes

    %{
      state
      | budget: budget,
        working_bytes: working,
        peak_working_bytes:
          max(state.peak_working_bytes, budget.peak - state.prior_retained - state.output_bytes),
        peak_analysis_bytes: budget.peak
    }
  end

  defp budget!({:ok, budget}), do: budget
  defp budget!({:error, reason}), do: document_error(reason)

  defp entry_attribute("link", parent, attrs) do
    if is_binary(blank(attrs["href"])) and (parent != "item" or enclosure?(attrs["rel"])),
      do: "href",
      else: nil
  end

  defp entry_attribute("content", _parent, attrs) do
    cond do
      is_binary(blank(attrs["url"])) -> "url"
      is_binary(blank(attrs["src"])) -> "src"
      true -> nil
    end
  end

  defp entry_attribute(local, _parent, _attrs) when local in ["enclosure", "thumbnail"],
    do: "url"

  defp entry_attribute(_local, _parent, _attrs), do: nil

  defp entry_span(nil, _located_attrs, text_span), do: text_span

  defp entry_span(attribute, located_attrs, _text_span) do
    Enum.find_value(located_attrs, fn {key, _value, span} ->
      if key == attribute, do: span
    end)
  end

  defp classify("loc", "url", _attrs, text), do: tagged(:page, text)
  defp classify("loc", "sitemap", _attrs, text), do: tagged(:child, text)
  defp classify("loc", "image", _attrs, text), do: tagged(:image, text)

  defp classify(local, _parent, _attrs, text) when local in @image_elements,
    do: tagged(:image, text)

  defp classify("link", parent, attrs, text) do
    href = blank(Map.get(attrs, "href"))
    rel = Map.get(attrs, "rel")

    cond do
      is_binary(href) and enclosure?(rel) -> tagged(:image, href)
      parent == "item" -> tagged(:page, text)
      parent == "entry" and entry_page?(rel) -> tagged(:page, href)
      parent == "url" and alternate?(rel) -> tagged(:page, href)
      true -> :skip
    end
  end

  defp classify("guid", "item", attrs, text) do
    if permalink?(attrs), do: tagged(:page, http_text(text)), else: :skip
  end

  defp classify("content", parent, attrs, _text) do
    url_attr = blank(Map.get(attrs, "url"))
    src = blank(Map.get(attrs, "src"))

    cond do
      is_binary(url_attr) -> tagged(:image, url_attr)
      parent == "entry" and is_binary(src) -> tagged(:page, src)
      true -> :skip
    end
  end

  defp classify(local, _parent, attrs, _text) when local in ["enclosure", "thumbnail"] do
    case blank(Map.get(attrs, "url")) do
      url when is_binary(url) -> tagged(:image, url)
      nil -> :skip
    end
  end

  defp classify(_local, _parent, _attrs, _text), do: :skip

  defp tagged(kind, text) do
    case blank(text) do
      nil -> :skip
      url -> {kind, url}
    end
  end

  defp entry_page?(nil), do: true

  defp entry_page?(rel) when is_binary(rel) do
    case String.trim(rel) do
      "" -> true
      _other -> alternate?(rel)
    end
  end

  defp alternate?(rel), do: rel_token?(rel, "alternate")

  defp enclosure?(rel), do: rel_token?(rel, "enclosure")

  defp rel_token?(rel, token) when is_binary(rel) do
    rel
    |> String.split(~r/[\t\n\f\r ]+/, trim: true)
    |> Enum.any?(&(downcase_ascii(&1) == token))
  end

  defp rel_token?(_rel, _token), do: false

  defp permalink?(attrs) do
    case attrs |> Map.get("ispermalink") |> blank() do
      nil -> true
      value -> downcase_ascii(value) != "false"
    end
  end

  defp http_text(text) do
    case blank(text) do
      url when is_binary(url) -> if Site.http_url?(url), do: url
      _none -> nil
    end
  end
end

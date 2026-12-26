defmodule Crawler.Sitemap.Document.State do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Deadline
  alias Crawler.Site
  alias Crawler.Sitemap.Document.Entities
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
    :max_control_tokens,
    :max_control_token_bytes,
    :max_xml_depth,
    :max_xml_attributes,
    :max_analysis_bytes
  ]

  # The entries of a document are one binary, so its memory follows their addresses and
  # not its elements. Each entry is `<<role, size::32, url::binary-size(size)>>`. The
  # binary grows by doubling, and is copied at the end.
  @entry_header 5
  @entry_growth 3

  # What a document takes beside its entries, and a frame beside its name and base.
  # Tags and texts are read in a workspace, which allows 128 bytes per input byte plus
  # 4096 for lists and small terms. URL resolution charges its own allocations.
  @result_bytes 4_096
  @frame_bytes 1_024
  @workspace_bytes 4_096
  @workspace_bytes_per_byte 128
  @deadline_stride 64

  def text_element?(local), do: local in @text_elements

  def prose?(local, attrs),
    do: local in @prose_elements or (local == "content" and blank(attrs["url"]) == nil)

  def document_limits(opts) do
    limits = Map.take(opts, @limit_keys)
    Enum.each(@limit_keys, &Map.fetch!(limits, &1))
    limits
  end

  def catalog(name), do: Map.get(@catalogs, local_name(name), :xml)

  def initial(kind, limits, document_url, deadline, budget, references \\ nil) do
    context = byte_size(document_url)
    budget = budget!(Budget.charge(budget, @result_bytes))
    budget = budget!(Budget.reserve(budget, context))

    %{
      kind: kind,
      entries: <<>>,
      entry_count: 0,
      budget: budget,
      context: context,
      tokens: 0,
      max_token_bytes: 0,
      stack: [],
      depth: 0,
      limits: limits,
      deadline: deadline,
      document_url: :binary.copy(document_url),
      references: references,
      window_end: 0
    }
  end

  def document(state) do
    entries = :binary.copy(state.entries)
    held = (@entry_growth - 1) * byte_size(entries)
    budget = budget!(Budget.refund(state.budget, held))

    {%{
       kind: state.kind,
       entries: entries,
       stats: %{
         entries: state.entry_count,
         tokens: state.tokens,
         max_token_bytes: state.max_token_bytes
       }
     }, budget}
  end

  def next_entry(<<role, size::32, url::binary-size(size), rest::binary>>),
    do: {%{role: role(role), url: :binary.copy(url)}, rest}

  def next_entry(<<>>), do: nil

  @doc "The decoded values of the attributes by their folded names. The first one counts."
  def element_attributes(attributes) do
    Enum.reduce(attributes, %{}, fn %{name: name, raw: raw}, decoded ->
      Map.put_new_lazy(decoded, downcase_ascii(name), fn -> Entities.decode(raw) end)
    end)
  end

  def begin_element(local, attrs, state) do
    depth = state.depth + 1
    check_depth!(state, depth)

    {parent, inherited} =
      case state.stack do
        [frame | _] -> {frame.local, frame.base}
        [] -> {"", state.document_url}
      end

    {frame, state} = new_frame(local, attrs["xml:base"], inherited, state)
    {frame, parent, depth, state}
  end

  def pop_frame(%{stack: [frame | tail]} = state) do
    state = release(state, frame.charge)
    %{state | stack: tail, depth: state.depth - 1}
  end

  def pop_frame(state), do: state

  @doc "Ends the document, which can have open elements."
  def finish(state) do
    state = Enum.reduce(state.stack, state, &release(&2, &1.charge))
    release(%{state | stack: [], depth: 0}, state.context)
  end

  def add_entry(state, element, frame, text) do
    case classify(element.local, element.parent, element.attrs, text) do
      {role, raw} -> resolved_entry(state, role, raw, frame.base)
      :skip -> state
    end
  end

  def resolved_entry(state, role, raw, base) do
    # Count candidates before resolution so invalid URLs cannot evade the work budget.
    count = state.entry_count + 1
    bound!(count, state.limits.max_control_entries, :max_control_entries)
    check_periodic_deadline!(state.deadline, count)
    state = %{state | entry_count: count}

    bound!(byte_size(raw), state.limits.max_control_token_bytes, :max_control_token_bytes)
    bound!(byte_size(base), state.limits.max_control_token_bytes, :max_control_token_bytes)

    case resolve_url(raw, base, state) do
      {:ok, url, state, charge} -> state |> put_entry(role, url) |> refund(charge)
      {:skip, state} -> state
    end
  end

  def reserve_workspace(state, bytes),
    do: state |> reserve(@workspace_bytes) |> reserve_text(bytes)

  def reserve_text(state, bytes), do: reserve(state, @workspace_bytes_per_byte * bytes)

  def reserve(state, bytes), do: %{state | budget: budget!(Budget.reserve(state.budget, bytes))}
  def release(state, bytes), do: %{state | budget: budget!(Budget.release(state.budget, bytes))}

  @doc "Ends what was reserved since the scratch was `held`."
  def release_to(state, held), do: release(state, state.budget.scratch - held)

  @doc "Charges what the result keeps: words on the heap, and bytes beside it."
  def keep(state, words, bytes, facts \\ 0),
    do: %{state | budget: budget!(Budget.grow(state.budget, words, bytes, facts: facts))}

  def token(state, bytes) do
    bound!(bytes, state.limits.max_control_token_bytes, :max_control_token_bytes)
    bound!(state.tokens + 1, state.limits.max_control_tokens, :max_control_tokens)
    %{state | tokens: state.tokens + 1, max_token_bytes: max(state.max_token_bytes, bytes)}
  end

  def scalar(state, bytes) do
    bound!(bytes, state.limits.max_control_token_bytes, :max_control_token_bytes)
    %{state | max_token_bytes: max(state.max_token_bytes, bytes)}
  end

  def check_depth!(state, n), do: bound!(n, state.limits.max_xml_depth, :max_xml_depth)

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

  defp blank(nil), do: nil

  defp blank(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp has_upper?(<<c, _rest::binary>>) when c in ?A..?Z, do: true
  defp has_upper?(<<_c, rest::binary>>), do: has_upper?(rest)
  defp has_upper?(<<>>), do: false

  defp new_frame(local, raw, inherited, state) do
    case blank(raw) do
      nil -> put_frame(state, local, inherited)
      value -> new_base_frame(local, value, inherited, state)
    end
  end

  # The base of a frame is charged for each frame, and shared with those in it.
  defp put_frame(state, local, base) do
    charge = @frame_bytes + byte_size(local) + byte_size(base)
    frame = %{local: :binary.copy(local), base: base, charge: charge, scope: nil}
    {frame, reserve(state, charge)}
  end

  defp new_base_frame(local, value, inherited, state) do
    max_token = state.limits.max_control_token_bytes
    bound!(byte_size(value), max_token, :max_control_token_bytes)
    bound!(byte_size(inherited), max_token, :max_control_token_bytes)

    # The resolved base must fit before it exists.
    state = reserve(state, max_token)

    {base, state, charge} =
      case resolve_url(value, inherited, state) do
        {:ok, base, state, charge} ->
          bound!(byte_size(base), max_token, :max_control_token_bytes)
          {:binary.copy(base), state, charge}

        {:skip, state} ->
          {inherited, state, 0}
      end

    state |> release(max_token) |> refund(charge) |> put_frame(local, base)
  end

  defp put_entry(state, role, url) do
    size = byte_size(url)
    bound!(size, state.limits.max_control_token_bytes, :max_control_token_bytes)
    budget = budget!(Budget.charge(state.budget, @entry_growth * (@entry_header + size)))
    entries = <<state.entries::binary, code(role), size::32, url::binary>>
    %{state | budget: budget, entries: entries}
  end

  for {role, code} <- [page: 0, image: 1, control: 2] do
    defp code(unquote(role)), do: unquote(code)
    defp role(unquote(code)), do: unquote(role)
  end

  defp resolve_url(raw, base, state) do
    retained = state.budget.retained

    case URL.resolve_result(raw, base, state.budget) do
      {:ok, url, budget} -> {:ok, url, %{state | budget: budget}, budget.retained - retained}
      {:skip, budget} -> {:skip, %{state | budget: budget}}
      {:error, reason} -> document_error(reason)
    end
  end

  defp refund(state, bytes), do: %{state | budget: budget!(Budget.refund(state.budget, bytes))}

  defp budget!({:ok, budget}), do: budget
  defp budget!({:error, reason}), do: document_error(reason)

  defp classify("loc", "url", _attrs, text), do: tagged(:page, text)
  defp classify("loc", "sitemap", _attrs, text), do: tagged(:control, text)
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

  defp tagged(role, text) do
    case blank(text) do
      nil -> :skip
      url -> {role, url}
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

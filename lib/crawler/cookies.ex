defmodule Crawler.Cookies do
  @moduledoc false

  alias Crawler.Cookies.Jar
  alias Crawler.Cookies.PublicSuffix

  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)
  @months_indexed Enum.with_index(@months, 1)
  @date_delimiters ~r/[\t\x20-\x2F\x3B-\x40\x5B-\x60\x7B-\x7E]+/
  @time_regex ~r/^(\d{1,2}):(\d{1,2}):(\d{1,2})(?:\D.*)?$/
  @day_regex ~r/^(\d{1,2})(?:\D.*)?$/
  @year_regex ~r/^(\d{2,4})(?:\D.*)?$/
  @max_expires_at DateTime.new!(~D[9999-12-31], ~T[23:59:59], "Etc/UTC")
  @token_chars ~c"!#$%&'*+-.^_`|~"

  # Limits apply to each scope jar. Capacity eviction removes the oldest-created
  # identity; replacement retains its creation order. Serialized cookie bytes
  # bound retained values independently of the cookie count.
  def limits, do: Jar.defaults()

  def entries(jar), do: jar |> Jar.new(%{}) |> Jar.entries()

  def store(jar, request_url, headers, context \\ %{}) do
    {jar, _outcome} = store_result(jar, request_url, headers, context)
    jar
  end

  def store_result(jar, request_url, headers, context \\ %{}) do
    uri = URI.parse(to_string(request_url))
    context = normalize_context(context)
    {jar, expired} = jar |> Jar.new(context) |> Jar.prune(DateTime.utc_now())
    {jar, evicted, limits} = Jar.enforce(jar)

    outcome = %{
      status: :ok,
      processed: 0,
      expired: expired,
      evicted: evicted,
      rejected: 0,
      unprocessed?: false,
      limits: limits
    }

    {jar, outcome} =
      if is_list(headers) and
           credential_ok?(uri, document_uri(uri, context), credential_mode(context)) do
        store_headers(headers, jar, uri, context, outcome, jar.limits.max_cookie_updates)
      else
        {jar, outcome}
      end

    limits = outcome.limits |> MapSet.to_list() |> Enum.sort()
    {jar, %{outcome | status: if(limits == [], do: :ok, else: :limited), limits: limits}}
  end

  defp store_headers([], jar, _uri, _context, outcome, _remaining), do: {jar, outcome}

  defp store_headers([_ | _], jar, _uri, _context, outcome, 0) do
    {jar,
     %{outcome | unprocessed?: true, limits: MapSet.put(outcome.limits, :max_cookie_updates)}}
  end

  defp store_headers([header | rest], jar, uri, context, outcome, remaining) do
    outcome = %{outcome | processed: outcome.processed + 1}

    {jar, outcome} =
      if is_binary(header) and byte_size(header) > jar.limits.max_cookie_bytes do
        {jar,
         %{
           outcome
           | rejected: outcome.rejected + 1,
             limits: MapSet.put(outcome.limits, :max_cookie_bytes)
         }}
      else
        {jar, evicted, limits} = store_one(jar, uri, header, context)

        {jar,
         %{
           outcome
           | evicted: outcome.evicted + evicted,
             limits: MapSet.union(outcome.limits, limits)
         }}
      end

    store_headers(rest, jar, uri, context, outcome, remaining - 1)
  end

  def header(jar, request_url, context \\ %{}) do
    {header, _jar, _work} = header_result(jar, request_url, context)
    header
  end

  # The state owner retains the returned jar so read-only traffic also releases
  # expired records. Candidate work excludes cookies from unrelated domains.
  def header_result(jar, request_url, context \\ %{}) do
    uri = URI.parse(to_string(request_url))
    context = normalize_context(context)
    now = DateTime.utc_now()
    {jar, expired} = jar |> Jar.new(%{}) |> Jar.prune(now)

    if map_size(jar.domains) == 0 do
      {nil, jar, %{expired: expired, examined: 0}}
    else
      build_header(jar, uri, context, DateTime.to_unix(now, :microsecond), expired)
    end
  end

  defp build_header(jar, uri, context, now_us, expired) do
    document = document_uri(uri, context)
    mode = credential_mode(context)
    navigation = navigating?(context, mode)

    case request_context(uri, document, navigation, mode, now_us) do
      nil ->
        {nil, jar, %{expired: expired, examined: 0}}

      req ->
        candidates = Jar.candidates_normalized(jar, req.host)

        matched =
          candidates
          |> Enum.filter(&cookie_matches?(&1, req))
          |> Enum.sort_by(&{-cookie_path_length(&1), &1.seq})

        {join_pairs(matched), jar, %{expired: expired, examined: length(candidates)}}
    end
  end

  defp join_pairs([]), do: nil

  defp join_pairs([first | rest]) do
    IO.iodata_to_binary([
      first.name,
      ?=,
      first.value | Enum.map(rest, &["; ", &1.name, ?=, &1.value])
    ])
  end

  defp cookie_path_length(%{path_length: length}) when is_integer(length), do: length
  defp cookie_path_length(%{path: path}), do: String.length(path)

  # A page open follows a link or a document redirect. Robots and sitemap
  # fetches inherit the document tags, so those flags are not page opens.
  # Prefetch sets `:page_open` to false and keeps the link tags.
  def request_navigation?(opts) when is_map(opts) do
    opts[:robots_fetch] != true and opts[:sitemap_fetch] != true and
      opts[:cookie_navigation] != false and opts[:page_open] != false and
      opts[:html_tag] == "a" and opts[:reference_tag] in [nil, "a", "area", "meta"]
  end

  def request_navigation?(_opts), do: false

  def assign_landed_site(opts, url) when is_map(opts) do
    if request_navigation?(opts), do: Map.put(opts, :cookie_site, url), else: opts
  end

  def credential_mode(context) do
    case normalize_context(context) do
      %{credentials: mode} when mode in [:include, :same_origin, :same_site, :omit] -> mode
      _context -> :include
    end
  end

  # The caller cookie follows the credential mode. The host rule stays outside.
  def caller_cookie?(url, context) do
    context = normalize_context(context)
    caller_cookie?(URI.parse(to_string(url)), context, credential_mode(context))
  end

  def merge_header(user, jar) when user in [nil, ""] and jar in [nil, ""], do: nil
  def merge_header(user, jar) when jar in [nil, ""], do: user
  def merge_header(user, jar) when user in [nil, ""], do: jar

  def merge_header(user, jar) do
    jar_pairs = pairs(jar)
    names = MapSet.new(jar_pairs, &elem(&1, 0))
    user_pairs = Enum.reject(pairs(user), &MapSet.member?(names, elem(&1, 0)))
    Enum.map_join(jar_pairs ++ user_pairs, "; ", fn {name, value} -> "#{name}=#{value}" end)
  end

  defp unchanged(jar), do: {jar, 0, MapSet.new()}

  defp store_one(jar, %URI{host: host}, _header, _context) when not is_binary(host),
    do: unchanged(jar)

  defp store_one(jar, %URI{} = uri, header, context) when is_binary(header) do
    case parse_set_cookie(header) do
      {:ok, name, value, attrs} -> accept(jar, name, value, attrs, uri, context)
      :error -> unchanged(jar)
    end
  end

  defp store_one(jar, _uri, _header, _context), do: unchanged(jar)

  defp accept(jar, name, value, attrs, uri, context) do
    case build(name, value, attrs, uri, context) do
      :reject ->
        unchanged(jar)

      cookie ->
        if allow_store?(jar, cookie, uri), do: keep(jar, cookie, attrs), else: unchanged(jar)
    end
  end

  defp keep(jar, cookie, attrs) do
    case deadline(attrs) do
      :delete -> unchanged(Jar.delete(jar, cookie))
      expires_at -> Jar.put(jar, Map.put(cookie, :expires_at, expires_at))
    end
  end

  defp build(name, value, attrs, %URI{scheme: scheme, host: host, path: uri_path} = uri, context) do
    # Trailing dots are removed so replace and delete use the host send compares.
    host = host |> String.trim() |> String.trim_trailing(".") |> String.downcase()

    case domain(attrs, host) do
      :reject ->
        :reject

      {domain, host_only?} ->
        shaped(name, value, attrs, uri, context, scheme, domain, host_only?, uri_path)
    end
  end

  defp shaped(name, value, attrs, uri, context, scheme, domain, host_only?, uri_path) do
    cookie = %{
      name: name,
      value: value,
      domain: domain,
      host_only?: host_only?,
      path: cookie_path(attrs, default_path(uri_path)),
      secure?: Map.has_key?(attrs, "secure"),
      same_site: same_site(attrs),
      partition: partition(attrs, uri, context)
    }

    if stored_shape?(cookie, scheme), do: cookie, else: :reject
  end

  # SameSite=None requires Secure. Partitioned (CHIPS) requires Secure, HTTPS,
  # and a non-empty registrable partition key.
  defp stored_shape?(%{same_site: :none, secure?: false}, _scheme), do: false

  defp stored_shape?(%{partition: partition} = cookie, scheme) when not is_nil(partition) do
    cookie.secure? and scheme == "https" and is_binary(partition) and partition != "" and
      prefix_ok?(cookie, scheme)
  end

  defp stored_shape?(cookie, scheme), do: prefix_ok?(cookie, scheme)

  # `__Host-` and `__Secure-` are case-sensitive. An http response cannot plant
  # or replace a Secure cookie; https can.
  defp allow_store?(_jar, %{secure?: true}, %URI{scheme: scheme}) when scheme != "https",
    do: false

  defp allow_store?(jar, %{secure?: false} = cookie, %URI{scheme: scheme})
       when scheme != "https" do
    not secure_identity?(jar, cookie)
  end

  defp allow_store?(_jar, _cookie, _uri), do: true

  defp secure_identity?(jar, cookie) do
    case Jar.get(jar, cookie) do
      %{secure?: true} -> true
      _ -> false
    end
  end

  defp prefix_ok?(%{name: "__Host-" <> _} = cookie, scheme) do
    cookie.secure? and cookie.host_only? and cookie.path == "/" and scheme == "https"
  end

  defp prefix_ok?(%{name: "__Secure-" <> _, secure?: secure?}, _scheme), do: secure?

  defp prefix_ok?(_cookie, _scheme), do: true

  defp cookie_path(attrs, default) do
    case Map.get(attrs, "path") do
      path when is_binary(path) ->
        if String.starts_with?(path, "/"), do: path, else: default

      _ ->
        default
    end
  end

  defp domain(attrs, host) do
    case Map.get(attrs, "domain") do
      nil ->
        {host, true}

      domain when is_binary(domain) ->
        stored = stored_domain(domain)
        # Trailing dots and IDNA are folded before the address check.
        ascii = PublicSuffix.normalize(stored)
        host = PublicSuffix.normalize(host)

        cond do
          stored == "" or ascii == "" -> :reject
          not String.valid?(ascii) -> :reject
          # An empty label is not a registrable name. co..uk must not bypass co.uk.
          String.contains?(ascii, "..") -> :reject
          ip?(host) or ip?(ascii) -> :reject
          not domain_match_normalized?(host, ascii) -> :reject
          PublicSuffix.public_suffix?(ascii) -> :reject
          true -> {stored, false}
        end

      _ ->
        :reject
    end
  end

  defp deadline(attrs) do
    case Map.get(attrs, "max-age") do
      nil ->
        expires_at(Map.get(attrs, "expires"))

      value ->
        case Integer.parse(to_string(value)) do
          {age, ""} when age <= 0 -> :delete
          {age, ""} -> capped_deadline(age)
          _ -> expires_at(Map.get(attrs, "expires"))
        end
    end
  end

  # DateTime.add/3 walks each year, so a huge Max-Age is capped before adding.
  defp capped_deadline(age) do
    now = DateTime.utc_now()
    room = DateTime.diff(@max_expires_at, now, :second)

    if age < room, do: DateTime.add(now, age, :second), else: @max_expires_at
  end

  defp expires_at(value) when is_binary(value) do
    case cookie_date(value) do
      {:ok, datetime} ->
        if DateTime.compare(datetime, DateTime.utc_now()) == :gt, do: datetime, else: :delete

      :error ->
        nil
    end
  end

  defp expires_at(_value), do: nil

  defp navigating?(context, mode) do
    context[:navigation] != false and mode != :same_site
  end

  defp caller_cookie?(_request, _context, :include), do: true

  defp caller_cookie?(request, context, mode) do
    credential_ok?(request, document_uri(request, context), mode)
  end

  defp request_context(%URI{host: host}, _document, _navigation, _mode, _now_us)
       when not is_binary(host),
       do: nil

  defp request_context(_uri, _document, _navigation, mode, _now_us)
       when mode not in [:include, :same_site, :same_origin],
       do: nil

  defp request_context(uri, document, navigation, mode, now_us) do
    if mode == :same_origin and not Crawler.Site.same_origin?(uri, document) do
      nil
    else
      build_request_context(uri, document, navigation, mode, now_us)
    end
  end

  defp build_request_context(uri, document, navigation, mode, now_us) do
    host = PublicSuffix.normalize(uri.host)
    request_site = PublicSuffix.registrable_domain_normalized(host)

    document_site =
      if document.host == uri.host,
        do: request_site,
        else: PublicSuffix.registrable_domain(document.host)

    same_site? = request_site != "" and request_site == document_site
    path = if is_binary(uri.path) and uri.path != "", do: uri.path, else: "/"

    if mode == :same_site and (not is_binary(document.host) or not same_site?) do
      nil
    else
      %{
        host: host,
        path: path,
        secure?: uri.scheme == "https",
        same_site?: same_site?,
        document_site: document_site,
        navigation: navigation,
        now_us: now_us
      }
    end
  end

  defp credential_ok?(%URI{host: host}, %URI{host: document_host}, :same_site)
       when is_binary(host) and is_binary(document_host) do
    same_registrable_site?(host, document_host)
  end

  defp credential_ok?(%URI{} = request, %URI{} = document, :same_origin) do
    Crawler.Site.same_origin?(request, document)
  end

  defp credential_ok?(_request, _document, :include), do: true
  defp credential_ok?(_request, _document, :omit), do: false
  defp credential_ok?(_request, _document, _mode), do: false

  defp cookie_matches?(cookie, req) do
    (not cookie.secure? or req.secure?) and
      cookie_host_ok?(cookie, req.host) and
      path_match?(cookie.path, req.path) and
      fresh_at?(cookie, req.now_us) and
      cookie_site_ok?(cookie, req.same_site?, req.navigation) and
      cookie_partition_ok?(cookie, req.document_site)
  end

  defp cookie_host_ok?(cookie, request_host) do
    domain = Map.get(cookie, :normalized_domain) || PublicSuffix.normalize(cookie.domain)

    if cookie.host_only?,
      do: request_host == domain,
      else: domain_match_normalized?(request_host, domain)
  end

  defp cookie_site_ok?(%{same_site: :none}, _same_site?, _navigation), do: true
  defp cookie_site_ok?(%{same_site: :strict}, same_site?, _navigation), do: same_site?
  defp cookie_site_ok?(_cookie, same_site?, navigation), do: same_site? or navigation

  defp same_registrable_site?(left, right) do
    site = PublicSuffix.registrable_domain(left)
    site != "" and site == PublicSuffix.registrable_domain(right)
  end

  defp cookie_partition_ok?(%{partition: nil}, _document_site), do: true

  defp cookie_partition_ok?(%{partition: partition}, document_site) do
    partition != "" and partition == document_site
  end

  defp cookie_partition_ok?(_cookie, _document_site), do: true

  defp fresh_at?(%{expires_at: nil}, _now_us), do: true

  defp fresh_at?(%{expires_at: expires_at}, now_us) do
    DateTime.to_unix(expires_at, :microsecond) > now_us
  end

  defp fresh_at?(_cookie, _now_us), do: true

  defp path_match?("/", _request_path), do: true
  defp path_match?(path, path), do: true

  defp path_match?(cookie_path, request_path) do
    cookie_size = byte_size(cookie_path)
    req_size = byte_size(request_path)

    if cookie_size > 0 and req_size > cookie_size and
         binary_part(request_path, 0, cookie_size) == cookie_path do
      :binary.at(cookie_path, cookie_size - 1) == ?/ or
        :binary.at(request_path, cookie_size) == ?/
    else
      false
    end
  end

  defp stored_domain(domain) do
    domain
    |> String.trim()
    |> String.trim_leading(".")
    |> String.trim_trailing(".")
    |> String.downcase()
  end

  # The jar keeps the Unicode domain. Matching uses the normalized ASCII form.
  defp domain_match_normalized?("", _domain), do: false
  defp domain_match_normalized?(host, host), do: true

  defp domain_match_normalized?(host, domain) do
    host_size = byte_size(host)
    domain_size = byte_size(domain)

    if domain_size > 0 and host_size > domain_size do
      prefix_size = host_size - domain_size - 1
      match?(<<_::binary-size(prefix_size), ?., ^domain::binary>>, host)
    else
      false
    end
  end

  defp parse_set_cookie(header) do
    case String.split(header, ";") do
      [pair | attrs] -> parse_pair(pair, attrs)
      _ -> :error
    end
  end

  defp parse_pair(pair, attrs) do
    case String.split(pair, "=", parts: 2) do
      [name, value] -> named_cookie(trim_spaces(name), trim_spaces(value), attrs)
      _ -> :error
    end
  end

  defp named_cookie(name, value, attrs) do
    if valid_cookie_name?(name) and no_ctl_bytes?(value) do
      {:ok, name, value, attributes(attrs)}
    else
      :error
    end
  end

  defp trim_spaces(binary), do: binary |> trim_leading_spaces() |> trim_trailing_spaces()

  defp trim_leading_spaces(<<?\s, rest::binary>>), do: trim_leading_spaces(rest)
  defp trim_leading_spaces(binary), do: binary

  defp trim_trailing_spaces(binary) do
    size = byte_size(binary)

    if size > 0 and :binary.at(binary, size - 1) == ?\s do
      binary |> binary_part(0, size - 1) |> trim_trailing_spaces()
    else
      binary
    end
  end

  defp valid_cookie_name?(<<>>), do: false
  defp valid_cookie_name?(name), do: token_bytes?(name)

  defp token_bytes?(<<>>), do: true

  defp token_bytes?(<<byte, rest::binary>>)
       when byte in ?0..?9 or byte in ?A..?Z or byte in ?a..?z or byte in @token_chars,
       do: token_bytes?(rest)

  defp token_bytes?(_binary), do: false

  defp no_ctl_bytes?(<<byte, _rest::binary>>) when byte <= 0x1F or byte == 0x7F, do: false
  defp no_ctl_bytes?(<<_byte, rest::binary>>), do: no_ctl_bytes?(rest)
  defp no_ctl_bytes?(<<>>), do: true

  defp attributes(segments) do
    Map.new(segments, fn segment ->
      case String.split(String.trim(segment), "=", parts: 2) do
        [name, value] -> {name |> String.trim() |> String.downcase(), String.trim(value)}
        [name] -> {name |> String.trim() |> String.downcase(), true}
      end
    end)
  end

  defp pairs(header) do
    header
    |> String.split(";")
    |> Enum.flat_map(fn piece ->
      case String.split(String.trim(piece), "=", parts: 2) do
        [name, value] when name != "" -> [{name, value}]
        _ -> []
      end
    end)
  end

  defp ip?(host) do
    String.valid?(host) and
      match?({:ok, _address}, :inet.parse_address(String.to_charlist(host)))
  end

  defp cookie_date(value) when is_binary(value) do
    found =
      value
      |> date_tokens()
      |> Enum.reduce(%{time: nil, day: nil, month: nil, year: nil}, &take_date_token/2)

    # The first year token is kept. A value below 1601 aborts the whole date.
    with {hour, minute, second} <- found.time,
         true <- hour in 0..23 and minute in 0..59 and second in 0..59,
         day when day in 1..31 <- found.day,
         month when is_integer(month) <- found.month,
         year when is_integer(year) and year >= 1601 <- found.year,
         {:ok, date} <- Date.new(year, month, day),
         {:ok, time} <- Time.new(hour, minute, second),
         {:ok, datetime} <- DateTime.new(date, time, "Etc/UTC") do
      {:ok, datetime}
    else
      _ -> :error
    end
  end

  defp date_tokens(value), do: String.split(value, @date_delimiters, trim: true)

  defp take_date_token(token, found) do
    take_field(found, :time, token, &time_token/1) ||
      take_field(found, :day, token, &day_token/1) ||
      take_field(found, :month, token, &month_token/1) ||
      take_field(found, :year, token, &year_token/1) ||
      found
  end

  defp take_field(found, key, token, parser) do
    if is_nil(Map.fetch!(found, key)) do
      case parser.(token) do
        {:ok, value} -> Map.put(found, key, value)
        :error -> nil
      end
    end
  end

  defp time_token(token) do
    case Regex.run(@time_regex, token) do
      [_, hour, minute, second] ->
        {:ok, {String.to_integer(hour), String.to_integer(minute), String.to_integer(second)}}

      _ ->
        :error
    end
  end

  defp day_token(token) do
    case Regex.run(@day_regex, token) do
      [_, digits] -> {:ok, String.to_integer(digits)}
      _ -> :error
    end
  end

  defp month_token(token) do
    lower = String.downcase(token)

    Enum.find_value(@months_indexed, fn {name, number} ->
      if String.starts_with?(lower, name), do: {:ok, number}
    end) || :error
  end

  defp year_token(token) do
    case Regex.run(@year_regex, token) do
      [_, digits] -> normalize_year(String.to_integer(digits))
      _ -> :error
    end
  end

  defp normalize_year(year) when year <= 69, do: {:ok, year + 2000}
  defp normalize_year(year) when year <= 99, do: {:ok, year + 1900}
  defp normalize_year(year), do: {:ok, year}

  defp same_site(attrs) do
    case attrs |> Map.get("samesite") |> same_site_token() do
      "none" -> :none
      "strict" -> :strict
      _ -> :lax
    end
  end

  defp same_site_token(value) when is_binary(value) do
    value |> String.trim() |> String.downcase()
  end

  defp same_site_token(_value), do: ""

  defp partition(attrs, request_uri, context) do
    if Map.has_key?(attrs, "partitioned") do
      %URI{host: host} = document_uri(request_uri, context)
      PublicSuffix.registrable_domain(host)
    else
      nil
    end
  end

  defp document_uri(%URI{} = request_uri, context) do
    case context_site(context) do
      nil -> request_uri
      site -> URI.parse(site)
    end
  end

  defp context_site(%{site: site}) when is_binary(site) and site != "", do: site
  defp context_site(_context), do: nil

  defp normalize_context(context) when is_map(context), do: context
  defp normalize_context(context) when is_list(context), do: Map.new(context)
  defp normalize_context(_context), do: %{}

  defp default_path(path) when not is_binary(path) or path == "", do: "/"

  defp default_path(path) do
    cond do
      not String.starts_with?(path, "/") ->
        "/"

      true ->
        case :binary.matches(path, "/") do
          matches when length(matches) < 2 ->
            "/"

          matches ->
            {start, _length} = List.last(matches)
            binary_part(path, 0, start)
        end
    end
  end
end

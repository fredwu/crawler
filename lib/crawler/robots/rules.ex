defmodule Crawler.Robots.Rules do
  @moduledoc false

  # Parsed robots.txt rules and their matching. Pure: the Store and the
  # robots loader share them.

  alias Crawler.Robots.Directives
  alias Crawler.SearchPattern
  alias Crawler.URL.Percent

  # The rules of a group are one binary, so a process that reads them copies a
  # reference, and a file of many short lines takes about as much memory as its text.
  # Each rule is `<<allow, anchored, size::32, pattern::binary-size(size)>>`. A
  # canonical pattern has no 0xFF byte, so that byte stands for its `*`.

  @token_regex ~r/[A-Za-z0-9_-]+/
  @wildcard <<0xFF>>

  def allow_all, do: %{groups: [], sitemaps: []}

  def disallow_all, do: parse("User-agent: *\nDisallow: /")

  @doc "The parsed rules keep no part of `body` alive."
  def parse(body) when is_binary(body) do
    line_end = SearchPattern.get(["\n", "\r"])
    {groups, current, sitemaps} = parse_lines(strip_bom(body), 0, line_end, {[], nil, []})
    %{groups: push_group(groups, current), sitemaps: Enum.reverse(sitemaps)}
  end

  defp parse_lines(body, offset, line_end, acc) do
    rest = byte_size(body) - offset

    case :binary.match(body, line_end, scope: {offset, rest}) do
      {at, 1} ->
        acc = body |> binary_part(offset, at - offset) |> parse_line(acc)
        parse_lines(body, at + 1, line_end, acc)

      :nomatch ->
        body |> binary_part(offset, rest) |> parse_line(acc)
    end
  end

  def allowed?(rules, url, user_agent), do: decide(agent_rules(rules, user_agent), url)

  @doc false
  def agent_rules(rules, _user_agent) when is_binary(rules), do: rules

  def agent_rules(rules, user_agent) do
    case rules do
      %{agents: %{^user_agent => matched}} -> matched
      %{groups: groups} -> groups |> matching_groups(user_agent) |> join_rules()
    end
  end

  @doc "Precomputes the rules that apply to `user_agent`."
  def compile(rules, user_agent),
    do: Map.put(rules, :agents, %{user_agent => agent_rules(rules, user_agent)})

  defp join_rules([%{rules: rules}]), do: rules
  defp join_rules(groups), do: groups |> Enum.map(& &1.rules) |> IO.iodata_to_binary()

  defp matching_groups(groups, user_agent) do
    tokens = user_agent |> product_tokens() |> Enum.filter(&product_name?/1)

    agents =
      groups
      |> Enum.flat_map(& &1.agents)
      |> MapSet.new()

    case longest_token(Enum.filter(tokens, &(MapSet.member?(agents, &1) and &1 != "*"))) do
      nil -> Enum.filter(groups, &("*" in &1.agents))
      token -> Enum.filter(groups, &(token in &1.agents))
    end
  end

  defp product_name?(<<byte, _rest::binary>>) when byte in ?a..?z, do: true
  defp product_name?(<<_byte, rest::binary>>), do: product_name?(rest)
  defp product_name?(<<>>), do: false

  defp longest_token([]), do: nil

  # The same length keeps the name that appears later in the User-Agent.
  # Mozilla and Crawler are both 7 letters, and Crawler is the later one.
  defp longest_token(tokens) do
    best = tokens |> Enum.map(&String.length/1) |> Enum.max()
    tokens |> Enum.reverse() |> Enum.find(&(String.length(&1) == best))
  end

  defp decide(rules, url), do: decide(rules, request_target(url), -1, true)

  # The longest matching rule decides, and Allow wins between two of one length.
  defp decide(<<>>, _target, _length, allowed?), do: allowed?

  defp decide(
         <<allow, anchored, size::32, pattern::binary-size(size), rest::binary>>,
         target,
         length,
         allowed?
       ) do
    rule_length = size + anchored
    decided? = rule_length < length or (rule_length == length and allowed?)

    if decided? or not matches_rule?(pattern, anchored == 1, target),
      do: decide(rest, target, length, allowed?),
      else: decide(rest, target, rule_length, allow == 1)
  end

  defp request_target(url) do
    uri = URI.parse(to_string(url))

    path =
      case uri.path do
        path when is_binary(path) and path != "" -> compare_text(path, :path)
        _ -> "/"
      end

    case uri.query do
      nil -> path
      query -> path <> "?" <> compare_text(query, :query)
    end
  end

  defp encode_rule(kind, pattern) do
    size = byte_size(pattern)

    {pattern, anchored} =
      if String.ends_with?(pattern, "$"),
        do: {binary_part(pattern, 0, size - 1), 1},
        else: {pattern, 0}

    pattern = canonical_pattern(pattern, 0, <<>>)
    <<if(kind == :allow, do: 1, else: 0), anchored, byte_size(pattern)::32, pattern::binary>>
  end

  defp canonical_pattern(pattern, offset, acc) do
    rest = byte_size(pattern) - offset

    case :binary.match(pattern, "*", scope: {offset, rest}) do
      {at, 1} ->
        piece = pattern |> binary_part(offset, at - offset) |> canonical_piece()
        canonical_pattern(pattern, at + 1, <<acc::binary, piece::binary, @wildcard>>)

      :nomatch ->
        piece = pattern |> binary_part(offset, rest) |> canonical_piece()
        <<acc::binary, piece::binary>>
    end
  end

  defp matches_rule?(pattern, anchored?, target) do
    case :binary.split(pattern, @wildcard) do
      [text] ->
        text == target or (not anchored? and String.starts_with?(target, text))

      [text, rest] ->
        String.starts_with?(target, text) and
          matches_rest?(rest, target, byte_size(text), anchored?)
    end
  end

  defp matches_rest?(pattern, target, offset, anchored?) do
    left = byte_size(target) - offset

    case :binary.split(pattern, @wildcard) do
      [text] when anchored? ->
        byte_size(text) <= left and String.ends_with?(target, text)

      [""] ->
        true

      ["", rest] ->
        matches_rest?(rest, target, offset, anchored?)

      [text | rest] ->
        case {:binary.match(target, text, scope: {offset, left}), rest} do
          {:nomatch, _rest} -> false
          {_found, []} -> true
          {{at, size}, [rest]} -> matches_rest?(rest, target, at + size, anchored?)
        end
    end
  end

  defp canonical_piece(""), do: ""

  defp canonical_piece(piece) do
    case String.split(piece, "?", parts: 2) do
      [path, query] -> compare_text(path, :path) <> "?" <> compare_text(query, :query)
      [path] -> compare_text(path, :path)
    end
  end

  defp compare_text(text, context) do
    text |> Percent.canonicalize(context) |> decode_marks(<<>>)
  end

  defp decode_marks(<<"%2a", rest::binary>>, acc), do: decode_marks(rest, <<acc::binary, "*">>)
  defp decode_marks(<<"%24", rest::binary>>, acc), do: decode_marks(rest, <<acc::binary, "$">>)
  defp decode_marks(<<byte, rest::binary>>, acc), do: decode_marks(rest, <<acc::binary, byte>>)
  defp decode_marks(<<>>, acc), do: acc

  defp product_tokens(user_agent), do: Directives.product_tokens(user_agent)

  defp agent_name("*"), do: "*"

  defp agent_name(value) do
    body = String.trim_trailing(value, "*")

    if body == "" do
      "*"
    else
      cleaned =
        if :binary.match(body, "://") == :nomatch,
          do: body,
          else: Regex.replace(Directives.url_regex(), body, " ")

      case Regex.run(@token_regex, cleaned) do
        [token] -> String.downcase(token, :ascii)
        nil -> "*"
      end
    end
  end

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(body), do: body

  defp strip_comment(line) do
    case :binary.match(line, "#") do
      {at, 1} -> binary_part(line, 0, at)
      :nomatch -> line
    end
  end

  defp parse_line(raw_line, acc) do
    case raw_line |> strip_comment() |> String.trim() do
      "" -> acc
      line -> apply_directive(directive(line), acc)
    end
  end

  defp apply_directive({:sitemap, url}, {groups, current, sitemaps}) do
    {groups, current, [:binary.copy(url) | sitemaps]}
  end

  defp apply_directive(:skip, acc), do: acc

  defp apply_directive(entry, {groups, nil, sitemaps}) do
    {groups, add_directive(new_group(), entry), sitemaps}
  end

  defp apply_directive(
         {:agent, _agent} = entry,
         {groups, %{has_rule?: true} = current, sitemaps}
       ) do
    {push_group(groups, current), add_directive(new_group(), entry), sitemaps}
  end

  defp apply_directive(entry, {groups, current, sitemaps}) do
    {groups, add_directive(current, entry), sitemaps}
  end

  defp new_group, do: %{agents: [], rules: <<>>, has_rule?: false}

  defp push_group(groups, %{agents: agents, rules: rules}) when agents != [] do
    [%{agents: Enum.reverse(agents), rules: :binary.copy(rules)} | groups]
  end

  defp push_group(groups, _current), do: groups

  defp add_directive(group, {:agent, agent}) do
    %{group | agents: [agent | group.agents]}
  end

  defp add_directive(group, {:rule, kind, path}) do
    %{group | rules: <<group.rules::binary, encode_rule(kind, path)::binary>>, has_rule?: true}
  end

  defp add_directive(group, :empty_rule) do
    %{group | has_rule?: true}
  end

  defp directive(line) do
    case :binary.match(line, ":") do
      {at, 1} ->
        name = line |> binary_part(0, at) |> String.trim() |> String.downcase(:ascii)
        value = line |> binary_part(at + 1, byte_size(line) - at - 1) |> String.trim()
        classify_directive(name, value)

      :nomatch ->
        :skip
    end
  end

  defp classify_directive("user-agent", value) when value != "", do: {:agent, agent_name(value)}
  defp classify_directive("allow", value) when value != "", do: {:rule, :allow, value}
  defp classify_directive("allow", ""), do: :empty_rule
  defp classify_directive("disallow", value) when value != "", do: {:rule, :disallow, value}
  defp classify_directive("disallow", ""), do: :empty_rule
  defp classify_directive("sitemap", value) when value != "", do: {:sitemap, value}
  defp classify_directive(_name, _value), do: :skip
end

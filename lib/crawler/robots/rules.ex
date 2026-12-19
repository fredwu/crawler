defmodule Crawler.Robots.Rules do
  @moduledoc false

  # Parsed robots.txt rules and their matching. Pure: the Store and the
  # robots loader share them.

  alias Crawler.Robots.Directives
  alias Crawler.URL.Percent

  def allow_all, do: %{groups: [], sitemaps: []}

  def disallow_all do
    %{groups: [%{agents: ["*"], rules: [disallow: compile_rule("/")]}], sitemaps: []}
  end

  def parse(body) when is_binary(body) do
    lines =
      body
      |> strip_bom()
      |> String.split(~r/\r\n|\n|\r/)
      |> Enum.map(&strip_comment/1)
      |> Enum.map(&String.trim/1)

    %{groups: group_lines(lines), sitemaps: sitemap_lines(lines)}
  end

  def parse(_body), do: allow_all()

  def allowed?(rules, url, user_agent), do: decide(agent_rules(rules, user_agent), url)

  @doc false
  def agent_rules(rules, _user_agent) when is_list(rules), do: rules
  def agent_rules(nil, _user_agent), do: []

  def agent_rules(rules, user_agent) do
    case rules do
      %{agents: %{^user_agent => matched}} -> matched
      %{groups: groups} -> groups |> matching_groups(user_agent) |> Enum.flat_map(& &1.rules)
      _ -> []
    end
  end

  @doc "Precomputes the rules that apply to `user_agent`."
  def compile(rules, user_agent),
    do: Map.put(rules, :agents, %{user_agent => agent_rules(rules, user_agent)})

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

  defp product_name?(token), do: String.match?(token, ~r/[a-z]/)

  defp longest_token([]), do: nil

  # The same length keeps the name that appears later in the User-Agent.
  # Mozilla and Crawler are both 7 letters, and Crawler is the later one.
  defp longest_token(tokens) do
    best = tokens |> Enum.map(&String.length/1) |> Enum.max()
    tokens |> Enum.reverse() |> Enum.find(&(String.length(&1) == best))
  end

  defp decide(rules, url) do
    target = request_target(url)

    matches =
      for {kind, %{pieces: pieces, anchored?: anchored?, length: length}} <- rules,
          matches_rule?(pieces, anchored?, target) do
        {length, kind}
      end

    case matches do
      [] ->
        true

      _ ->
        best = matches |> Enum.map(&elem(&1, 0)) |> Enum.max()
        winners = for {length, kind} <- matches, length == best, do: kind
        :allow in winners
    end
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

  defp compile_rule(pattern) do
    {body, anchored?} =
      if String.ends_with?(pattern, "$") do
        {binary_part(pattern, 0, byte_size(pattern) - 1), true}
      else
        {pattern, false}
      end

    pieces = body |> String.split("*") |> Enum.map(&canonical_piece/1)
    stars = max(length(pieces) - 1, 0)

    length =
      Enum.reduce(pieces, stars, fn piece, total -> total + byte_size(piece) end) +
        if(anchored?, do: 1, else: 0)

    %{pieces: pieces, anchored?: anchored?, length: length}
  end

  defp matches_rule?([first | rest], anchored?, target) do
    if String.starts_with?(target, first),
      do: match_pieces(rest, target, byte_size(first), anchored?),
      else: false
  end

  defp match_pieces([], target, offset, anchored?),
    do: not anchored? or offset == byte_size(target)

  defp match_pieces([last], target, offset, true) do
    byte_size(last) <= byte_size(target) - offset and String.ends_with?(target, last)
  end

  defp match_pieces(["" | rest], target, offset, anchored?),
    do: match_pieces(rest, target, offset, anchored?)

  defp match_pieces([piece | rest], target, offset, anchored?) do
    case :binary.match(target, piece, scope: {offset, byte_size(target) - offset}) do
      {at, size} -> match_pieces(rest, target, at + size, anchored?)
      :nomatch -> false
    end
  end

  defp canonical_piece(piece) do
    case String.split(piece, "?", parts: 2) do
      [path, query] -> compare_text(path, :path) <> "?" <> compare_text(query, :query)
      [path] -> compare_text(path, :path)
    end
  end

  defp compare_text(text, context) do
    text
    |> Percent.canonicalize(context)
    |> String.replace("%2a", "*")
    |> String.replace("%24", "$")
  end

  defp product_tokens(user_agent), do: Directives.product_tokens(user_agent)

  defp agent_name("*"), do: "*"

  defp agent_name(value) do
    body = String.trim_trailing(value, "*")

    cond do
      body == "" ->
        "*"

      true ->
        case Regex.run(
               ~r/[A-Za-z0-9_-]+/,
               Regex.replace(~r/[A-Za-z][A-Za-z0-9+.-]*:\/\/[^\s<>)]+/, body, " ")
             ) do
          [token] -> String.downcase(token)
          nil -> "*"
        end
    end
  end

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(body), do: body

  defp strip_comment(line) do
    case String.split(line, "#", parts: 2) do
      [head, _] -> head
      [head] -> head
    end
  end

  defp sitemap_lines(lines) do
    Enum.flat_map(lines, fn line ->
      case directive(line) do
        {:sitemap, url} -> [url]
        _ -> []
      end
    end)
  end

  defp group_lines(lines) do
    {groups, current} =
      Enum.reduce(lines, {[], nil}, fn
        "", acc ->
          acc

        line, {groups, nil} ->
          {groups, add_line(new_group(), line)}

        line, {groups, current} ->
          case directive(line) do
            {:agent, _agent} when current.has_rule? ->
              {push_group(groups, current), add_line(new_group(), line)}

            _ ->
              {groups, add_line(current, line)}
          end
      end)

    push_group(groups, current)
  end

  defp new_group, do: %{agents: [], rules: [], has_rule?: false}

  defp push_group(groups, %{agents: agents, rules: rules}) when agents != [] do
    [%{agents: Enum.reverse(agents), rules: Enum.reverse(rules)} | groups]
  end

  defp push_group(groups, _current), do: groups

  defp add_line(group, line) do
    case directive(line) do
      {:agent, agent} ->
        %{group | agents: [agent | group.agents]}

      {:rule, kind, path} ->
        %{group | rules: [{kind, compile_rule(path)} | group.rules], has_rule?: true}

      :empty_rule ->
        %{group | has_rule?: true}

      _ ->
        group
    end
  end

  defp directive(line) do
    case String.split(line, ":", parts: 2) do
      [name, value] ->
        name = name |> String.trim() |> String.downcase()
        value = String.trim(value)

        cond do
          name == "user-agent" and value != "" -> {:agent, agent_name(value)}
          name == "allow" and value != "" -> {:rule, :allow, value}
          name == "allow" -> :empty_rule
          name == "disallow" and value != "" -> {:rule, :disallow, value}
          name == "disallow" -> :empty_rule
          name == "sitemap" and value != "" -> {:sitemap, value}
          true -> :skip
        end

      _ ->
        :skip
    end
  end
end

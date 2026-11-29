defmodule Crawler.Parser.CssParser.Scanner do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Parser.CssParser.Identifier
  alias Crawler.Parser.CssParser.ImportRule
  alias Crawler.Parser.CssParser.Value

  require Identifier

  @image_properties MapSet.new(~w(
    background background-image
    border-image border-image-source
    mask mask-image
    list-style list-style-image
    cursor content
    fill stroke clip-path
    marker marker-start marker-mid marker-end
  ))

  # The state and the garbage of one token.
  @scan_scratch 8_192
  # The map of the facts. The notes and the URLs of the source maps replace values.
  @facts_words 20
  # A block that is open, or a function that is open with its fallback.
  @frame_words 12
  # A record with its cells, its lists, and the fallback of a variable.
  @record_words %{token: 0, binding: 14, registration: 18, use: 14}
  @reverse_words 2

  def analyze_result(body, opts, budget) when is_binary(body) do
    budget = take!(Budget.reserve(budget, @scan_scratch))
    state = walk(body, 0, initial(Keyword.get(opts, :mode, :stylesheet), budget))
    state = drop_name(state, state.decl_bytes + state.property_bytes)

    budget = take!(Budget.grow(state.budget, @facts_words))

    facts = %{
      resources: Enum.reverse(state.resources),
      comments: state.comments,
      bindings: Enum.reverse(state.bindings),
      uses: Enum.reverse(state.uses),
      registrations: Enum.reverse(state.registrations),
      source_map_notes: [],
      source_map_urls: []
    }

    budget =
      take!(
        Budget.release(
          budget,
          @scan_scratch + state.stack_bytes + state.rule_bytes + state.reverse_bytes
        )
      )

    {:ok, facts, budget}
  catch
    {:css_budget, reason} -> {:error, reason}
  end

  defp initial(mode, budget) do
    %{
      budget: budget,
      stack_bytes: 0,
      rule_bytes: 0,
      reverse_bytes: 0,
      mode: mode,
      stack: [],
      resources: [],
      comments: [],
      depth: 0,
      font_depth: nil,
      font_src?: false,
      src_pending?: false,
      at_rule: nil,
      rule: nil,
      prelude: :ready,
      import_rule: nil,
      suppress_depth: nil,
      condition_depth: nil,
      decl_name: nil,
      decl_bytes: 0,
      value?: false,
      binding: nil,
      bindings: [],
      uses: [],
      property: nil,
      property_name: nil,
      property_bytes: 0,
      registrations: [],
      rule_id: 0,
      next_rule: 0,
      rule_ids: []
    }
  end

  defp walk(body, offset, state) do
    {body, offset, comments, budget} = Value.trivia(body, offset, state.budget, state.comments)
    step(body, offset, %{state | comments: comments, budget: budget})
  end

  defp step(<<>>, _offset, state), do: state |> finish_import() |> commit_value()

  defp step(<<"@", body::binary>>, offset, state) do
    {word, tail, bytes, budget} = Identifier.take(body, state.budget)
    finish = offset + 1 + byte_size(body) - byte_size(tail)
    state = %{state | budget: budget} |> drop_import() |> begin_at(fold(word))
    state = drop_name(state, bytes)
    walk(tail, finish, %{state | src_pending?: false})
  end

  defp step(<<"{", tail::binary>>, offset, state) do
    walk(tail, offset + 1, open_block(state))
  end

  defp step(<<"}", tail::binary>>, offset, state) do
    walk(tail, offset + 1, close_block(state))
  end

  defp step(<<";", tail::binary>>, offset, state) do
    walk(tail, offset + 1, end_semicolon(state))
  end

  defp step(<<":", tail::binary>>, offset, state) do
    walk(tail, offset + 1, mark_src(state))
  end

  defp step(<<"#", body::binary>>, offset, state) do
    {_name, tail, bytes, budget} = Identifier.take(body, state.budget)
    state = drop_name(%{state | budget: budget}, bytes)
    finish = offset + 1 + byte_size(body) - byte_size(tail)
    state = hash_import(state)
    walk(tail, finish, finish_token(state, %{stack: consume_hash(state.stack)}))
  end

  defp step(<<")", tail::binary>>, offset, state) do
    walk(tail, offset + 1, finish_token(close_top(state), %{}))
  end

  defp step(<<",", tail::binary>>, offset, state) do
    state = state |> comma_var() |> comma_import()
    walk(tail, offset + 1, finish_token(state, %{stack: next_candidate(state.stack)}))
  end

  defp step(<<"(", tail::binary>>, offset, state) do
    state = open_import_paren(state)
    walk(tail, offset + 1, finish_token(push_frame(state, fn -> :other end), %{}))
  end

  defp step(body, offset, state) do
    case Value.quote_info(body) do
      nil ->
        code(body, offset, state)

      _quote ->
        {token, tail, finish, valid?, budget} = Value.quoted(body, offset, state.budget)

        state =
          %{state | budget: budget} |> accept_quoted(token, valid?) |> release_token(token)

        walk(tail, finish, finish_token(state, %{stack: used_candidate(state.stack)}))
    end
  end

  defp code(<<byte, _rest::binary>> = body, offset, state)
       when Identifier.name_byte(byte) or byte == ?\\ do
    {word, tail, bytes, budget} = Identifier.take(body, state.budget)
    state = %{state | budget: budget}
    finish = offset + byte_size(body) - byte_size(tail)

    case tail do
      <<"(", inner::binary>> ->
        function(fold(word), inner, finish + 1, drop_name(state, bytes))

      _other ->
        atom(body, tail, offset, finish, state |> note_word(word) |> own_name(word, bytes))
    end
  end

  defp code(<<byte, tail::binary>>, offset, %{import_rule: rule} = state) when is_map(rule) do
    state = %{state | import_rule: ImportRule.symbol(rule, byte)}
    walk(tail, offset + 1, state)
  end

  defp code(body, offset, state) do
    <<_byte, tail::binary>> = body
    atom(body, tail, offset, offset + 1, %{state | src_pending?: false})
  end

  defp function("url", body, offset, state) do
    state = feed_url(state)

    {token, tail, finish, comments, budget} =
      Value.url(body, offset, state.budget, state.comments)

    state = %{state | budget: budget} |> accept_url(token) |> release_token(token)

    walk(
      tail,
      finish,
      finish_token(state, %{
        stack: used_candidate(state.stack),
        comments: comments
      })
    )
  end

  defp function("var", body, offset, state) do
    state = %{state | budget: take!(Budget.count(state.budget, :facts))}
    state = import_call(state, "var")
    state = push_frame(state, fn -> {:var, :name, nil, empty_fallback()} end)
    walk(body, offset, finish_token(state, %{}))
  end

  defp function(name, body, offset, state) do
    state = import_call(state, name)
    walk(body, offset, finish_token(push_frame(state, fn -> function_frame(name) end), %{}))
  end

  defp function_frame(name) when name in ["image-set", "-webkit-image-set"],
    do: {:image_set, true}

  defp function_frame("image"), do: {:image, true}
  defp function_frame(_name), do: :other

  defp atom(body, tail, offset, finish, state) do
    if image_set_candidate?(state.stack) and is_nil(state.import_rule) do
      {token, bare_tail, bare_finish, budget} = Value.bare(body, offset, state.budget)
      state = %{state | budget: budget}
      {keep?, state} = token_test(state, token.value, &bare_url?/1)
      state = if keep?, do: keep_resource(state, token), else: state
      state = release_token(state, token)
      walk(bare_tail, bare_finish, finish_ident(state, %{stack: used_candidate(state.stack)}))
    else
      walk(tail, finish, finish_ident(state))
    end
  end

  defp accept_url(state, nil) do
    if import?(state), do: feed_address(state, nil), else: state
  end

  defp accept_url(state, token) do
    if import?(state) do
      feed_address(state, token)
    else
      keep_picture(state, token)
    end
  end

  defp accept_quoted(state, _token, false), do: state

  defp accept_quoted(state, token, true) do
    cond do
      import?(state) -> feed_address(state, token)
      candidate?(state.stack) -> keep_resource(capture_syntax(state, token), token)
      true -> capture_syntax(state, token)
    end
  end

  defp feed_address(state, token) do
    state = if token, do: keep_bytes(state, token), else: state

    case ImportRule.address(state.import_rule, token) do
      {:picture, rule} -> keep_picture(%{state | import_rule: rule}, token)
      {:keep, rule} -> %{state | import_rule: rule}
    end
  end

  defp keep_picture(%{at_rule: :namespace} = state, _token), do: state

  defp keep_picture(state, token) do
    {local?, state} = token_test(state, token.value, &local_fragment?/1)
    if local?, do: state, else: keep_resource(state, token)
  end

  defp keep_resource(state, token) do
    case capture_kind(state) do
      :drop ->
        state

      :binding ->
        put_binding_url(state, token)

      :initial ->
        put_initial(state, token)

      :var ->
        put_var_url(state, token)

      :resource ->
        state = record_token(state, token)
        %{state | resources: [typed(token, resource_kind(state)) | state.resources]}
    end
  end

  defp capture_kind(state) do
    cond do
      suppressed?(state) -> :drop
      condition?(state) -> :drop
      fallback_context?(state) -> :var
      var_frame?(state) -> :var
      is_map(state.binding) -> :binding
      initial?(state) -> :initial
      true -> :resource
    end
  end

  defp put_binding_url(state, token) do
    state = record_token(state, token)
    urls = [typed(token, :url) | state.binding.urls]
    %{state | binding: %{state.binding | urls: urls}}
  end

  defp put_initial(state, token) do
    state = keep_bytes(state, token)
    %{state | property: %{state.property | initial: typed(token, :url)}}
  end

  defp put_var_url(state, token) do
    state = record_token(state, token)
    state = reserve_stack_copy(state)
    token = typed(token, :url)
    state = %{state | stack: add_fallback_url(state.stack, token)}
    release_stack_copy(state)
  end

  defp add_fallback_url([{:var, :fallback, name, fallback} | tail], token) do
    fallback = %{fallback | urls: [token | fallback.urls]}
    [{:var, :fallback, name, fallback} | tail]
  end

  defp add_fallback_url([frame | tail], token), do: [frame | add_fallback_url(tail, token)]
  defp add_fallback_url([], _token), do: []

  defp resource_kind(%{font_src?: true}), do: :font
  defp resource_kind(_state), do: :url

  defp local_fragment?(value) do
    value |> String.trim() |> String.starts_with?("#")
  end

  defp begin_at(state, "import"), do: begin_import(state)

  defp begin_at(state, "namespace") do
    %{state | at_rule: :namespace, rule: :namespace, prelude: close_prelude(state)}
  end

  defp begin_at(%{depth: 0, prelude: :imports} = state, "charset") do
    %{state | rule: :charset, prelude: :closed}
  end

  defp begin_at(state, "charset"), do: %{state | rule: :charset}
  defp begin_at(state, "layer"), do: %{state | rule: :layer}
  defp begin_at(state, "supports-condition"), do: %{state | rule: :supports_condition}

  defp begin_at(state, "font-face") do
    %{state | at_rule: :font_face, rule: :font_face}
  end

  defp begin_at(state, "property") do
    %{drop_property(state) | rule: :property}
  end

  defp begin_at(state, name) when name in ["media", "supports", "container"] do
    %{state | rule: :other, condition_depth: state.depth}
  end

  defp begin_at(state, _name), do: %{state | rule: :other}

  defp begin_import(%{mode: :declarations} = state) do
    %{state | rule: :import, import_rule: ImportRule.declaration()}
  end

  defp begin_import(state) do
    emit? = state.depth == 0 and state.prelude != :closed and not suppressed?(state)
    %{state | rule: :import, import_rule: ImportRule.new(emit?)}
  end

  defp close_prelude(%{depth: 0}), do: :closed
  defp close_prelude(state), do: state.prelude

  defp drop_import(%{import_rule: nil} = state), do: state
  defp drop_import(state), do: %{state | import_rule: nil}

  defp finish_import(%{import_rule: nil} = state), do: state

  defp finish_import(state) do
    case ImportRule.finish(state.import_rule) do
      {:emit, token} ->
        state = record_token(state, token)
        prelude = if state.prelude == :closed, do: :closed, else: :imports

        %{
          state
          | import_rule: nil,
            prelude: prelude,
            resources: [typed(token, :import) | state.resources]
        }

      :drop ->
        %{state | import_rule: nil}
    end
  end

  defp open_block(state) do
    state = state |> drop_decl() |> prelude_block() |> open_rule() |> keep_property_name()
    depth = state.depth + 1

    state = %{
      state
      | depth: depth,
        font_depth: opened_font_depth(state, depth),
        at_rule: nil,
        src_pending?: false,
        property: started_property(state, depth),
        rule: nil,
        value?: false,
        decl_name: nil
    }

    commit_value(state)
  end

  defp prelude_block(%{import_rule: rule} = state) when is_map(rule) do
    %{state | import_rule: nil, suppress_depth: state.depth + 1}
  end

  defp prelude_block(state) do
    state
    |> clear_condition()
    |> close_on_block()
  end

  defp clear_condition(%{condition_depth: depth, depth: depth} = state) when is_integer(depth) do
    %{state | condition_depth: nil}
  end

  defp clear_condition(state), do: state

  defp close_on_block(%{depth: 0, rule: :supports_condition} = state), do: state
  defp close_on_block(%{depth: 0, prelude: :closed} = state), do: state
  defp close_on_block(%{depth: 0} = state), do: %{state | prelude: :closed}
  defp close_on_block(state), do: state

  defp started_property(%{rule: :property, property_name: name}, depth) when is_binary(name) do
    %{name: name, depth: depth, syntax_url?: false, initial: nil}
  end

  defp started_property(state, _depth), do: state.property

  defp opened_font_depth(%{at_rule: :font_face, font_depth: nil}, depth), do: depth
  defp opened_font_depth(state, _depth), do: state.font_depth

  defp close_block(state) do
    state = state |> drop_decl() |> commit_value() |> close_property() |> close_rule()
    closed_font? = state.font_depth == state.depth
    depth = max(state.depth - 1, 0)

    %{
      state
      | depth: depth,
        font_depth: closed_font(state.font_depth, closed_font?),
        font_src?: state.font_src? and not closed_font?,
        src_pending?: false,
        at_rule: nil,
        value?: false,
        decl_name: nil,
        suppress_depth: next_suppress(state.suppress_depth, depth)
    }
  end

  defp close_property(%{property: %{depth: depth} = property, depth: depth} = state) do
    state = fact(state, :registration)

    %{
      state
      | property: nil,
        property_name: nil,
        registrations: [registration(property) | state.registrations]
    }
  end

  defp close_property(state), do: state

  defp open_rule(%{mode: :declarations} = state), do: state

  defp open_rule(state) do
    state = %{
      state
      | budget: take!(Budget.reserve(state.budget, Budget.heap(@frame_words))),
        rule_bytes: state.rule_bytes + Budget.heap(@frame_words)
    }

    next_rule = state.next_rule + 1

    %{
      state
      | rule_ids: [state.rule_id | state.rule_ids],
        rule_id: next_rule,
        next_rule: next_rule
    }
  end

  defp close_rule(%{mode: :declarations} = state), do: state

  defp close_rule(%{rule_ids: [rule_id | rule_ids]} = state) do
    %{
      state
      | rule_id: rule_id,
        rule_ids: rule_ids,
        budget: take!(Budget.release(state.budget, Budget.heap(@frame_words))),
        rule_bytes: state.rule_bytes - Budget.heap(@frame_words)
    }
  end

  defp close_rule(state), do: state

  defp registration(property) do
    %{name: property.name, syntax_url?: property.syntax_url?, initial: property.initial}
  end

  defp closed_font(_depth, true), do: nil
  defp closed_font(depth, false), do: depth

  defp next_suppress(suppress, depth) when is_integer(suppress) and depth < suppress, do: nil
  defp next_suppress(suppress, _depth), do: suppress

  defp end_semicolon(state) do
    state =
      state
      |> drop_decl()
      |> finish_import()
      |> commit_value()
      |> close_statement()

    %{
      state
      | rule: nil,
        at_rule: nil,
        condition_depth: nil,
        font_src?: false,
        src_pending?: false,
        value?: false,
        decl_name: nil
    }
  end

  defp close_statement(%{depth: 0} = state), do: statement_prelude(state)
  defp close_statement(state), do: state
  defp statement_prelude(%{prelude: :closed} = state), do: state

  defp statement_prelude(%{rule: :layer, prelude: :imports} = state),
    do: %{state | prelude: :closed}

  defp statement_prelude(state), do: state

  defp commit_value(%{binding: nil} = state), do: state

  defp commit_value(state) do
    binding = %{
      state.binding
      | urls: Enum.reverse(state.binding.urls),
        aliases: Enum.reverse(state.binding.aliases)
    }

    %{state | binding: nil, bindings: [binding | state.bindings]}
  end

  defp mark_src(state) do
    state = feed_symbol(state, ?:)

    state = %{
      state
      | font_src?: state.font_src? or src_descriptor?(state),
        src_pending?: false,
        at_rule: nil
    }

    if declaration_ready?(state), do: open_value(state), else: state
  end

  defp open_value(state) do
    state = %{state | budget: take!(Budget.count(state.budget, :facts))}

    state =
      if match?("--" <> _, state.decl_name) do
        {name, state} = state |> record(:binding) |> keep_name(state.decl_name)
        %{drop_decl(state) | decl_name: name}
      else
        state
      end

    state
    |> Map.put(:value?, true)
    |> Map.put(:binding, new_binding(state.decl_name, state.rule_id))
    |> reset_descriptor()
  end

  defp reset_descriptor(%{property: property} = state) when is_map(property) do
    property =
      case state.decl_name do
        "syntax" -> %{property | syntax_url?: false}
        "initial-value" -> %{property | initial: nil}
        _name -> property
      end

    %{state | property: property}
  end

  defp reset_descriptor(state), do: state

  defp new_binding("--" <> _ = name, rule_id) do
    %{name: name, urls: [], aliases: [], rule_id: rule_id}
  end

  defp new_binding(_name, _rule_id), do: nil

  defp src_descriptor?(state), do: state.src_pending? and font_face?(state)

  defp font_face?(%{font_depth: depth, depth: current}) when is_integer(depth),
    do: current >= depth

  defp font_face?(_state), do: false

  defp note_word(state, word) do
    state
    |> put_src(word)
    |> put_decl(word)
    |> put_property_name(word)
    |> feed_var_name(word)
    |> feed_import_ident(word)
  end

  defp put_src(state, word),
    do: %{state | src_pending?: font_face?(state) and fold(word) == "src"}

  defp put_decl(state, "--" <> _ = word) do
    if declaration_ready?(state), do: %{drop_decl(state) | decl_name: word}, else: state
  end

  defp put_decl(state, word) do
    if declaration_ready?(state), do: %{drop_decl(state) | decl_name: fold(word)}, else: state
  end

  defp put_property_name(%{rule: :property, depth: 0, property: nil} = state, "--" <> _ = word) do
    %{state | property_name: word}
  end

  defp put_property_name(state, _word), do: state

  defp declaration_ready?(state) do
    state.stack == [] and not state.value? and not import?(state) and declaration_context?(state) and
      not condition?(state) and not suppressed?(state)
  end

  defp declaration_context?(state), do: state.mode == :declarations or state.depth > 0

  defp feed_var_name(%{stack: [{:var, :name, _name, fallback} | tail]} = state, word) do
    {word, state} = keep_name(state, word)
    %{state | stack: [{:var, :args, word, fallback} | tail]}
  end

  defp feed_var_name(state, _word), do: state

  defp feed_import_ident(%{import_rule: nil} = state, _word), do: state

  defp feed_import_ident(state, word) do
    %{state | import_rule: ImportRule.ident(state.import_rule, fold(word))}
  end

  defp close_top(%{stack: [{:var, _stage, name, fallback} | tail]} = state) do
    state = commit_var(%{state | stack: tail}, name, fallback)
    state |> pop_frame_budget() |> close_import_paren()
  end

  defp close_top(%{stack: []} = state), do: close_import_paren(state)

  defp close_top(%{stack: [_frame | tail]} = state) do
    stack = used_candidate(tail)
    state |> Map.put(:stack, stack) |> pop_frame_budget() |> close_import_paren()
  end

  defp commit_var(state, name, fallback) do
    fallback = normalize_fallback(fallback)

    cond do
      not is_binary(name) ->
        state

      fallback_context?(state) ->
        attach_fallback_alias(state, name, fallback)

      is_map(state.binding) ->
        add_alias(state, name, fallback)

      use?(state) ->
        state = fact(state, :use)
        use = %{name: name, fallback: fallback, rule_id: state.rule_id}
        %{state | uses: [use | state.uses]}

      true ->
        state
    end
  end

  defp attach_fallback_alias(state, name, fallback) do
    state = state |> fact(:use) |> reserve_stack_copy()
    state = %{state | stack: put_fallback_alias(state.stack, name, fallback)}
    release_stack_copy(state)
  end

  defp put_fallback_alias([{:var, :fallback, outer, acc} | tail], name, fallback) do
    nested = %{name: name, fallback: fallback}
    acc = %{acc | aliases: [nested | acc.aliases]}
    [{:var, :fallback, outer, acc} | tail]
  end

  defp put_fallback_alias([frame | tail], name, fallback) do
    [frame | put_fallback_alias(tail, name, fallback)]
  end

  defp put_fallback_alias([], _name, _fallback), do: []

  defp normalize_fallback(%{urls: [], aliases: []}), do: nil

  defp normalize_fallback(fallback),
    do: %{fallback | urls: Enum.reverse(fallback.urls), aliases: Enum.reverse(fallback.aliases)}

  defp empty_fallback, do: %{urls: [], aliases: []}

  defp add_alias(state, name, fallback) do
    state = fact(state, :use)
    entry = %{name: name, fallback: fallback}
    binding = %{state.binding | aliases: [entry | state.binding.aliases]}
    %{state | binding: binding}
  end

  defp use?(state) do
    state.value? and image_name?(state.decl_name) and not state.font_src? and
      is_nil(state.binding) and
      not suppressed?(state) and not condition?(state) and not import?(state) and
      not initial?(state)
  end

  defp image_name?(name) when is_binary(name), do: MapSet.member?(@image_properties, name)
  defp image_name?(_name), do: false

  defp comma_var(%{stack: [{:var, :args, name, fallback} | tail]} = state) do
    %{state | stack: [{:var, :fallback, name, fallback} | tail]}
  end

  defp comma_var(state), do: state

  defp comma_import(%{import_rule: nil} = state), do: state

  defp comma_import(state) do
    %{state | import_rule: ImportRule.comma(state.import_rule)}
  end

  defp open_import_paren(%{import_rule: nil} = state), do: state

  defp open_import_paren(state) do
    %{state | import_rule: ImportRule.paren(state.import_rule)}
  end

  defp close_import_paren(%{import_rule: nil} = state), do: state

  defp close_import_paren(state) do
    %{state | import_rule: ImportRule.close_paren(state.import_rule)}
  end

  defp import_call(%{import_rule: nil} = state, _name), do: state

  defp import_call(state, name) do
    %{state | import_rule: ImportRule.function(state.import_rule, name)}
  end

  # Value.url/2 consumes the closing parenthesis, so url() must not push paren depth.
  defp feed_url(%{import_rule: nil} = state), do: state

  defp feed_url(state) do
    %{state | import_rule: ImportRule.function(state.import_rule, "url")}
  end

  defp feed_symbol(%{import_rule: nil} = state, _char), do: state

  defp feed_symbol(state, char) do
    %{state | import_rule: ImportRule.symbol(state.import_rule, char)}
  end

  defp hash_import(%{import_rule: nil} = state), do: state

  defp hash_import(state) do
    %{state | import_rule: ImportRule.symbol(state.import_rule, ?#)}
  end

  defp import?(%{import_rule: rule}) when is_map(rule), do: true
  defp import?(_state), do: false

  defp var_frame?(%{stack: [{:var, _stage, _name, _fallback} | _]}), do: true
  defp var_frame?(_state), do: false

  defp fallback_context?(%{stack: stack}), do: Enum.any?(stack, &fallback_frame?/1)
  defp fallback_frame?({:var, :fallback, _name, _fallback}), do: true
  defp fallback_frame?(_frame), do: false

  defp suppressed?(%{suppress_depth: depth, depth: current}) when is_integer(depth),
    do: current >= depth

  defp suppressed?(_state), do: false

  defp condition?(%{condition_depth: depth, depth: current}) when is_integer(depth),
    do: depth == current

  defp condition?(_state), do: false

  defp initial?(%{
         property: %{depth: depth},
         depth: current,
         value?: true,
         decl_name: "initial-value"
       })
       when current >= depth,
       do: true

  defp initial?(_state), do: false

  defp capture_syntax(state, token) do
    if syntax_value?(state) do
      {syntax_url?, state} = token_test(state, token.value, &(String.trim(&1) == "<url>"))
      %{state | property: %{state.property | syntax_url?: syntax_url?}}
    else
      state
    end
  end

  defp syntax_value?(%{
         property: %{depth: depth},
         depth: current,
         value?: true,
         decl_name: "syntax"
       })
       when current >= depth,
       do: true

  defp syntax_value?(_state), do: false

  defp finish_token(state, changes) do
    state
    |> Map.merge(changes)
    |> Map.merge(%{at_rule: nil, src_pending?: false})
  end

  defp finish_ident(state, changes \\ %{}) do
    state
    |> Map.merge(changes)
    |> Map.put(:at_rule, namespace_prelude(state.at_rule))
  end

  defp namespace_prelude(:namespace), do: :namespace
  defp namespace_prelude(_rule), do: nil

  defp candidate?([{:image_set, true} | _]), do: true
  defp candidate?([{:image, true} | _]), do: true
  defp candidate?(_stack), do: false
  defp image_set_candidate?([{:image_set, true} | _]), do: true
  defp image_set_candidate?(_stack), do: false
  defp used_candidate([{:image_set, _candidate} | tail]), do: [{:image_set, false} | tail]
  defp used_candidate([{:image, _candidate} | tail]), do: [{:image, false} | tail]
  defp used_candidate(stack), do: stack
  defp next_candidate([{:image_set, _candidate} | tail]), do: [{:image_set, true} | tail]
  defp next_candidate([{:image, _candidate} | tail]), do: [{:image, true} | tail]
  defp next_candidate(stack), do: stack
  defp consume_hash([{:image, _candidate} | _tail] = stack), do: stack
  defp consume_hash(stack), do: used_candidate(stack)

  defp bare_url?(value) do
    String.contains?(value, ["/", "."]) and
      not Regex.match?(~r/^\d+(\.\d+)?(x|dpi|dppx)$/i, value)
  end

  defp fact(state, kind), do: record(state, kind, 1)

  defp record(state, kind, facts \\ 0) do
    state = %{
      state
      | budget: take!(Budget.grow(state.budget, Map.fetch!(@record_words, kind), 0, facts: facts))
    }

    bytes = Budget.heap(@reverse_words)

    %{
      state
      | budget: take!(Budget.reserve(state.budget, bytes)),
        reverse_bytes: state.reverse_bytes + bytes
    }
  end

  defp record_token(state, token), do: state |> keep_bytes(token) |> record(:token)

  defp keep_bytes(state, %{value: value}), do: keep(state, Value.token_words(), value)

  # The reader reserved the bytes of its token, and a kept one is charged.
  defp release_token(state, nil), do: state

  defp release_token(state, token),
    do: %{state | budget: take!(Budget.release(state.budget, Value.token_bytes(token)))}

  # The maps of one shape share their keys.
  defp typed(%{start: start, length: length, value: value, quote: quote, closed?: closed?}, kind),
    do: %{start: start, length: length, value: value, quote: quote, closed?: closed?, kind: kind}

  defp typed(%{start: start, length: length, value: value, quote: quote}, kind),
    do: %{start: start, length: length, value: value, quote: quote, kind: kind}

  # A kept name does not keep the source.
  defp keep_name(state, name) do
    state = keep(state, 0, name)
    {:binary.copy(name), state}
  end

  # The bytes of a name that the reader made stay charged for the fields that have
  # it, until another name takes their place.
  defp own_name(state, word, bytes) do
    state = if state.decl_name === word, do: own_field(state, :decl_bytes, bytes), else: state

    state =
      if state.property_name === word,
        do: own_field(state, :property_bytes, bytes),
        else: state

    drop_name(state, bytes)
  end

  defp drop_decl(state), do: %{drop_name(state, state.decl_bytes) | decl_bytes: 0, decl_name: nil}

  defp drop_property(state),
    do: %{drop_name(state, state.property_bytes) | property_bytes: 0, property_name: nil}

  # The field can have the same name from before.
  defp own_field(state, field, bytes) do
    held = Map.fetch!(state, field)
    budget = take!(Budget.charge(state.budget, bytes))
    Map.put(drop_name(%{state | budget: budget}, held), field, bytes)
  end

  defp drop_name(state, 0), do: state
  defp drop_name(state, bytes), do: %{state | budget: take!(Budget.refund(state.budget, bytes))}

  defp keep_property_name(%{rule: :property, property_name: name} = state) when is_binary(name) do
    {name, state} = keep_name(state, name)
    %{drop_property(state) | property_name: name}
  end

  defp keep_property_name(state), do: state

  # A longer name is no name that the scanner knows.
  @known_name 40

  defp fold(name) when byte_size(name) <= @known_name, do: String.downcase(name, :ascii)
  defp fold(name), do: name

  defp keep(state, words, value) do
    size = byte_size(value)
    words = words + Budget.binary_words(size)
    %{state | budget: take!(Budget.grow(state.budget, words, Budget.binary_bytes(size)))}
  end

  defp token_test(state, value, fun) do
    bytes = 1_024 + Budget.cost(:binary) + byte_size(value) * 4
    budget = take!(Budget.reserve(state.budget, bytes))
    result = fun.(value)
    {result, %{state | budget: take!(Budget.release(budget, bytes))}}
  end

  defp push_frame(state, build) do
    bytes = Budget.heap(@frame_words)
    budget = take!(Budget.reserve(state.budget, bytes))
    frame = build.()

    %{
      state
      | stack: [frame | state.stack],
        stack_bytes: state.stack_bytes + bytes,
        budget: budget
    }
  end

  defp pop_frame_budget(state) do
    bytes = Budget.heap(@frame_words)

    %{
      state
      | budget: take!(Budget.release(state.budget, bytes)),
        stack_bytes: state.stack_bytes - bytes
    }
  end

  defp reserve_stack_copy(state),
    do: %{state | budget: take!(Budget.reserve(state.budget, state.stack_bytes))}

  defp release_stack_copy(state),
    do: %{state | budget: take!(Budget.release(state.budget, state.stack_bytes))}

  defp take!({:ok, budget}), do: budget
  defp take!({:error, reason}), do: throw({:css_budget, reason})
end

defmodule Crawler.Analysis.Interpretation.Resources do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.Analysis.Core
  alias Crawler.Analysis.Interpretation.Emit
  alias Crawler.Analysis.Interpretation.Snapshot
  alias Crawler.Analysis.Limits
  alias Crawler.HTMLReferences
  alias Crawler.HTMLSpans
  alias Crawler.MediaType
  alias Crawler.Parser.CssParser.Facts
  alias Crawler.Parser.ScriptReferences
  alias Crawler.Parser.SourceMap
  alias Crawler.Parser.SpeculationRules
  alias Crawler.Parser.WebManifest

  def attribute(region, opts, state) do
    hold = Core.policy_scratch(region.metadata.tag)

    with {:ok, budget} <- Budget.reserve(state.budget, hold),
         {:ok, state} <- attribute_reserved(region, opts, %{state | budget: budget}),
         {:ok, budget} <- Budget.release(state.budget, hold),
         do: {:ok, %{state | budget: budget}}
  end

  def attribute_prepared(region, {attrs, allowed, choice}, opts, state) do
    name = region.metadata.name

    if name in allowed do
      emit_attribute_facts(region, region.metadata.tag, attrs, choice, name, opts, state)
    else
      {:ok, state}
    end
  end

  def javascript(region, goal, opts, state) do
    cond do
      opts[:javascript_goal] not in [nil, goal] and region.parent == nil ->
        {:error, :incompatible_script_goal}

      region.parent != nil and not HTMLReferences.enabled?(opts, "js") ->
        {:ok, state}

      true ->
        run_javascript(region, goal, opts, state)
    end
  end

  def css(region, opts, state) do
    hold = if region.metadata[:tag], do: Core.policy_scratch(region.metadata.tag), else: 0

    with {:ok, budget} <- Budget.reserve(state.budget, hold),
         {:ok, state} <- css_reserved(region, opts, %{state | budget: budget}),
         {:ok, budget} <- Budget.release(state.budget, hold),
         do: {:ok, %{state | budget: budget}}
  end

  def manifest(region, opts, state) do
    Emit.projection_result(
      WebManifest.reduce_located(
        region.facts,
        opts[:referrer_url] || opts[:url] || "",
        state.budget,
        state,
        fn reference, state, budget ->
          manifest_reference(region, reference, opts, state, budget)
        end,
        HTMLReferences.enabled?(opts, "images")
      )
    )
  end

  def rules(region, opts, state) do
    opts =
      if region.parent == nil,
        do: Map.put(opts, :fetch_kind, :speculation_rules),
        else: Map.delete(opts, :fetch_kind)

    Emit.projection_result(
      SpeculationRules.reduce_located(
        region.facts,
        opts,
        state.budget,
        state,
        &rule_reference(region, &1, opts, &2, &3)
      )
    )
  end

  def source_map(region, opts, state) do
    Emit.projection_result(
      SourceMap.reduce_located(region.facts, opts, state.budget, state, fn entry, state, budget ->
        context = Emit.child_context(opts, "link", "link", nil, entry.fetch_kind, :include)

        with {:ok, state} <-
               Emit.emit_occurrence(
                 region,
                 entry.json_span,
                 entry.raw,
                 entry.url,
                 context,
                 :json,
                 "href",
                 opts,
                 %{state | budget: budget}
               ),
             do: {:ok, state, state.budget}
      end)
    )
  end

  def instructions(%{kind: :xml} = region, opts, state) do
    if HTMLReferences.enabled?(opts, "css") do
      Enum.reduce_while(region.facts.instructions, {:ok, state}, fn instruction, {:ok, state} ->
        stylesheet_instruction(region, instruction, opts, state)
      end)
    else
      {:ok, state}
    end
  end

  def instructions(_region, _opts, state), do: {:ok, state}

  defp attribute_reserved(region, opts, state) do
    tag = region.metadata.tag
    attrs = HTMLSpans.policy_attributes(tag)
    name = region.metadata.name

    if name in HTMLReferences.tag_attributes(tag, attrs, opts) do
      choice =
        if tag.name == "link" and tag.namespace == :html,
          do: HTMLReferences.link_choice(attrs)

      emit_attribute_facts(region, tag, attrs, choice, name, opts, state)
    else
      {:ok, state}
    end
  end

  defp emit_attribute_facts(region, tag, attrs, choice, name, opts, state) do
    {role, reference_tag, fetch_kind} = reference_identity(tag, name, attrs, choice)
    goal = reference_goal(tag, name, attrs, role, fetch_kind)
    credentials = reference_credentials(tag, name, attrs, choice)

    context =
      attribute_context(
        opts,
        tag,
        attrs,
        choice,
        role,
        reference_tag,
        goal,
        fetch_kind,
        credentials
      )

    extras = %{integrity: integrity(tag, attrs, region.parent)}

    with {:ok, budget} <- decoded_value(region, state.budget) do
      region
      |> attribute_facts()
      |> Enum.reduce_while({:ok, %{state | budget: budget}}, fn fact, {:ok, state} ->
        attribute_fact(region, name, fact, context, extras, opts, state)
      end)
    end
  end

  defp attribute_context(
         opts,
         tag,
         attrs,
         choice,
         role,
         reference_tag,
         goal,
         fetch_kind,
         credentials
       ) do
    context = Emit.child_context(opts, role, reference_tag, goal, fetch_kind, credentials)

    context =
      if role == "a",
        do: Map.put(context, :page_open, page_open?(tag, choice)),
        else: Map.put(context, :page_open, false)

    context =
      if tag.name == "link" and HTMLReferences.worker_entry?(attrs),
        do: Map.put(context, :worker_base, :resolved),
        else: context

    if stylesheet?(tag, choice),
      do: Emit.carry(context, :style_group, opts[:style_group]),
      else: context
  end

  # The occurrences of the region have parts of its source, which is a new binary
  # when it has segments.
  defp decoded_value(%{metadata: %{attribute: %{segments: segments}}, source: source}, budget)
       when segments != nil do
    size = byte_size(source)
    Budget.grow(budget, Budget.binary_words(size), Budget.binary_bytes(size))
  end

  defp decoded_value(_region, budget), do: {:ok, budget}

  # The whole value of a plain attribute is its one fact.
  defp attribute_facts(%{facts: :value, source: source}), do: [{0, byte_size(source), source}]
  defp attribute_facts(%{facts: facts}), do: facts

  defp attribute_fact(region, name, {_at, _len, value} = fact, context, extras, opts, state) do
    if same_drawing?(region.metadata.tag, name, value),
      do: {:cont, {:ok, state}},
      else: attribute_reference(region, name, fact, context, extras, opts, state)
  end

  defp attribute_reference(region, name, {at, len, value}, context, extras, opts, state) do
    case Emit.resolved(value, opts, state.budget) do
      {:skip, budget} ->
        {:cont, {:ok, %{state | budget: budget}}}

      {:ok, url, budget} ->
        context =
          if context[:worker_base] == :resolved,
            do: Map.put(context, :worker_base, url),
            else: context

        span = if region.metadata.tag[:header?], do: nil, else: {at, len}

        Emit.reduce_result(
          Emit.emit_occurrence(
            region,
            span,
            value,
            url,
            context,
            :plain,
            name,
            opts,
            %{state | budget: budget},
            extras
          )
        )

      error ->
        {:halt, error}
    end
  end

  defp same_drawing?(%{namespace: :svg} = tag, name, value) do
    HTMLReferences.local_reference?(value) and
      (name == "style" or HTMLReferences.presentation_attribute?(name) or
         HTMLReferences.role(HTMLReferences.policy_name(tag), name, []) == "img")
  end

  defp same_drawing?(_tag, _name, _value), do: false

  defp reference_identity(%{namespace: :math}, name, _attrs, _choice)
       when name in ["href", "xlink:href"],
       do: {"a", "a", nil}

  defp reference_identity(%{name: "link", namespace: :html}, "href", _attrs, choice) do
    case choice do
      %{html_tag: role, reference_tag: tag, fetch_kind: kind} -> {role, tag, kind}
      :skip -> {"link", "link", nil}
    end
  end

  defp reference_identity(%{name: "script", namespace: :html}, "src", attrs, _choice) do
    if HTMLReferences.speculation_rules?(attrs),
      do: {"link", "link", :speculation_rules},
      else: {"script", "script", nil}
  end

  defp reference_identity(tag, name, attrs, _choice),
    do: {HTMLReferences.role(HTMLReferences.policy_name(tag), name, attrs), tag.name, nil}

  defp reference_credentials(%{name: "link", namespace: :html}, name, attrs, choice)
       when name in ["href", "imagesrcset"],
       do: HTMLReferences.link_credentials(choice, attrs)

  defp reference_credentials(tag, name, attrs, _choice),
    do: HTMLReferences.credentials(tag.name, name, attrs, tag.namespace)

  defp reference_goal(_tag, _name, _attrs, _role, kind) when kind != nil, do: nil

  defp reference_goal(%{name: "script"}, _name, attrs, _role, _kind),
    do: HTMLReferences.script_goal(attrs)

  defp reference_goal(%{name: "link"}, _name, attrs, "script", _kind),
    do: HTMLReferences.preload_goal(attrs)

  defp reference_goal(_tag, _name, _attrs, _role, _kind), do: nil

  defp page_open?(%{name: "link"}, %{page_open: false}), do: false
  defp page_open?(_tag, _choice), do: true

  defp stylesheet?(%{name: "link", namespace: :html}, %{channel: {:style, "css"}}), do: true
  defp stylesheet?(_tag, _choice), do: false

  defp integrity(tag, attrs, parent) do
    if HTMLReferences.integrity_resource?(tag.name, attrs) do
      for attr <- tag.attributes,
          attr.name == "integrity",
          Map.get(attr, :namespace_uri) == nil,
          do: {parent, attr.span}
    end
  end

  defp run_javascript(region, goal, opts, state) do
    hold = script_policy(region)

    with {:ok, budget} <- Budget.reserve(state.budget, hold),
         {:ok, state} <- enabled_javascript(region, goal, opts, %{state | budget: budget}),
         {:ok, budget} <- Budget.release(state.budget, hold),
         do: {:ok, %{state | budget: budget}}
  end

  # The policy of the element of an inline script is read again.
  defp script_policy(%{metadata: %{tag: tag}}), do: Core.policy_scratch(tag)
  defp script_policy(_region), do: 0

  defp enabled_javascript(region, goal, opts, state) do
    with {:ok, budget} <-
           Budget.charge(
             state.budget,
             Budget.cost(:context) +
               Budget.cost(
                 :map_entry,
                 length(region.facts.source_map_urls) + length(region.children)
               )
           ),
         opts <- Emit.source_map_options(script_options(region, goal, opts), region, state),
         {:ok, note, budget} <-
           SourceMap.javascript_result(region.source, opts, region.facts.scan, budget),
         opts <- Map.put(opts, :source_map_note, note),
         {:ok, state} <-
           Emit.projection_result(
             ScriptReferences.reduce(
               region.source,
               opts,
               region.facts.scan,
               budget,
               state,
               fn ref, state, budget ->
                 script_reference(region, ref, opts, state, budget)
               end
             )
           ),
         do: interpret_data_map(region, note, opts, state)
  end

  defp script_reference(region, ref, opts, state, budget) do
    if is_binary(ref.url) do
      span = if is_integer(ref[:at]), do: {ref.at, ref.len}

      with {:ok, state} <-
             Emit.emit_occurrence(
               region,
               span,
               ref.spec,
               ref.url,
               Emit.ref_context(ref),
               script_encoding(region, ref),
               "href",
               opts,
               %{state | budget: budget},
               %{metadata: note_metadata(ref)}
             ),
           do: {:ok, state, state.budget}
    else
      {:ok, state, budget}
    end
  end

  defp note_metadata(%{map_note: note}), do: %{map_note: note}
  defp note_metadata(_ref), do: %{}

  defp interpret_data_map(_region, nil, _opts, state), do: {:ok, state}

  defp interpret_data_map(_region, note, opts, state) do
    case Map.get(opts[:source_map_regions], note.url) do
      nil ->
        {:ok, state}

      id ->
        source_map(
          state.analysis.regions[id],
          opts |> Map.put(:url, note.base) |> Map.put(:referrer_url, note.base),
          state
        )
    end
  end

  defp script_options(%{parent: nil}, goal, opts), do: Map.put(opts, :javascript_goal, goal)

  defp script_options(region, goal, opts) do
    opts
    |> Map.put(:javascript_goal, goal)
    |> Map.put(:inline_source, true)
    |> Map.put(:link_html_tag, "script")
    |> Map.delete(:headers)
    |> Map.put(
      :credentials,
      HTMLReferences.script_credentials(HTMLSpans.policy_attributes(region.metadata.tag))
    )
  end

  defp script_encoding(_region, %{map_note: note}), do: {:source_map, :javascript, note}

  defp script_encoding(region, ref) do
    quote = if ref.at > 0, do: binary_part(region.source, ref.at - 1, 1), else: "\""
    {:javascript, quote}
  end

  defp css_reserved(region, opts, state) do
    if Snapshot.css_region_enabled?(region, opts),
      do: enabled_css(region, opts, state),
      else: {:ok, state}
  end

  defp enabled_css(region, opts, state) do
    own = region.facts.resources
    {count, words, bytes} = Facts.values(own)
    extra = List.wrap(get_in(opts, [:css_tokens, region.id]))

    with :ok <- Limits.check(count + length(extra), state.analysis.limits.max_facts, :css_tokens),
         {:ok, budget} <- Budget.grow(state.budget, words, bytes),
         {:ok, budget} <-
           Budget.charge(
             budget,
             Budget.cost(:map_entry, count + length(extra)) +
               Budget.cost(:list_cell, 3 * count + 2 * length(extra))
           ) do
      tokens =
        own
        |> Facts.stream(:token)
        |> Stream.concat(extra)
        |> Stream.uniq_by(&{&1.start, &1.length})

      result =
        Enum.reduce_while(tokens, {:ok, %{state | budget: budget}}, fn token, {:ok, state} ->
          css_token(region, token, opts, state)
        end)

      with {:ok, state} <- result,
           {:ok, state} <- css_extra_references(region, opts, state),
           do: css_source_map(region, opts, state)
    end
  end

  defp css_token(region, token, opts, state) do
    if is_map(token) and is_binary(token[:value]) and is_integer(token[:start]) and
         is_integer(token[:length]) do
      if HTMLReferences.local_reference?(token.value),
        do: {:cont, {:ok, state}},
        else: css_token_reference(region, token, opts, state)
    else
      {:halt, {:error, :invalid_css_token}}
    end
  end

  # A token of a property can name the picture that another sheet's base gives.
  defp css_token_reference(region, %{base: base} = token, opts, state) do
    metadata = %{css_base: if(Map.get(token, :conflict?, false), do: :conflict, else: :use)}
    opts = Map.put(opts, :referrer_url, base)
    token = Map.delete(token, :base)
    css_token_reference(region, token, opts, state, metadata)
  end

  defp css_token_reference(region, token, opts, state),
    do: css_token_reference(region, token, opts, state, %{})

  defp css_token_reference(region, token, opts, state, metadata) do
    case Emit.resolved(token.value, opts, state.budget) do
      {:skip, budget} ->
        {:cont, {:ok, %{state | budget: budget}}}

      {:ok, url, budget} ->
        kind = Map.get(token, :kind, :url)

        context =
          Emit.child_context(
            opts,
            "link",
            css_reference_tag(region),
            nil,
            nil,
            css_credentials(kind, opts)
          )
          |> Emit.carry(:css_revision, opts[:css_revision])
          |> Map.put(:page_open, false)

        context =
          if kind == :import,
            do: Emit.carry(context, :style_group, opts[:style_group]),
            else: context

        Emit.reduce_result(
          Emit.emit_occurrence(
            region,
            {token.start, token.length},
            token.value,
            url,
            context,
            {:css, Map.get(token, :quote, ""), Map.get(token, :closed?, true)},
            "href",
            opts,
            %{state | budget: budget},
            %{metadata: metadata}
          )
        )

      error ->
        {:halt, error}
    end
  end

  # Two tokens, or two bases, can name one picture. It is one reference.
  defp css_extra_references(region, opts, state) do
    references = get_in(opts, [:css_references, region.id]) || []
    seen = Budget.cost(:map_entry, length(references)) + Budget.cost(:context, length(references))

    with {:ok, budget} <- Budget.reserve(state.budget, seen),
         {:ok, {state, _seen}} <-
           Enum.reduce_while(
             references,
             {:ok, {%{state | budget: budget}, MapSet.new()}},
             &css_extra_reference(region, &1, opts, &2)
           ),
         {:ok, budget} <- Budget.release(state.budget, seen),
         do: {:ok, %{state | budget: budget}}
  end

  defp css_extra_reference(region, picture, opts, {:ok, {state, seen}}) do
    hold = byte_size(picture.token.value) + Budget.cost(:binary)

    with {:ok, budget} <- Budget.reserve(state.budget, hold),
         local? = HTMLReferences.local_reference?(picture.token.value),
         {:ok, budget} <- Budget.release(budget, hold) do
      state = %{state | budget: budget}

      if local?,
        do: {:cont, {:ok, {state, seen}}},
        else: css_picture_reference(region, picture, opts, state, seen)
    else
      error -> {:halt, error}
    end
  end

  defp css_picture_reference(region, picture, opts, state, seen) do
    current = Map.put(opts, :referrer_url, picture.base_url)

    case Emit.resolved(picture.token.value, current, state.budget) do
      {:skip, budget} ->
        {:cont, {:ok, {%{state | budget: budget}, seen}}}

      {:ok, url, budget} ->
        state = %{state | budget: budget}

        if MapSet.member?(seen, url),
          do: {:cont, {:ok, {state, seen}}},
          else: emit_picture(region, picture, url, current, state, seen)

      error ->
        {:halt, error}
    end
  end

  # A picture is one target, whichever sheet refers to it.
  defp emit_picture(region, picture, url, opts, state, seen) do
    context =
      Emit.child_context(opts, "link", css_reference_tag(region), nil, nil, :include)
      |> Emit.carry(:css_revision, opts[:css_revision])
      |> Map.put(:page_open, false)

    case Emit.emit_occurrence(
           region,
           nil,
           picture.token.value,
           url,
           context,
           :plain,
           "href",
           opts,
           state,
           %{metadata: %{css_picture: picture}}
         ) do
      {:ok, state} -> {:cont, {:ok, {state, MapSet.put(seen, url)}}}
      error -> {:halt, error}
    end
  end

  defp css_reference_tag(%{metadata: %{tag: tag}}), do: tag.name
  defp css_reference_tag(_region), do: "link"

  defp css_credentials(:font, _opts), do: :same_origin
  defp css_credentials(:import, opts), do: opts[:credentials] || :include
  defp css_credentials(_kind, _opts), do: :include

  defp css_source_map(%{metadata: %{name: _name}}, _opts, state), do: {:ok, state}

  defp css_source_map(region, opts, state) do
    opts =
      if region.parent != nil,
        do: opts |> Map.put(:inline_source, true) |> Map.delete(:headers),
        else: opts

    with {:ok, budget} <-
           Budget.charge(
             state.budget,
             Budget.cost(:context) +
               Budget.cost(
                 :map_entry,
                 length(region.facts.source_map_urls) + length(region.children)
               )
           ),
         opts <- Emit.source_map_options(opts, region, state),
         {:ok, note, budget} <- SourceMap.css_result(region.source, opts, region.facts, budget) do
      emit_css_source_map_note(region, note, opts, %{state | budget: budget})
    end
  end

  defp emit_css_source_map_note(_region, nil, _opts, state), do: {:ok, state}

  defp emit_css_source_map_note(region, note, opts, state) do
    with {:ok, ref, budget} <-
           SourceMap.annotation_ref_result(note, region.source, state.budget) do
      state = %{state | budget: budget}

      if is_binary(ref.url) do
        Emit.emit_occurrence(
          region,
          {ref.at, ref.len},
          ref.spec,
          ref.url,
          Emit.ref_context(ref),
          {:source_map, :css, note},
          "href",
          opts,
          state
        )
      else
        interpret_data_map(region, note, opts, state)
      end
    end
  end

  defp manifest_reference(region, {kind, raw, url, at, len}, opts, state, budget) do
    if kind == :page or HTMLReferences.enabled?(opts, "images") do
      role = if kind == :page, do: "a", else: "img"
      context = Emit.child_context(opts, role, role, nil, nil, :include)
      metadata = if kind == :page and region.parent == nil, do: %{depth_delta: -1}, else: %{}

      with {:ok, state} <-
             Emit.emit_occurrence(
               region,
               {at, len},
               raw,
               url,
               context,
               :json,
               "href",
               opts,
               %{state | budget: budget},
               %{metadata: metadata}
             ),
           do: {:ok, state, state.budget}
    else
      {:ok, state, budget}
    end
  end

  defp rule_reference(region, {raw, url, at, len, action}, opts, state, budget) do
    credentials = if action == :prefetch, do: :same_site, else: :include

    context =
      Map.put(
        Emit.child_context(opts, "a", "a", nil, nil, credentials),
        :page_open,
        action != :prefetch
      )

    metadata = if region.parent == nil, do: %{depth_delta: -1}, else: %{}

    with {:ok, state} <-
           Emit.emit_occurrence(
             region,
             {at, len},
             raw,
             url,
             context,
             :json,
             "href",
             opts,
             %{state | budget: budget},
             %{metadata: metadata}
           ),
         do: {:ok, state, state.budget}
  end

  defp stylesheet_instruction(region, instruction, opts, state) do
    attrs = Enum.map(instruction.attributes, &{&1.name, &1.decoded})
    href = Enum.find(instruction.attributes, &(&1.name == "href"))

    if href != nil and MediaType.css?(HTMLReferences.attribute(attrs, "type")) and
         not instruction.in_template? do
      emit_stylesheet_instruction(region, href, opts, state)
    else
      {:cont, {:ok, state}}
    end
  end

  defp emit_stylesheet_instruction(region, href, opts, state) do
    case Emit.resolved(href.decoded, opts, state.budget) do
      {:skip, budget} ->
        {:cont, {:ok, %{state | budget: budget}}}

      {:ok, url, budget} ->
        context =
          Emit.carry(
            Emit.child_context(opts, "link", "link", nil, nil, :include),
            :style_group,
            opts[:style_group]
          )

        Emit.reduce_result(
          Emit.emit_occurrence(
            region,
            href.value_span,
            href.decoded,
            url,
            context,
            :xml_attribute,
            "href",
            opts,
            %{state | budget: budget}
          )
        )

      error ->
        {:halt, error}
    end
  end
end

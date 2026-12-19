defmodule Crawler.Frontier.Sharing do
  @moduledoc false

  alias Crawler.Frontier.Copies
  alias Crawler.Job
  alias Crawler.Job.Identity
  alias Crawler.Store.Retained

  # A job's place in the representation that it shares.
  @sharer_bytes 16

  # The options of an interpretation that differ between the jobs of a run, beside its
  # depth, which each job has. The others are one context, which the run's jobs share.
  @own_context [
    :style_group,
    :css_revision,
    :document_url,
    :document_base,
    :worker_base,
    :referrer_url,
    :json_span
  ]

  # The records and index entries that the frontier and the scheduler keep for a
  # job, beside the terms that name it and its payload.
  @record_bytes 1_792
  @interpretation_bytes 40
  # The map of a job's own context, beside its entries.
  @own_bytes 40
  # The structs that hold a job's own request and redirect rule.
  @request_bytes 56
  @rule_bytes 88

  def sharer_bytes, do: @sharer_bytes

  def split_context(%Identity{interpretation: {logical, %{} = context}} = identity) do
    {own, common} = Map.split(context, @own_context)
    {depth, common} = Map.pop(common, :depth, :none)
    %{identity | interpretation: {logical, common, depth, own}}
  end

  def split_context(identity), do: identity

  # Relates a job that comes to the run to what the run's jobs have in common: the
  # request and the interpretation of its identity, which stay for as long as the
  # run knows the job, and its options and prepared request, which the job ends.
  # `metadata` and `payload` are what the job keeps itself, `context` and `copied`
  # what the run adds for it, and `active` what the run has that only it uses.
  def share(state, run, job, identity, payload) do
    {logical, logical_bytes, seen} = Copies.keep(job.logical_key, %{})
    request = {job.authority, identity.representation}

    {request_id, {authority, representation}, request_bytes, added, seen, requests} =
      Copies.place(run.requests, request, Copies.bytes(request), seen, &Copies.share/3)

    {requests, request_used} = Copies.join(requests, request_id)
    identity = share_context(run, %{identity | representation: representation})
    {context, context_used} = context_growth(state, run, identity)
    {interpretation, bytes, seen} = share_interpretation(identity.interpretation, seen)
    identity = %{identity | interpretation: interpretation}

    job = %{job | logical_key: logical, authority: authority}
    seen = show_request(representation, seen)
    {copy, job, own, copies} = share_payload(run.copies, job, payload, seen)
    {copies, copied} = Copies.join(copies, copy)

    run = %{
      run
      | requests: requests,
        contexts: hold_context(run.contexts, identity, context),
        context_bytes: run.context_bytes + context + added,
        copies: copies
    }

    %{
      job: job,
      identity: identity,
      run: run,
      request: request_id,
      copy: copy,
      metadata: @record_bytes + @sharer_bytes + logical_bytes + request_bytes + bytes,
      payload: own,
      context: context + added,
      active: context_used + request_used,
      copied: copied
    }
  end

  # A job ends, or comes again with another identity. Returns the bytes that no
  # other active job uses: those that the run keeps, and those that it drops.
  def leave(run, record) do
    {contexts, context} = leave_context(run.contexts, record)
    {requests, request} = Copies.leave(run.requests, record.request)
    {copies, copied} = Copies.leave(run.copies, record.copy)
    run = %{run | contexts: contexts, requests: requests, copies: Copies.drop_unused(copies)}
    {run, context + request, copied}
  end

  defp share_interpretation({logical, context, depth, own}, seen) do
    {logical, bytes, seen} = Copies.keep(logical, seen)
    {own, own_bytes, seen} = share_own(own, seen)
    bytes = @interpretation_bytes + bytes + Copies.bytes(depth) + own_bytes
    {{logical, context, depth, own}, bytes, seen}
  end

  defp share_interpretation(interpretation, seen),
    do: {interpretation, Copies.bytes(interpretation), seen}

  defp share_own(own, seen) when map_size(own) == 0, do: {%{}, 0, seen}

  defp share_own(own, seen) do
    {own, bytes, seen} =
      Enum.reduce(own, {%{}, 0, seen}, fn {key, value}, {own, bytes, seen} ->
        {value, size, seen} = Copies.keep(value, seen)
        {Map.put(own, key, value), bytes + size, seen}
      end)

    {own, bytes + @own_bytes + 2 * 8 * map_size(own), seen}
  end

  # The prepared request names the same request as the representation does.
  defp show_request({request, _proof}, seen), do: show_request(request, seen)
  defp show_request(%{} = request, seen), do: Map.put(seen, request, request)
  defp show_request(_representation, seen), do: seen

  # The copy has neither the request that the identity names, nor the options of
  # the redirect rule, which are almost those of the job.
  defp share_payload(copies, job, bytes, seen) do
    {bare, request} = split_request(job.prepared_request)
    {bare, rule} = split_rule(bare)

    {copy, {opts, bare}, own, _added, seen, copies} =
      Copies.place(copies, {job.opts, bare}, bytes, seen, &share_options/3)

    {bare, rule_bytes, seen} = join_rule(bare, rule, opts, seen)
    {prepared, request_bytes} = join_request(bare, request, seen)
    job = %{job | opts: opts, prepared_request: prepared}
    {copy, job, own + rule_bytes + request_bytes, copies}
  end

  defp share_options({opts, prepared}, {held_opts, held_prepared}, seen) do
    {opts, opts_bytes, seen} = Copies.share_options(opts, held_opts, seen)
    {prepared, prepared_bytes, seen} = Copies.share(prepared, held_prepared, seen)
    {{opts, prepared}, opts_bytes + prepared_bytes, seen}
  end

  defp split_request(%{equivalence: request} = prepared),
    do: {%{prepared | equivalence: nil}, request}

  defp split_request(prepared), do: {prepared, nil}

  defp join_request(%{equivalence: nil} = prepared, request, seen) do
    {request, bytes, _seen} = Copies.keep(request, seen)
    {%{prepared | equivalence: request}, @request_bytes + bytes}
  end

  defp join_request(prepared, _request, _seen), do: {prepared, 0}

  defp split_rule(%{context: %{allow_redirect: {module, %{} = rule}} = context} = prepared)
       when is_atom(module),
       do: {%{prepared | context: %{context | allow_redirect: nil}}, {module, rule}}

  defp split_rule(%{context: %{allow_redirect: %{} = rule} = context} = prepared),
    do: {%{prepared | context: %{context | allow_redirect: nil}}, rule}

  defp split_rule(prepared), do: {prepared, nil}

  defp join_rule(prepared, nil, _opts, seen), do: {prepared, 0, seen}

  defp join_rule(prepared, {module, rule}, opts, seen) when is_atom(module) do
    {rule, bytes, seen} = Copies.share_options(rule, Job.Options.all(opts), seen)
    rule = if is_struct(rule, Job.Options), do: %{rule | base: opts}, else: opts
    prepared = %{prepared | context: %{prepared.context | allow_redirect: {module, rule}}}
    {prepared, @rule_bytes + bytes, seen}
  end

  defp join_rule(prepared, rule, opts, seen) do
    {rule, bytes, seen} = Copies.share_options(rule, Job.Options.all(opts), seen)
    rule = if is_struct(rule, Job.Options), do: %{rule | base: opts}, else: opts
    prepared = %{prepared | context: %{prepared.context | allow_redirect: rule}}
    {prepared, @rule_bytes + bytes, seen}
  end

  # The jobs of a run that interpret their pages alike hold one context, which
  # the run pays. `contexts` has it, its bytes, and how many active jobs use it.
  defp share_context(run, %Identity{interpretation: {logical, context, depth, own}} = identity) do
    case run.contexts do
      %{^context => {held, _bytes, _jobs}} ->
        %{identity | interpretation: {logical, held, depth, own}}

      _ ->
        identity
    end
  end

  defp share_context(_run, identity), do: identity

  defp context_bytes(state, context) do
    limit = state.limits.max_frontier_bytes

    case Retained.bytes(context, limit) do
      {:ok, bytes} -> bytes
      {:error, _} -> limit + 1
    end
  end

  # What a job adds to what the run keeps, and to what its active jobs use.
  defp context_growth(state, run, %Identity{interpretation: {_logical, context, _depth, _own}}) do
    case run.contexts do
      %{^context => {_held, bytes, 0}} ->
        {0, bytes}

      %{^context => _used} ->
        {0, 0}

      _ ->
        bytes = context_bytes(state, context)
        {bytes, bytes}
    end
  end

  defp context_growth(_state, _run, _identity), do: {0, 0}

  defp hold_context(
         contexts,
         %Identity{interpretation: {_logical, context, _depth, _own}},
         bytes
       ),
       do: Map.update(contexts, context, {context, bytes, 1}, &put_elem(&1, 2, elem(&1, 2) + 1))

  defp hold_context(contexts, _identity, _bytes), do: contexts

  # Returns the bytes of the context if no other active job uses it.
  defp leave_context(contexts, %{identity_key: {_run, _rep, {_, context, _, _}, _kind}}) do
    {held, bytes, jobs} = Map.fetch!(contexts, context)
    contexts = Map.put(contexts, context, {held, bytes, jobs - 1})
    {contexts, if(jobs == 1, do: bytes, else: 0)}
  end

  defp leave_context(contexts, _record), do: {contexts, 0}
end

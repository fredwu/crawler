defmodule Crawler.Store.Server.Cookies do
  @moduledoc false

  # Cookie jars and proofs, and control-document transport accounting. Owns
  # `cookies`, `cookie_*`, and the control counters of scopes and executions.

  alias Crawler.Store.Authority
  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Resources
  alias Crawler.Store.Server.Shared
  alias Crawler.Store.State

  def handle({:cookie_outcome, scope, generation, queue}, _from, state, _lease) do
    if State.current?(state, scope, generation) and Shared.queue_available?(state, queue) and
         State.queue_active?(state, scope, queue) do
      {:reply, {:ok, Crawler.Store.CookieProof.outcome(state, scope)}, state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:cookie_snapshot, scope, url, generation, context, expected},
        {worker, _},
        state,
        lease
      ) do
    if cookie_read_authorized?(state, lease, scope, generation, context, worker) do
      apply_cookie_transition(state, fn state ->
        Crawler.Store.CookieProof.snapshot(state, scope, url, generation, context, expected)
      end)
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle(
        {:save_cookies_with_proof, scope, url, headers, generation, context, expected},
        {worker, _},
        state,
        lease
      ) do
    state = bind_cookie_write(state, scope, generation, context)

    cookie_write(state, lease, scope, url, headers, generation, context, expected, worker)
  end

  def handle(
        {:validate_cookie_proof, scope, generation, context, expected},
        {worker, _},
        state,
        lease
      ) do
    cookie_transition(state, lease, scope, generation, context, worker, fn state ->
      Crawler.Store.CookieProof.validate(state, scope, generation, context, expected)
    end)
  end

  def handle({:control_transport_started, context}, {worker, _}, state, _lease) do
    control_transition(state, context, worker, fn record, scope ->
      {:ok, %{record | control_active: record.control_active + 1}, scope}
    end)
  end

  def handle({:control_transport_finished, context}, {worker, _}, state, _lease) do
    control_transition(state, context, worker, fn record, scope ->
      {:ok, %{record | control_active: max(record.control_active - 1, 0)}, scope}
    end)
  end

  def handle({:control_document, opts}, {worker, _}, state, _lease) do
    control_transition(state, opts, worker, fn record, scope ->
      role = if opts[:robots_fetch], do: :robots, else: :sitemap
      id = {role, Crawler.URL.canonical(opts.url)}
      documents = Map.get(record, :control_documents, MapSet.new())

      cond do
        MapSet.member?(documents, id) ->
          {:ok, record, scope}

        scope.control_documents >= record.max_control_documents ->
          {{:error, {:limit, :max_control_documents}}, record, scope}

        true ->
          with {:ok, bytes} <- Crawler.Store.Retained.bytes(id, opts.max_analysis_bytes),
               {{:ok, _receipt}, resources, effects} <-
                 Resources.reserve(
                   ResourceManager.ledger(state),
                   record.arena,
                   opts.execution_lease,
                   :control,
                   bytes
                 ) do
            {:ok, Map.put(record, :control_documents, MapSet.put(documents, id)),
             %{scope | control_documents: scope.control_documents + 1}, {resources, effects}}
          else
            # A document that other work's credit blocks is not counted, and
            # its run records no limit; the client asks again.
            {{:error, _} = error, _, _} ->
              {ResourceManager.credit_reply(state, error, opts.execution_lease), record, scope}

            error ->
              {error, record, scope}
          end
      end
    end)
  end

  def handle({:control_bytes, opts, bytes}, {worker, _}, state, _lease)
      when is_integer(bytes) and bytes >= 0 do
    control_transition(state, opts, worker, fn record, scope ->
      previous = Map.get(record, :control_entity_bytes, 0)
      sequence = opts[:control_sequence]

      cond do
        is_integer(sequence) and sequence > 0 and sequence == record.control_sequence ->
          charge_control(record, scope, max(previous, bytes) - previous, opts)

        is_nil(sequence) and record.control_sequence == 0 ->
          charge_control(record, scope, max(previous, bytes) - previous, opts)

        true ->
          {{:error, :stale_control_entity}, record, scope}
      end
    end)
  end

  def handle({:control_bytes, _opts, _bytes}, _from, state, _lease),
    do: {:reply, {:error, :invalid_control_bytes}, state}

  def handle({:control_entity, _opts, sequence, _bytes}, _from, state, _lease)
      when not is_integer(sequence) or sequence <= 0,
      do: {:reply, {:error, :stale_control_entity}, state}

  def handle({:control_entity, opts, sequence, bytes}, {worker, _}, state, _lease)
      when is_integer(sequence) and sequence > 0 do
    control_transition(state, opts, worker, fn record, scope ->
      if sequence <= Map.get(record, :control_sequence, 0) do
        {:ok, record, scope}
      else
        charge_control_entity(record, scope, opts, sequence, bytes)
      end
    end)
  end

  def handle(
        {:save_cookies, scope, url, headers, generation, context},
        {worker, _},
        state,
        lease
      ) do
    state = bind_cookie_write(state, scope, generation, context)

    case cookie_write(state, lease, scope, url, headers, generation, context, :unbound, worker) do
      {:reply, {:ok, _}, state} -> {:reply, :ok, state}
      other -> other
    end
  end

  def handle({:cookie_header, scope, url, generation, context}, _from, state, lease) do
    {header, state} =
      if Shared.current_work?(state, lease, scope, generation, context[:queue]),
        do: State.cookie_header(state, scope, url, generation, context),
        else: {nil, state}

    {:reply, header, state}
  end

  defp bind_cookie_write(state, scope, nil, context) when not is_nil(scope) do
    if is_nil(context[:queue]) and is_nil(context[:execution_lease]) and
         not Map.has_key?(state.scopes, scope) do
      Authority.sync(State.ensure_scope(state, scope))
    else
      state
    end
  end

  defp bind_cookie_write(state, _scope, _generation, _context), do: state

  defp cookie_write(state, lease, scope, _url, [], generation, context, expected, worker) do
    cookie_transition(state, lease, scope, generation, context, worker, fn state ->
      Crawler.Store.CookieProof.validate(state, scope, generation, context, expected)
    end)
  end

  defp cookie_write(state, lease, scope, url, headers, generation, context, expected, worker) do
    cookie_transition(state, lease, scope, generation, context, worker, fn state ->
      write_cookies(state, lease, scope, url, headers, generation, context, expected)
    end)
  end

  defp cookie_arena(state, _scope, _generation, lease, %{arena: arena}, _scratch),
    do: {{:ok, arena, lease, false}, state}

  defp cookie_arena(state, scope, generation, _lease, nil, scratch) do
    opts =
      Crawler.Limits.defaults()
      |> Map.merge(%{scope: scope, generation: generation})
      |> then(&ResourceManager.options(state, &1))

    token = make_ref()

    {reply, state} =
      ResourceManager.transition(
        state,
        Resources.acquire(
          state.resources,
          {scope, generation},
          token,
          self(),
          scratch + 32_768,
          opts
        )
      )

    case reply do
      {:ok, arena} -> {{:ok, arena, token, true}, state}
      {:blocked, _} -> {{:error, {:limit, :max_retained_bytes}}, state}
      _ -> {{:error, :unfunded_cookie_write}, state}
    end
  end

  defp cookie_read_authorized?(state, lease, scope, generation, context, worker) do
    lease = context[:execution_lease] || lease

    case {lease, state.executions[lease]} do
      {nil, _} ->
        is_nil(generation) or State.current?(state, scope, generation)

      {lease, %{worker: ^worker, opts: %{scope: ^scope, generation: bound, queue: queue}}} ->
        (is_nil(generation) or generation === bound) and
          Authority.current?(scope, bound, queue, lease) and
          Authority.execution_current?(lease, worker)

      _ ->
        false
    end
  end

  defp cookie_transition(state, lease, scope, generation, context, worker, transition) do
    lease = context[:execution_lease] || lease
    inert? = is_nil(generation) and not Map.has_key?(state.scopes, scope)

    if (inert? or Shared.current_work?(state, lease, scope, generation, context[:queue])) and
         (is_nil(lease) or
            (Authority.current?(scope, generation, context[:queue], lease) and
               Authority.execution_current?(lease, worker))) do
      apply_cookie_transition(state, transition)
    else
      {:reply, {:error, :stale}, state}
    end
  end

  defp apply_cookie_transition(state, transition) do
    {reply, state} = transition.(state)
    {:reply, reply, state}
  end

  defp control_transition(state, opts, worker, transition) do
    lease = opts[:execution_lease]

    case state.executions[lease] do
      %{opts: %{scope: scope}} = record ->
        if Authority.execution_current?(lease, worker) and
             Authority.current?(scope, record.opts.generation, record.opts.queue, lease) and
             opts[:scope] === scope and opts[:generation] == record.opts.generation and
             opts[:queue] == record.opts.queue do
          apply_control_transition(state, scope, lease, record, transition)
        else
          {:reply, {:error, :stale}, state}
        end

      _ ->
        {:reply, {:error, :stale}, state}
    end
  end

  defp charge_control(record, scope, delta, opts) do
    cap = min(opts[:max_control_bytes] || record.max_control_bytes, record.max_control_bytes)

    if delta > cap - scope.control_bytes do
      {{:error, {:limit, :max_control_bytes}}, record, %{scope | control_bytes: cap}}
    else
      {:ok, Map.update!(record, :control_entity_bytes, &(&1 + delta)),
       %{scope | control_bytes: scope.control_bytes + delta}}
    end
  end

  def debit_terminal_control(state, lease) do
    case state.executions[lease] do
      %{
        control_active: active,
        control_terminal_debited?: false,
        opts: %{scope: scope, generation: generation}
      } = record
      when active > 0 ->
        case state.scopes[scope] do
          nil ->
            state

          run ->
            debit_current_control(state, scope, generation, lease, record, run, active)
        end

      _ ->
        state
    end
  end

  defp charge_control_entity(record, scope, opts, sequence, bytes) do
    bytes = if bytes == :unknown_failure, do: record.max_body, else: bytes

    if is_integer(bytes) and bytes >= 0 do
      {reply, record, scope} = charge_control(record, scope, bytes, opts)
      {reply, %{record | control_sequence: sequence, control_entity_bytes: bytes}, scope}
    else
      {{:error, :invalid_control_bytes}, record, scope}
    end
  end

  defp write_cookies(state, lease, scope, url, headers, generation, context, expected) do
    lease = context[:execution_lease] || lease
    execution = state.executions[lease]

    limits =
      Map.merge(Crawler.Cookies.limits(), Map.take(context, Map.keys(Crawler.Cookies.limits())))

    count =
      Enum.reduce_while(headers, 0, fn _, count ->
        if count >= limits.max_cookie_updates, do: {:halt, count}, else: {:cont, count + 1}
      end)

    previous = Crawler.Cookies.Jar.retained_cost(state.cookies[scope])
    scratch = previous + 8192 + count * (4096 + 8 * (limits.max_cookie_bytes + 1024))

    case cookie_arena(state, scope, generation, lease, execution, scratch) do
      {{:ok, arena, token, temporary?}, state} ->
        reserve_cookie_write(
          state,
          scope,
          url,
          headers,
          generation,
          context,
          expected,
          execution,
          scratch,
          arena,
          token,
          temporary?
        )

      {error, state} ->
        {cookie_shortfall(state, error, nil), state}
    end
  end

  # A response that set cookies is not requested again for the sake of credit.
  defp saved_cookies(state, lease) do
    execution = Map.put(state.executions[lease], :saved_cookies?, true)
    %{state | executions: Map.put(state.executions, lease, execution)}
  end

  # A cookie write that other work's credit blocks leaves the jar unchanged,
  # and the client sends it again. Every other failure to fund it is the limit.
  # A write without an execution has no arena of its own once it fails.
  defp cookie_shortfall(state, {:error, {:limit, :max_retained_bytes}} = error, nil),
    do: ResourceManager.unheld_credit_reply(state, error)

  defp cookie_shortfall(state, {:error, {:limit, :max_retained_bytes}} = error, lease),
    do: ResourceManager.credit_reply(state, error, lease)

  defp cookie_shortfall(_state, _error, _lease), do: {:error, {:limit, :max_retained_bytes}}

  defp reserve_cookie_write(
         state,
         scope,
         url,
         headers,
         generation,
         context,
         expected,
         execution,
         scratch,
         arena,
         token,
         temporary?
       ) do
    case ResourceManager.transition(
           state,
           Resources.reserve(ResourceManager.ledger(state), arena, token, :scratch, scratch)
         ) do
      {{:ok, receipt}, state} ->
        commit_cookie_write(
          state,
          scope,
          url,
          headers,
          generation,
          context,
          expected,
          execution,
          receipt,
          arena,
          token,
          temporary?
        )

      {error, state} ->
        state =
          if temporary?,
            do:
              elem(
                ResourceManager.transition(state, Resources.close(state.resources, arena)),
                1
              ),
            else: state

        {cookie_shortfall(state, error, if(temporary?, do: nil, else: token)), state}
    end
  end

  defp commit_cookie_write(
         state,
         scope,
         url,
         headers,
         generation,
         context,
         expected,
         execution,
         receipt,
         arena,
         token,
         temporary?
       ) do
    {reply, candidate} =
      Crawler.Store.CookieProof.save(
        state,
        scope,
        url,
        headers,
        generation,
        context,
        expected
      )

    {_, state} =
      ResourceManager.transition(
        state,
        Resources.release(
          state.resources,
          receipt,
          if(execution, do: execution.worker, else: self())
        )
      )

    delta = candidate.cookie_bytes - state.cookie_bytes

    {funded, state} =
      if delta > 0 do
        ResourceManager.transition(
          state,
          Resources.transfer_external(ResourceManager.ledger(state), arena, token, delta)
        )
      else
        {:ok, state}
      end

    state =
      if funded == :ok do
        %{
          state
          | scopes: candidate.scopes,
            queue_scopes: candidate.queue_scopes,
            authority_dirty: candidate.authority_dirty,
            cookies: candidate.cookies,
            cookie_outcomes: candidate.cookie_outcomes,
            cookie_bytes: candidate.cookie_bytes
        }
      else
        state
      end

    state = if funded == :ok and not temporary?, do: saved_cookies(state, token), else: state

    state =
      if funded == :ok do
        case Crawler.Store.CookieProof.outcome(state, scope) do
          %{status: :limited, limits: [key | _]} ->
            Shared.note_limit(state, scope, State.generation(state, scope), {:limit, key})

          _ ->
            state
        end
      else
        state
      end

    state =
      if temporary?,
        do:
          elem(
            ResourceManager.transition(state, Resources.close(state.resources, arena)),
            1
          ),
        else: state

    {if(funded == :ok,
       do: reply,
       else: cookie_shortfall(state, funded, if(temporary?, do: nil, else: token))
     ), state}
  end

  defp apply_control_transition(state, scope, lease, record, transition) do
    {reply, record, run, resources} =
      case transition.(record, Map.fetch!(state.scopes, scope)) do
        {reply, record, run} -> {reply, record, run, nil}
        {reply, record, run, resources} -> {reply, record, run, resources}
      end

    run =
      case reply do
        {:error, {:limit, _} = reason} ->
          %{run | reported_limit: run.reported_limit || reason}

        _ ->
          run
      end

    state = %{
      State.put_scope(state, scope, run)
      | executions: Map.put(state.executions, lease, record)
    }

    state =
      case resources do
        nil ->
          state

        {ledger, effects} ->
          elem(ResourceManager.transition(state, {:ok, ledger, effects}), 1)
      end

    {:reply, reply, state}
  end

  defp debit_current_control(state, scope, generation, lease, record, run, active) do
    if State.generation(state, scope) == generation do
      bytes = min(record.max_control_bytes, run.control_bytes + active * record.max_body)

      %{
        State.put_scope(state, scope, %{run | control_bytes: bytes})
        | executions:
            Map.put(state.executions, lease, %{record | control_terminal_debited?: true})
      }
    else
      state
    end
  end
end

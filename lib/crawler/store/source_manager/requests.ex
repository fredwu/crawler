defmodule Crawler.Store.SourceManager.Requests do
  @moduledoc false

  alias Crawler.Store.ResourceManager
  alias Crawler.Store.Retained
  alias Crawler.Store.SourceManager.Core
  alias Crawler.Store.SourceManager.Transitions
  alias Crawler.Store.SourceManager.Validation

  def request(state, opts, command, worker) do
    with {:ok, ref} <- Validation.input_receipt(command),
         {:ok, grant} <- Validation.incoming_grant(state, opts, worker, ref) do
      {reply, state} = funded_request(state, opts, command, grant)
      state = Core.defer_release(state, ref)
      waits? = match?({:waiting, _attempt}, reply)
      {reply, if(waits?, do: ResourceManager.blocked(state, worker, true), else: state)}
    else
      error -> {error, state}
    end
  end

  def acquire_decoded(state, opts, attempt) do
    case Transitions.source(state, opts) do
      {:ok, source} ->
        acquire_decoded_source(state, opts, source, attempt)

      :private ->
        {{:decode, nil}, state}

      error ->
        {error, state}
    end
  end

  def publish_decoded(state, opts, token, capsule) do
    with {:ok, id} <- Validation.decoded_token(opts, token),
         {:ok, _source} <- Transitions.source(state, opts),
         :ok <- Validation.validate_capsule(capsule, opts.analysis_limits),
         :ok <- Validation.publication_grants(state, opts, capsule) do
      Transitions.command(state, id, :decoded, {:publish, token, capsule}, opts)
    else
      error -> {error, state}
    end
  end

  def acquire(state, opts, key, attempt) do
    case Transitions.source(state, opts) do
      {:ok, source} ->
        acquire_source(state, opts, source, key, attempt)

      :private ->
        {{:compute, nil}, state}

      error ->
        {error, state}
    end
  end

  def publish(state, opts, token, entry) do
    with {:ok, id} <- Validation.publication_token(opts, token),
         {:ok, _source} <- Transitions.source(state, opts),
         :ok <- Validation.decoded_entry(entry),
         :ok <- Validation.publication_grants(state, opts, entry) do
      case Transitions.command(state, id, {:publish, token, entry}, opts) do
        {:published, state} -> {:ok, state}
        {error, state} -> {error, state}
      end
    else
      error -> {error, state}
    end
  end

  defp funded_request(state, opts, command, grant) do
    workspace_needed =
      max(Validation.request_workspace(command) - state.source_cache_workspace, 0)

    with :ok <- Validation.context_limits(state, opts),
         {:ok, workspace, state} <- Core.reserve_workspace(state, opts, workspace_needed) do
      {reply, state} = consume_request(state, opts, command, grant)
      {reply, Core.defer_workspace(state, workspace)}
    else
      {{:error, _} = error, state} -> {error, state}
      error -> {error, state}
    end
  end

  defp consume_request(state, opts, command, grant) do
    payload = {:source_cache, opts, command}

    with :ok <- Validation.preflight_context(opts, command),
         {:ok, _bytes} <- Retained.bytes(payload, grant.actual),
         {:ok, _copy} <- Retained.copy_bytes(payload, grant.copy_bytes) do
      case command do
        {:acquire, key, attempt, _} -> acquire(state, opts, key, attempt)
        {:publish, token, entry} -> publish(state, opts, token, entry)
        {:acquire_decoded, attempt, _} -> acquire_decoded(state, opts, attempt)
        {:publish_decoded, token, capsule} -> publish_decoded(state, opts, token, capsule)
      end
    else
      error -> {error, state}
    end
  end

  defp acquire_decoded_source(state, opts, source, attempt) do
    with {:ok, id, state} <- Transitions.ensure(state, opts, source),
         {:ok, state} <- Transitions.ensure_decoded(state, id, opts) do
      command =
        {:acquire, Core.decode_context(opts), opts.target_handle, opts.execution_lease, attempt}

      case Transitions.command(state, id, :decoded, command, opts) do
        {{:decoded, capsule}, state} -> import_decoded(state, opts, capsule)
        other -> other
      end
    else
      {{:error, _} = error, failed} -> {error, failed}
      error -> {error, state}
    end
  end

  defp acquire_source(state, opts, source, key, attempt) do
    command = {:acquire, key, opts.target_handle, opts.execution_lease, attempt}

    with {:ok, id, state} <- Transitions.ensure(state, opts, source),
         {result, state} <- Transitions.command(state, id, command, opts) do
      case result do
        {:candidate, entry} -> import_entry(state, opts, entry)
        other -> {other, state}
      end
    else
      {:error, reason} -> {{:error, reason}, state}
      {{:error, reason}, failed} -> {{:error, reason}, failed}
    end
  end

  defp import_decoded(state, opts, capsule) do
    credit = %{
      retained: [],
      backing: [make_ref()],
      unavailable: capsule.decoder_seed.retained,
      root_ownership: :borrowed
    }

    root =
      capsule
      |> Map.drop([:copy_receipt, :retained_receipts, :backing_receipts])
      |> Map.put(:original_root_ownership, capsule.root_ownership)
      |> Map.put(:root_ownership, :borrowed)
      |> Map.put(:credit, credit)

    %{arena: arena} = state.executions[opts.execution_lease]

    with true <-
           capsule.limits === opts.analysis_limits || {:error, {:limit, :historical_analysis}},
         :ok <-
           Validation.validate_decoder(
             capsule.body,
             %{budget: capsule.decoder_seed, unavailable: capsule.unavailable},
             capsule.root_ownership,
             capsule.limits
           ),
         {:ok, bytes} <- Retained.bytes({:decoded, root}, opts.max_retained_bytes),
         {:ok, copy} <- Retained.copy_bytes({:decoded, root}, opts.max_retained_bytes),
         {{:ok, receipt}, resources, effects} <-
           Core.independent(
             ResourceManager.ledger(state),
             arena,
             opts.execution_lease,
             :response,
             max(bytes, copy),
             copy
           ) do
      {_, state} = ResourceManager.transition(state, {:ok, resources, effects})
      {{:decoded, %{root | credit: %{credit | backing: [receipt]}}}, state}
    else
      # A cached copy that current credit cannot pay is imported again once
      # other work releases credit; the read leaves the cache unchanged.
      {{:error, reason}, _virtual, _effects} ->
        {ResourceManager.credit_reply(state, {:error, reason}, opts.execution_lease), state}

      error ->
        {error, state}
    end
  end

  defp import_entry(state, opts, entry) do
    analysis = entry.analysis
    root = analysis.regions[analysis.root].source
    arena = state.executions[opts.execution_lease].arena
    lease = opts.execution_lease

    with {:ok, copied} <- Retained.copy_bytes(entry, opts.max_retained_bytes),
         {:ok, copy} <- Retained.copy_bytes(root, opts.max_retained_bytes),
         root_bytes = :binary.referenced_byte_size(root) + 64,
         {{:ok, retained}, resources, first} <-
           Core.independent(
             ResourceManager.ledger(state),
             arena,
             lease,
             :analysis,
             copied + analysis.allocation.retained + 4096,
             nil
           ),
         {{:ok, backing}, resources, second} <-
           Core.independent(resources, arena, lease, :response, max(root_bytes, copy), copy) do
      {_, state} = ResourceManager.transition(state, {:ok, resources, first ++ second})

      {{:cached, analysis,
        %{
          retained: [retained],
          backing: [backing],
          unavailable: analysis.allocation.seed.retained,
          root_ownership: :borrowed
        }}, state}
    else
      # A cached copy that current credit cannot pay is imported again once
      # other work releases credit; the read leaves the cache unchanged.
      {{:error, reason}, _virtual, _effects} ->
        {ResourceManager.credit_reply(state, {:error, reason}, opts.execution_lease), state}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end
end

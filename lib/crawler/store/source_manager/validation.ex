defmodule Crawler.Store.SourceManager.Validation do
  @moduledoc false

  alias Crawler.Job
  alias Crawler.Store.DecodedSource
  alias Crawler.Store.Resources
  alias Crawler.Store.SourceManager.Core

  def context_limits(state, opts) do
    claim = opts[:scheduler_claim]

    with %{job: id} <- state.scheduler.claims[claim],
         %{job: job} <- state.scheduler.frontier.jobs[id] do
      owned = Job.options(job)
      limits = opts[:analysis_limits]
      expected = Map.new(Crawler.Limits.analysis(owned))

      valid =
        is_map(limits) and map_size(limits) == 11 and
          Crawler.Analysis.Limits.new(limits) === {:ok, limits} and
          Enum.all?(expected, fn {key, ceiling} -> limits[key] <= ceiling end) and
          limits[:max_bytes] === opts[:max_body] and
          limits[:max_total_bytes] === opts[:max_analysis_bytes] and
          Enum.all?(
            [:max_interpretations, :max_pending, :max_frontier_bytes, :max_retained_bytes],
            fn key -> is_integer(opts[key]) and opts[key] >= 0 and opts[key] <= owned[key] end
          )

      if valid, do: :ok, else: {:error, :invalid_limits}
    else
      _ -> {:error, :stale}
    end
  end

  def input_receipt({:acquire, _, attempt, ref})
      when is_reference(attempt) and is_reference(ref),
      do: {:ok, ref}

  def input_receipt({:publish, _, %{copy_receipt: ref}}) when is_reference(ref),
    do: {:ok, ref}

  def input_receipt({:acquire_decoded, attempt, ref})
      when is_reference(attempt) and is_reference(ref),
      do: {:ok, ref}

  def input_receipt({:publish_decoded, _, %{copy_receipt: ref}}) when is_reference(ref),
    do: {:ok, ref}

  def input_receipt(_), do: {:error, :invalid_source_command}

  def request_workspace({kind, _, _}) when kind in [:acquire_decoded, :publish_decoded],
    do: DecodedSource.context_workspace()

  def request_workspace(_), do: 98_304

  def incoming_grant(state, opts, worker, ref) do
    lease = opts[:execution_lease]

    with %{arena: arena, worker: ^worker} <- state.executions[lease],
         %{kind: :response, actual: actual, copy_bytes: copy, holders: holders} = record
         when is_integer(actual) and is_integer(copy) <- Resources.receipt(state.resources, ref),
         %{status: :pending, lease: ^lease, arena: ^arena, origin: ^worker} <- holders[self()],
         true <- Resources.current?(state.resources, ref, lease, worker) do
      {:ok, record}
    else
      _ -> {:error, :stale_resource}
    end
  end

  def preflight_context(opts, {:publish_decoded, token, capsule}) do
    with {:ok, _} <- decoded_token(opts, token),
         :ok <- validate_capsule(capsule, opts.analysis_limits),
         do: preflight_context(opts, {:acquire_decoded, nil, nil})
  end

  def preflight_context(opts, {:acquire_decoded, _, _}) do
    case DecodedSource.context_bytes(
           Core.decode_context(opts),
           Crawler.Limits.decoded_context(opts),
           %{
             retained_bytes: 0,
             workspace_bytes: DecodedSource.context_workspace()
           }
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  def preflight_context(_opts, _command), do: :ok

  def validate_capsule(
        %{
          body: body,
          decoder_seed: seed,
          unavailable: unavailable,
          root_ownership: ownership,
          limits: limits,
          source_revision: revision,
          decode_context: _,
          retained_receipts: retained,
          backing_receipts: backing,
          copy_receipt: copy
        } = capsule,
        limits
      )
      when map_size(capsule) == 10 and is_reference(revision) and is_reference(copy) do
    with true <-
           (receipt_list?(retained, 4) and receipt_list?(backing, 4)) ||
             {:error, :invalid_capsule},
         do: validate_decoder(body, %{budget: seed, unavailable: unavailable}, ownership, limits)
  end

  def validate_capsule(_, _), do: {:error, :invalid_capsule}

  def decoded_token(
        %{source_revision: revision, target_handle: target, execution_lease: lease},
        {revision, target, lease, attempt}
      )
      when is_reference(revision) and is_reference(target) and is_reference(lease) and
             is_reference(attempt),
      do: {:ok, revision}

  def decoded_token(_, _), do: {:error, :stale_token}

  def validate_decoder(
        body,
        %{budget: %Crawler.Analysis.Budget{} = seed, unavailable: unavailable} = checkpoint,
        ownership,
        limits
      )
      when is_binary(body) and is_map(limits) and map_size(limits) == 11 and
             map_size(checkpoint) == 2 and is_integer(unavailable) and unavailable >= 0 and
             ownership in [:borrowed, :retained] do
    with {:ok, ^limits} <- Crawler.Analysis.Limits.new(limits),
         true <- valid_seed?(seed, unavailable, limits) || {:error, :invalid_decoder_seed},
         true <- byte_size(body) <= limits.max_bytes || {:error, {:limit, :max_body}},
         true <-
           ownership == :borrowed or
             seed.retained - unavailable >= :binary.referenced_byte_size(body) + 64 ||
             {:error, :invalid_decoder_seed},
         do: :ok
  end

  def validate_decoder(_, _, _, _), do: {:error, :invalid_decoder_seed}

  def publication_token(
        %{source_revision: revision, target_handle: target, execution_lease: lease},
        {revision, slot, target, lease, attempt}
      )
      when is_reference(revision) and is_reference(slot) and is_reference(target) and
             is_reference(lease) and is_reference(attempt),
      do: {:ok, revision}

  def publication_token(_, _), do: {:error, :stale_token}

  def decoded_entry(%{
        analysis: %Crawler.Analysis{
          root: root,
          regions: regions,
          source_options: source_options,
          allocation: %{seed: %Crawler.Analysis.Budget{scratch: 0}}
        }
      })
      when is_map(regions) and is_map(source_options) do
    if match?(%{source: body} when is_binary(body), regions[root]),
      do: :ok,
      else: {:error, :invalid_entry}
  end

  def decoded_entry(_), do: {:error, :invalid_entry}

  def publication_grants(state, opts, %{
        retained_receipts: retained,
        backing_receipts: backing,
        copy_receipt: copy
      })
      when is_reference(copy) do
    with true <- receipt_list?(retained, 4) and receipt_list?(backing, 4),
         %{arena: arena, worker: worker} <- state.executions[opts.execution_lease] do
      refs = [copy | retained ++ backing]

      if Enum.all?(refs, &publication_grant?(state, &1, opts.execution_lease, arena, worker)),
        do: :ok,
        else: {:error, :stale_resource}
    else
      false -> {:error, :invalid_entry}
      _ -> {:error, :stale}
    end
  end

  def publication_grants(_state, _opts, _entry), do: {:error, :invalid_entry}

  defp valid_seed?(seed, unavailable, limits) do
    expected = Crawler.Analysis.Budget.new(limits)

    map_size(seed) == 7 and seed.limit === expected.limit and seed.caps === expected.caps and
      seed.scratch === 0 and
      is_integer(seed.retained) and seed.retained >= unavailable and
      is_integer(seed.peak) and seed.peak >= seed.retained and seed.peak <= seed.limit and
      is_map(seed.counts) and map_size(seed.counts) == 4 and
      Enum.all?(expected.caps, fn {key, cap} ->
        is_integer(seed.counts[key]) and seed.counts[key] >= 0 and seed.counts[key] <= cap
      end)
  end

  defp receipt_list?([], _left), do: true

  defp receipt_list?([ref | rest], left) when is_reference(ref) and left > 0,
    do: receipt_list?(rest, left - 1)

  defp receipt_list?(_, _left), do: false

  defp publication_grant?(state, ref, lease, arena, worker) do
    case Resources.receipt(state.resources, ref) do
      %{actual: actual, holders: holders} when is_integer(actual) ->
        match?(%{lease: ^lease, arena: ^arena}, holders[self()]) and
          Resources.current?(state.resources, ref, lease, worker) and
          Resources.current?(state.resources, ref, lease, self())

      _ ->
        false
    end
  end
end

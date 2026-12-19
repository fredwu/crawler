defmodule Crawler.Export.Filesystem.Gate do
  @moduledoc false

  alias Crawler.Export.Filesystem.Policy
  alias Crawler.Export.Filesystem.Registry

  @prepared_tag :crawler_filesystem_prepared
  @sealed 1
  @committing 2
  @promoted 3
  @cancelled 4
  @failed 5

  def new, do: :atomics.new(1, [])
  def seal(gate), do: :atomics.put(gate, 1, @sealed)
  def mark_failed(gate), do: :atomics.put(gate, 1, @failed)
  def terminal?(gate), do: :atomics.get(gate, 1) in [@promoted, @cancelled, @failed]

  def close(gate) do
    case :atomics.get(gate, 1) do
      @committing -> {:error, :promotion_in_progress}
      phase when phase in [@promoted, @failed, @cancelled] -> :ok
      phase -> try_cancel(gate, phase)
    end
  end

  defp try_cancel(gate, phase) do
    case :atomics.compare_exchange(gate, 1, phase, @cancelled) do
      :ok -> :ok
      _ -> close(gate)
    end
  end

  def prepared?({@prepared_tag, operation}), do: is_function(operation, 1)
  def prepared?(_term), do: false

  def prepared_for?({@prepared_tag, operation}, recovery_receipt)
      when is_function(operation, 1) do
    operation.({:identity, recovery_receipt}) === true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def prepared_for?(_, _), do: false

  def promote({@prepared_tag, operation}) when is_function(operation, 1),
    do: operation.(:promote)

  def cancel({@prepared_tag, operation}) when is_function(operation, 1),
    do: operation.(:cancel)

  def prepared(state, {source, source_id, target, target_id, extra_boundaries}) do
    selected_owner = state.owner
    gate = state.gate
    receipt = state.receipt

    boundaries =
      [
        {receipt.root, receipt.root_id},
        {Registry.registry_path(receipt.root), receipt.registry_id},
        {receipt.claim, receipt.claim_id},
        {receipt.stage, receipt.stage_id}
      ] ++ extra_boundaries

    {@prepared_tag,
     fn operation ->
       if self() == selected_owner do
         prepared_operation(
           operation,
           gate,
           receipt,
           boundaries,
           source,
           source_id,
           target,
           target_id
         )
       else
         {:error, :not_owner}
       end
     end}
  end

  defp prepared_operation({:identity, recovery_receipt}, gate, receipt, _, _, _, _, _),
    do: recovery_receipt === receipt and :atomics.get(gate, 1) == @sealed

  defp prepared_operation(:promote, gate, _, boundaries, source, source_id, target, target_id),
    do: local_promote(gate, boundaries, source, source_id, target, target_id)

  defp prepared_operation(:cancel, gate, _, _, _, _, _, _), do: cancel_prepared(gate)

  defp cancel_prepared(gate) do
    case :atomics.compare_exchange(gate, 1, @sealed, @cancelled) do
      :ok -> :ok
      _ -> {:error, :closed}
    end
  end

  defp local_promote(gate, boundaries, source, source_id, target, target_id) do
    case :atomics.compare_exchange(gate, 1, @sealed, @committing) do
      :ok ->
        result =
          with :ok <- raw_boundaries(boundaries),
               :ok <- Policy.raw_matches(source, source_id),
               :ok <- Policy.target_matches(target, target_id) do
            :prim_file.rename(source, target)
          end

        :atomics.put(gate, 1, if(result == :ok, do: @promoted, else: @failed))
        result

      _ ->
        {:error, :closed}
    end
  end

  defp raw_boundaries(boundaries) do
    Enum.reduce_while(boundaries, :ok, fn {path, id}, :ok ->
      case Policy.raw_matches(path, id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end

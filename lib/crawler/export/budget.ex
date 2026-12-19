defmodule Crawler.Export.Budget do
  @moduledoc false

  alias Crawler.Analysis.Budget
  alias Crawler.MediaType

  @utf8_bom <<0xEF, 0xBB, 0xBF>>

  @doc false
  def needs_utf8_bom?(bytes, content_type) when is_binary(bytes) do
    MediaType.html?(content_type) and not MediaType.xhtml?(content_type) and
      not String.starts_with?(bytes, @utf8_bom)
  end

  @doc false
  def output_size(bytes, content_type) when is_binary(bytes) do
    byte_size(bytes) +
      if(needs_utf8_bom?(bytes, content_type), do: byte_size(@utf8_bom), else: 0)
  end

  @doc false
  def apply_utf8_bom(bytes, content_type, nil) when is_binary(bytes) do
    if needs_utf8_bom?(bytes, content_type),
      do: {:ok, @utf8_bom <> bytes, nil},
      else: {:ok, bytes, nil}
  end

  def apply_utf8_bom(bytes, content_type, %Budget{} = budget) when is_binary(bytes) do
    if needs_utf8_bom?(bytes, content_type) do
      charge = byte_size(bytes) + byte_size(@utf8_bom) + Budget.cost(:binary)

      with {:ok, budget} <- Budget.charge(budget, charge),
           do: {:ok, @utf8_bom <> bytes, budget}
    else
      {:ok, bytes, budget}
    end
  end
end

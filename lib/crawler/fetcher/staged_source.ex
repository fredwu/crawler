defmodule Crawler.Fetcher.StagedSource do
  @moduledoc false
  # Reads a response that the Store gave up from the stage of the run's archive.
  #
  # An archive has one version of a response. A job that interprets a response
  # again therefore reads the staged bytes, whose size and digest the plan pins,
  # and goes on with the revision that the archive has. The execution owns what it
  # reads, as it owns a response that nothing else can reuse.

  alias Crawler.Export.Client
  alias Crawler.Export.StagedIO
  alias Crawler.Store
  alias Crawler.Store.Retained

  # The response structure beyond its body bytes.
  @overhead 16_384

  def read(opts, %{plan: plan, head: head, epoch: epoch}) do
    store = Process.whereis(Store)

    with {:ok, receipt} <-
           Store.reserve_resource(opts, :response, plan.bytes + @overhead, store) do
      with {:ok, body} <- body(opts, plan, epoch),
           response = response(head, body, plan, receipt),
           {:ok, bytes} <- Retained.bytes(response, opts.max_retained_bytes),
           {:ok, copy} <- Retained.bytes(%{response | body: nil}, opts.max_retained_bytes),
           :ok <- Store.extend_resource(opts, receipt, bytes),
           :ok <-
             Store.commit_response_resource(receipt, bytes, copy + min(byte_size(body), 64)) do
        {:ok, response}
      else
        error ->
          Store.release_resources(opts, [{receipt, store}, receipt])
          error
      end
    end
  end

  defp body(opts, plan, epoch) do
    ops = [
      {:reserve, :scratch, plan.bytes + 1, self()},
      {:funding, %{retained: [], backing: [], overlap: {:op, 0}, unavailable: 0}}
    ]

    with {:ok, [workspace, funding]} <- Store.resources(opts, ops) do
      result =
        with {:ok, %{receipt: stage}} <- Client.filesystem(opts, epoch),
             {:ok, bytes} <- StagedIO.read(plan, stage, funding),
             do: {:ok, own(bytes)}

      Store.release_resources(opts, [workspace])
      result
    end
  end

  # A part of a larger binary keeps all of it.
  defp own(bytes) do
    if :binary.referenced_byte_size(bytes) == byte_size(bytes),
      do: bytes,
      else: :binary.copy(bytes)
  end

  # A text of another charset is staged as UTF-8, and is not decoded again.
  defp response(head, body, plan, receipt) do
    response = %{:erlang.binary_to_term(head, [:safe]) | body: body}
    witness = Req.Response.get_private(response, :crawler_source_witness)

    response
    |> Req.Response.put_private(:crawler_response_receipt, receipt)
    |> Req.Response.put_private(:crawler_source_decoded, witness.digest != plan.digest)
  end
end

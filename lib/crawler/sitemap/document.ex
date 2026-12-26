defmodule Crawler.Sitemap.Document do
  @moduledoc false

  # The one reader of sitemaps and feeds. It accepts markup that is not well formed, so
  # only a document whose root is a sitemap or a feed goes to it. `parse/3` is for the
  # documents that robots.txt names, and `read/5` for those that are pages.
  #
  # Limits must already be normalized by the public options boundary.

  alias Crawler.Analysis.Budget
  alias Crawler.Charset
  alias Crawler.Sitemap.Document.References
  alias Crawler.Sitemap.Document.Scanner
  alias Crawler.Sitemap.Document.State
  alias Crawler.Sitemap.Document.Text

  @doc """
  What the first element of decoded text says that it is: a kind of sitemap or feed,
  `:xml` for other markup, or `:text`.
  """
  def kind(text) do
    if String.starts_with?(String.trim_leading(text), "<"),
      do: State.catalog(Scanner.root(text) || ""),
      else: :text
  end

  @doc """
  Reads a page of a `kind` that is a sitemap or a feed, in one scan. Returns its
  entries, and the facts that an archive needs.
  """
  def read(text, kind, document_url, opts, budget) do
    limits = State.document_limits(opts)
    deadline = opts[:deadline] || opts[:crawler_deadline]

    guarded(fn ->
      state =
        kind
        |> State.initial(limits, document_url, deadline, budget, References.new())
        |> then(&Scanner.scan(text, &1))

      {document, budget} = State.document(state)
      {:ok, Map.put(References.facts(state), :document, document), budget}
    end)
  end

  @doc "Reads a document that robots.txt names, which can also be a list of addresses."
  def parse(body, document_url, opts) do
    limits = State.document_limits(opts)
    deadline = opts[:deadline]

    result =
      guarded(fn ->
        State.check_deadline!(deadline)
        State.bound!(byte_size(body), limits.max_body, :max_body)
        {text, seed} = decode(body, limits, deadline)
        state = State.initial(kind(text), limits, document_url, deadline, seed)
        {document, budget} = text |> scan(state) |> State.document()
        State.check_deadline!(deadline)

        # The decoded text ends here.
        {:ok, Map.put(document, :analysis_bytes, budget.retained - seed.retained)}
      end)

    with {:error, {:limit, :analysis_bytes}} <- result,
         do: {:error, {:limit, :max_analysis_bytes}}
  end

  @doc "The entries of a document in its order, each with its own copy of its address."
  def entries(document), do: Stream.unfold(document.entries, &State.next_entry/1)

  defp scan(text, %{kind: :text} = state), do: Text.scan(text, state)
  defp scan(_text, %{kind: :xml} = state), do: State.finish(state)
  defp scan(text, state), do: Scanner.scan(text, state)

  defp decode(body, limits, deadline) do
    budget =
      Budget.new(%{
        max_total_bytes: limits.max_analysis_bytes,
        max_facts: limits.max_control_tokens,
        max_regions: limits.max_control_tokens,
        max_occurrences: limits.max_control_entries,
        max_edits: 0
      })

    options = %{max_body: limits.max_body, deadline: deadline}

    case Charset.control_document_result(body, options, budget) do
      {:ok, text, budget} ->
        {text, budget}

      {:error, {kind, _} = reason} when kind in [:limit, :deadline] ->
        State.document_error(reason)

      {:error, _reason} ->
        State.document_error(:invalid_encoding)
    end
  end

  defp guarded(read) do
    read.()
  catch
    {:document_error, reason} -> {:error, reason}
  end
end

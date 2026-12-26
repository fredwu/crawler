defmodule Crawler.Job do
  @moduledoc false

  defmodule Options do
    @moduledoc false

    # Options that a job has in common with other jobs: those of `base` without the
    # `dropped` ones, and the job's own.
    @derive {Inspect, only: []}
    @enforce_keys [:base, :own, :dropped]
    defstruct [:base, :own, :dropped]

    def new(base, own, dropped), do: %__MODULE__{base: base, own: own, dropped: dropped}

    def all(%__MODULE__{base: base, own: own, dropped: dropped}),
      do: base |> all() |> Map.drop(dropped) |> Map.merge(own)

    def all(opts), do: opts
  end

  @kinds [:fetch, :sitemap, :css_settlement, :finalize]
  @enforce_keys [:id, :kind, :authority]
  @derive {Inspect,
           only: [:id, :kind, :logical_id, :representation_id, :interpretation_id, :control_depth]}
  defstruct [
    :id,
    :kind,
    :authority,
    :logical_id,
    :logical_key,
    :representation_id,
    :interpretation_id,
    :source_revision,
    # The first job of the same identity, and the depth that this one was admitted at.
    :first_visit,
    :prepared_request,
    :deadline,
    # The depth of the page, which a later visit can make smaller than that in `opts`.
    depth: :none,
    opts: %{},
    control_depth: 0
  ]

  def new(kind, {scope, {incarnation, generation_scope, revision}, queue} = authority, attrs)
      when kind in @kinds and scope === generation_scope and is_reference(incarnation) and
             is_reference(revision) and (is_pid(queue) or is_nil(queue)) do
    attrs = Map.new(attrs)

    job =
      struct!(__MODULE__, Map.merge(attrs, %{id: make_ref(), kind: kind, authority: authority}))

    if not is_integer(job.control_depth) or job.control_depth < 0 do
      raise ArgumentError, "job depth must be a non-negative integer"
    end

    job
  end

  def new(_kind, _authority, _attrs),
    do: raise(ArgumentError, "invalid job kind or run authority")

  @doc "All options of a job."
  def options(%{opts: opts} = job), do: all(job, opts)

  defp all(%{depth: :none}, opts), do: Options.all(opts)
  defp all(%{depth: depth}, opts), do: opts |> Options.all() |> Map.put(:depth, depth)

  @doc "The prepared request of a job, with all options of its redirect rule."
  def prepared_request(
        %{prepared_request: %{context: %{allow_redirect: {module, %{} = opts}}}} = job
      ),
      do:
        put_in(job.prepared_request.context.allow_redirect, {module, all(job, opts)}).prepared_request

  def prepared_request(%{prepared_request: %{context: %{allow_redirect: %{} = opts}}} = job),
    do: put_in(job.prepared_request.context.allow_redirect, all(job, opts)).prepared_request

  def prepared_request(%{prepared_request: prepared}), do: prepared

  @doc """
  The prepared request for a message that also has `opts`. A redirect rule with the same
  options names those, because a message copies a term each time that it has it.
  `unpack_rule/2` gives the whole request again.
  """
  def pack_rule(%{context: %{allow_redirect: {module, opts}}} = prepared, opts),
    do: put_in(prepared.context.allow_redirect, {module, :message_options})

  def pack_rule(prepared, _opts), do: prepared

  def unpack_rule(%{context: %{allow_redirect: {module, :message_options}}} = prepared, opts),
    do: put_in(prepared.context.allow_redirect, {module, opts})

  def unpack_rule(prepared, _opts), do: prepared

  @doc "One option of a job."
  def option(job, key, default \\ nil)

  def option(%{depth: depth}, :depth, _default) when depth != :none, do: depth

  def option(%{opts: %Options{} = opts}, key, default) do
    cond do
      is_map_key(opts.own, key) -> Map.fetch!(opts.own, key)
      key in opts.dropped -> default
      true -> Map.get(opts.base, key, default)
    end
  end

  def option(%{opts: opts}, key, default), do: Map.get(opts, key, default)

  defmodule Identity do
    @moduledoc false
    @enforce_keys [:representation, :interpretation]
    @derive {Inspect, only: []}
    defstruct [:representation, :interpretation, depth: :none, representation_class: :prepared]
  end

  defmodule Outcome do
    @moduledoc false

    @enforce_keys [:status]
    defstruct [:status, :reason, :representation_id, :interpretation_id]

    def new(status, reason \\ nil)
        when status in [:succeeded, :rejected, :failed, :limited, :cancelled] do
      bounded(%__MODULE__{status: status, reason: reason})
    end

    def bounded(%__MODULE__{status: status} = outcome)
        when status in [:succeeded, :rejected, :failed, :limited, :cancelled] do
      reason = bounded_reason(outcome.reason)

      %__MODULE__{
        status: status,
        reason: reason,
        representation_id: bounded_id(outcome.representation_id),
        interpretation_id: bounded_id(outcome.interpretation_id)
      }
    end

    def bounded(_), do: new(:failed, :invalid_outcome)

    def from_result({:error, {:deadline, kind} = reason}) when kind in [:attempt, :run],
      do: new(:limited, reason)

    def from_result({:error, {:limit, key}}), do: limited(key)
    def from_result({:warn, {:limit, key}}), do: limited(key)
    def from_result({:error, reason}), do: new(:failed, reason)
    def from_result({:warn, reason}), do: new(:rejected, reason)

    # The parser found a sitemap or a feed.
    def from_result(%Crawler.Store.Page{opts: %{control_document: true}}),
      do: new(:succeeded, :control_document)

    def from_result(%Crawler.Store.Page{opts: %{count_page: false}}),
      do: new(:succeeded, :uncounted_page)

    def from_result(%Crawler.Store.Page{}), do: new(:succeeded)
    def from_result({:ok, %Crawler.Store.Page{} = page}), do: from_result(page)
    def from_result({:ok, _}), do: new(:succeeded)
    def from_result(:ok), do: new(:succeeded)
    def from_result(other), do: new(:failed, other)

    @doc "Whether the outcome is of a document that is no page of the page count."
    def uncounted?(%__MODULE__{reason: reason}),
      do: reason in [:control_document, :uncounted_page]

    def limited(key) when is_atom(key), do: new(:limited, {:limit, key})

    def limited({domain, key}) when is_atom(domain) and is_atom(key),
      do: new(:limited, {:limit, {domain, key}})

    def limited(_), do: new(:failed, :invalid_limit)

    defp bounded_id(id) when is_reference(id), do: id
    defp bounded_id(_), do: nil

    defp bounded_reason(reason) when is_atom(reason), do: reason
    defp bounded_reason({:limit, key} = reason) when is_atom(key), do: reason

    defp bounded_reason({:limit, {domain, key}} = reason)
         when is_atom(domain) and is_atom(key),
         do: reason

    defp bounded_reason({:deadline, kind} = reason) when kind in [:attempt, :run], do: reason

    defp bounded_reason({:callback, kind} = reason) when kind in [:error, :exit, :throw],
      do: reason

    defp bounded_reason({kind, detail} = reason) when is_atom(kind) and is_atom(detail),
      do: reason

    defp bounded_reason({kind, _}) when kind in [:error, :exit, :throw],
      do: {:callback, kind}

    defp bounded_reason({:executor_down, _}), do: :executor_down
    defp bounded_reason({:opaque_failure, nonce} = reason) when is_reference(nonce), do: reason
    defp bounded_reason(_), do: {:opaque_failure, make_ref()}
  end
end

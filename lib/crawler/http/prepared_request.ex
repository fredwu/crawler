defmodule Crawler.HTTP.PreparedRequest do
  @moduledoc false
  # Internal frozen request snapshot.
  #
  # `equivalence` describes the frozen initial request. Response reuse also needs
  # the scheduler run keyed by `{scope, generation}` and the response disposition.
  # Redirects that consult a live jar require a current Store cookie proof.
  # Comparing initial equivalence alone never establishes response reuse.
  # Send may bind execution authority without rebuilding the initial request.
  #
  # Request authority metadata is limited to scope, generation, queue, execution
  # lease and the absolute deadline. Binding a Store cookie proof changes only
  # context metadata. Initial URL, body, headers and credentials stay frozen. The
  # context's cookie partition records the preparation scope for private auditing;
  # it cannot replace the enclosing scheduler run key.
  #
  # Cookie limits are one canonical validated policy, frozen for initial and
  # redirect response storage. Deferred callbacks cannot select a different
  # policy.
  #
  # Control accounting uses trusted execution context. It does not alter frozen
  # options or initial equivalence. `port` is the HTTP port module that answers
  # authority, cookie, and control-accounting calls.

  defmodule Equivalence do
    @moduledoc false
    @derive {Inspect, only: []}
    @enforce_keys [:value]
    # `private` is a reference if a step or a transport of the caller handles the
    # request. No other request can then use its response, also when `value` is equal.
    defstruct [:value, :private]
  end

  defmodule Context do
    @moduledoc false
    @derive {Inspect, only: []}
    @enforce_keys [:allow_redirect, :policy, :cookie_partition]
    defstruct [
      :allow_redirect,
      :policy,
      :cookie_partition,
      :cookie_proof,
      :port,
      cookie_limits: %{},
      opaque?: false
    ]
  end

  defmodule ReuseDisposition do
    @moduledoc false
    @derive {Inspect, only: []}
    @enforce_keys [:dependency, :disposition]
    defstruct [:dependency, :disposition, :reason]
  end

  @derive {Inspect, only: []}
  @enforce_keys [:request, :equivalence, :context]
  defstruct [:request, :equivalence, :context]

  @doc false
  def bind_cookie_proof(%__MODULE__{} = prepared, proof) do
    %{prepared | context: %{prepared.context | cookie_proof: proof}}
  end

  @doc false
  def reuse_disposition(%Req.Response{} = response) do
    case Req.Response.get_private(response, :crawler_reuse) do
      %ReuseDisposition{dependency: :initial, disposition: disposition} = receipt
      when disposition in [:candidate, :private] ->
        receipt

      %ReuseDisposition{dependency: {:redirect_jar, _proof}, disposition: disposition} = receipt
      when disposition in [:candidate, :private] ->
        receipt

      _ ->
        %ReuseDisposition{
          dependency: :initial,
          disposition: :private,
          reason: :cookie_proof_unproven
        }
    end
  end
end

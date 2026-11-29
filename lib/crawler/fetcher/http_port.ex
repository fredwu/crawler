defmodule Crawler.Fetcher.HTTPPort do
  @moduledoc false

  # Store-backed `Crawler.HTTP.Port` for requests prepared by the fetch layer.

  @behaviour Crawler.HTTP.Port

  alias Crawler.Store
  alias Crawler.Store.Authority
  alias Crawler.Store.CookieProof.Observation

  @impl true
  def current?(%{scope: scope, generation: generation, queue: queue, execution_lease: lease}) do
    Authority.current?(scope, generation, queue, lease) and
      (not is_reference(lease) or Authority.execution_current?(lease, self()))
  end

  @impl true
  def cookie_snapshot(scope, url, generation, context, expected) do
    with {:ok, jar, observation} <-
           Store.cookie_snapshot(scope, url, generation, context, expected),
         do: {:ok, jar, observation(observation)}
  end

  @impl true
  def save_cookies(scope, url, headers, generation, context, expected) do
    with {:ok, observation} <-
           Store.save_cookies_with_proof(scope, url, headers, generation, context, expected),
         do: {:ok, observation(observation)}
  end

  @impl true
  def validate_cookie_proof(scope, generation, context, expected) do
    with {:ok, observation} <- Store.validate_cookie_proof(scope, generation, context, expected),
         do: {:ok, observation(observation)}
  end

  @impl true
  def control_started(context), do: Store.control_transport_started(context)

  @impl true
  def control_finished(context), do: Store.control_transport_finished(context)

  @impl true
  def fund_body(%{body_receipt: receipt} = context, capacity),
    do: Store.extend_resource(context, receipt, capacity)

  @impl true
  def narrow_body(%{body_receipt: receipt} = context, capacity),
    do: Store.narrow_resource(context, receipt, capacity)

  @impl true
  def account_control(context, sequence, bytes),
    do: Store.account_control_entity(context, sequence, bytes)

  defp observation(%Observation{proof: proof, verdict: :current, effect: :unchanged}),
    do: {proof, nil}

  defp observation(%Observation{proof: proof, verdict: verdict, effect: effect}) do
    if verdict == :changed or effect == :changed,
      do: {proof, :cookie_state_changed},
      else: {proof, :cookie_proof_unproven}
  end
end

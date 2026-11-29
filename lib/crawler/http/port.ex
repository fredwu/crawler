defmodule Crawler.HTTP.Port do
  @moduledoc false

  # The HTTP boundary reaches crawl state only through this port. The prepared
  # request context names the implementation, so HTTP never calls the Store.

  @type authority :: %{
          scope: term(),
          generation: term(),
          queue: term(),
          execution_lease: reference() | nil
        }
  @type proof :: term()
  @type change :: nil | :cookie_state_changed | :cookie_proof_unproven
  @type observation :: {proof(), change()}

  @callback current?(authority()) :: boolean()

  @callback cookie_snapshot(
              scope :: term(),
              url :: String.t(),
              generation :: term(),
              context :: map(),
              expected :: proof()
            ) :: {:ok, String.t() | nil, observation()} | {:error, :stale}

  @callback save_cookies(
              scope :: term(),
              url :: String.t(),
              headers :: [String.t()],
              generation :: term(),
              context :: map(),
              expected :: proof()
            ) :: {:ok, observation()} | {:error, term()}

  @callback validate_cookie_proof(
              scope :: term(),
              generation :: term(),
              context :: map(),
              expected :: proof()
            ) :: {:ok, observation()} | {:error, :stale}

  @callback control_started(context :: map()) :: :ok | {:error, term()}
  @callback control_finished(context :: map()) :: :ok | {:error, term()}

  @doc """
  Raises the response receipt in `context` to `capacity` bytes before the body
  grows past what it funds.
  """
  @callback fund_body(context :: map(), capacity :: non_neg_integer()) :: :ok | {:error, term()}

  @doc """
  Lowers the response receipt in `context` to `capacity` bytes once the body
  needs no more.
  """
  @callback narrow_body(context :: map(), capacity :: non_neg_integer()) ::
              :ok | {:error, term()}

  @callback account_control(
              context :: map(),
              sequence :: pos_integer(),
              bytes :: non_neg_integer() | :unknown_failure
            ) :: :ok | {:error, term()}
end

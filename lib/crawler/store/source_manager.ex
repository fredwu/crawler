defmodule Crawler.Store.SourceManager do
  @moduledoc false

  alias Crawler.Store.SourceManager.Core
  alias Crawler.Store.SourceManager.Drain
  alias Crawler.Store.SourceManager.Eviction
  alias Crawler.Store.SourceManager.Requests
  alias Crawler.Store.SourceManager.Validation

  defdelegate request(state, opts, command, worker), to: Requests
  defdelegate acquire_decoded(state, opts, attempt), to: Requests
  defdelegate publish_decoded(state, opts, token, capsule), to: Requests
  defdelegate validate_decoder(body, checkpoint, ownership, limits), to: Validation
  defdelegate acquire(state, opts, key, attempt), to: Requests
  defdelegate publish(state, opts, token, entry), to: Requests
  defdelegate execution_ended(state, lease), to: Core
  defdelegate retire_source(state, source), to: Core
  defdelegate release_source(state, source), to: Core

  @doc """
  Gives up the oldest caches that no execution uses while the Store or `run` has
  less than half of its retained budget free. A cache only saves another decode
  and analysis of a response that its representation still holds.
  """
  defdelegate relieve(state, run), to: Eviction

  @doc """
  Makes `bytes` free for `run`, or does a turn's work for that: the oldest caches
  that no execution uses go first, and sources only for what these do not refund.
  Answers `:more` while a later turn can free more: there are caches that it has not
  looked at, or refunds that have not been applied.
  """
  defdelegate make_room(state, run, bytes), to: Eviction

  @doc """
  Gives up the sources that were used the longest time ago and that no job needs,
  until `bytes` are free for `run`, or a turn's work is done.
  """
  defdelegate evict_oldest(state, run, bytes), to: Eviction

  @doc """
  Makes more room for a wait, unless half of its budgets is free already: what it
  waits for is then what other work holds for a moment. Caches go before sources.
  Answers whether something went.
  """
  defdelegate relieve_wait(state, run), to: Eviction

  @doc "Gives up sources that nothing can use any more, such as a job's that a limit ended."
  defdelegate release_unused(state, remaining), to: Eviction

  @doc "The plan and the head of a staged response, while its archive has it."
  defdelegate staged_source(state, record, representation_id \\ nil), to: Eviction

  @doc """
  Gives up every cache of `domain`, the Store or a run, that no execution uses, and
  the sources that no job needs. Answers `:freed` when there was one, `:none` when
  there is none, and `:more` while it has not looked at all sources. The look goes on
  from where it was when it is asked again with the same `key`.
  """
  defdelegate give_up(state, domain, key), to: Eviction

  defdelegate drain(state), to: Drain
  defdelegate refund(state), to: Drain
end

defmodule Crawler.Store.Scheduler do
  @moduledoc false

  alias Crawler.Frontier
  alias Crawler.Frontier.Ring
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.Job
  alias Crawler.Job.Identity
  alias Crawler.Store.Retained
  alias Crawler.URL

  defstruct frontier: nil,
            representations: %{},
            run_representations: %{},
            initial_sources: %{},
            forks: Ring.new(),
            runs: %{},
            maintenance: Ring.new(),
            claims: %{},
            claimed_representations: %{},
            outcomes: Ring.new(),
            notifications: Ring.new(),
            notification_runs: %{},
            unused: Ring.new(),
            yielded: MapSet.new(),
            kept: MapSet.new(),
            pinned: %{},
            resumed: %{},
            first: %{},
            sources: Ring.new()

  def new, do: %__MODULE__{frontier: Frontier.new()}

  def mark_processed(scheduler, key, logical) do
    case scheduler.frontier.runs[key] do
      %{retired?: false, groups: groups} when is_map_key(groups, logical) ->
        frontier = Frontier.seed(scheduler.frontier, key, logical, true)
        schedule(%{scheduler | frontier: frontier}, key)

      _ ->
        scheduler
    end
  end

  @doc "Counts the pages `logical` and `landing` of a run as one."
  def count_once(scheduler, key, claim, logical, landing) do
    case Frontier.count_once(scheduler.frontier, key, claim, logical, landing) do
      frontier when frontier === scheduler.frontier -> scheduler
      frontier -> schedule(%{scheduler | frontier: frontier}, key)
    end
  end

  @doc """
  Admits a visit of a page, whose canonical URL is `logical`. A page that a waiting or an
  earlier job answers for needs no other job.
  """
  def admit(scheduler, opts, prepared, kind, ingress \\ :reference, logical \\ nil) do
    logical = logical || URL.canonical(opts.url)
    key = {opts[:scope], opts[:generation]}
    identity = identity(scheduler, opts, prepared, kind, logical)
    scheduler = retry_root(scheduler, key, identity, kind, ingress)

    with nil <- revisit(scheduler, key, identity, kind),
         do: admit_new(scheduler, key, identity, opts, prepared, kind, logical)
  end

  @doc """
  Answers a visit like `admit/6` if the page has a job for it, or returns `nil`. It
  measures no options.
  """
  def revisit(scheduler, opts, prepared, kind, logical) do
    key = {opts[:scope], opts[:generation]}
    revisit(scheduler, key, identity(scheduler, opts, prepared, kind, logical), kind)
  end

  # The links of a job that is still to run can have the smaller depth of a later visit.
  defp revisit(%{frontier: frontier} = scheduler, key, identity, kind) do
    case Frontier.visited(frontier, key, identity, kind) do
      {:existing, id} ->
        {:existing, id, scheduler}

      {:deeper, id} ->
        {_logical, %{depth: depth}} = identity.interpretation
        {:existing, id, %{scheduler | frontier: Frontier.bring_up(frontier, id, depth)}}

      nil ->
        nil
    end
  end

  defp identity(scheduler, opts, prepared, kind, logical) do
    representation =
      if prepared,
        do: request_identity(scheduler, opts, prepared),
        else: {:intent, kind, make_ref()}

    %Identity{
      representation: representation,
      representation_class: if(prepared, do: :prepared, else: :provisional),
      interpretation: {logical, interpretation(opts)}
    }
  end

  defp admit_new(scheduler, key, identity, opts, prepared, kind, logical) do
    with {:ok, payload} <- payload_bytes(opts, prepared) do
      job =
        Job.new(kind, {opts[:scope], opts[:generation], opts[:queue]}, %{
          logical_key: logical,
          prepared_request: prepared,
          deadline: opts[:run_deadline],
          control_depth: opts[:control_depth] || 0,
          opts: opts
        })

      case Frontier.admit(scheduler.frontier, job, identity, %{metadata: 0, payload: payload}) do
        {:accepted, job, frontier} ->
          accept(scheduler, job, frontier, key)

        {:limited, reason, frontier} ->
          {:limited, reason, %{scheduler | frontier: frontier}}

        {:error, reason, frontier} ->
          {:error, reason, %{scheduler | frontier: frontier}}
      end
    else
      {:error, {:limit, _}} -> {:limited, :max_frontier_bytes, scheduler}
    end
  end

  @doc """
  What a job's options and prepared request take. The frontier charges the request's
  equivalence with the identity.
  """
  def payload_bytes(opts, prepared) do
    prepared = if prepared, do: %{prepared | equivalence: nil}
    Retained.bytes({opts, prepared}, opts.max_frontier_bytes)
  end

  defp accept(scheduler, job, frontier, key) do
    queue = elem(job.authority, 2)
    representations = scheduler.representations
    representation = Map.get(representations, job.representation_id)

    scheduler = %{
      scheduler
      | frontier: frontier,
        runs:
          Map.update(
            scheduler.runs,
            key,
            MapSet.new([queue]),
            &MapSet.put(&1, queue)
          )
    }

    scheduler =
      case representation do
        nil ->
          value = representation(frontier, job)

          index =
            Map.update(
              scheduler.run_representations,
              key,
              Ring.put(Ring.new(), job.representation_id),
              &Ring.put(&1, job.representation_id)
            )

          %{
            scheduler
            | representations: Map.put(representations, job.representation_id, value),
              run_representations: index
          }

        %{status: :ready} ->
          {:ok, frontier} =
            Frontier.wait(frontier, job.id, {:representation, job.representation_id})

          {:ok, frontier} = Frontier.resume(frontier, job.id)
          %{scheduler | frontier: frontier}

        %{status: {:terminal, _}} ->
          {:ok, frontier} =
            Frontier.wait(frontier, job.id, {:representation, job.representation_id})

          {:ok, frontier} = Frontier.resume(frontier, job.id)
          %{scheduler | frontier: frontier}

        value ->
          {:ok, frontier} =
            Frontier.wait(frontier, job.id, {:representation, job.representation_id})

          value = %{value | waiting: Ring.put(value.waiting, job.id)}

          %{
            scheduler
            | frontier: frontier,
              representations: Map.put(representations, job.representation_id, value),
              outcomes: wake_waiters(scheduler.outcomes, job.representation_id, value)
          }
      end

    scheduler = if representation, do: share(scheduler, job), else: scheduler
    {:accepted, job.id, schedule(scheduler, key)}
  end

  # The jobs that can use a representation, besides its owner.
  defp share(scheduler, job) do
    value = scheduler.representations[job.representation_id]
    value = %{value | sharers: [job.id | value.sharers]}
    representations = Map.put(scheduler.representations, job.representation_id, value)
    %{scheduler | representations: representations}
  end

  # The frontier has the job's identity and request without what other jobs have.
  defp representation(frontier, job) do
    {_run, identity} = frontier.jobs[job.id].representation_key

    %{
      owner: job.id,
      status: :pending,
      waiting: Ring.new(),
      sharers: [],
      source: nil,
      terminal_reuse: nil,
      terminal_outcome: nil,
      attempted?: false,
      evicted?: false,
      retained?: false,
      identity: identity,
      initial: if(job.prepared_request, do: job.prepared_request.equivalence)
    }
  end

  def take_fork(scheduler) do
    case Ring.take(scheduler.forks) do
      :empty -> :empty
      {:ok, id, ring} -> {:ok, id, %{scheduler | forks: ring}}
    end
  end

  defp retry_root(scheduler, key, identity, kind, :root) do
    with %{retired?: false} <- scheduler.frontier.runs[key],
         0 <- Frontier.pending(scheduler.frontier, key),
         0 <- Frontier.inflight(scheduler.frontier, key),
         0 <- Map.get(scheduler.notification_runs, key, 0) do
      retry_root_identity(scheduler, key, identity, kind)
    else
      _ -> scheduler
    end
  end

  defp retry_root(scheduler, _key, _identity, _kind, _ingress), do: scheduler

  defp retry_root_identity(scheduler, key, identity, kind) do
    case Frontier.visited(scheduler.frontier, key, identity, kind) do
      nil ->
        retry_root_representation(scheduler, key, identity, kind)

      {_visit, target} ->
        frontier = Frontier.retry_unsuccessful(scheduler.frontier, target)

        if frontier == scheduler.frontier,
          do: scheduler,
          else:
            retry_representation(
              %{scheduler | frontier: frontier},
              scheduler.frontier.jobs[target].job.representation_id
            )
    end
  end

  defp retry_root_representation(scheduler, key, identity, kind) do
    logical = elem(identity.interpretation, 0)

    with representation when is_reference(representation) <-
           scheduler.frontier.representations[{key, identity.representation}],
         %{owner: owner} <- scheduler.representations[representation],
         %{job: %{kind: ^kind, logical_key: ^logical}, outcome: %{status: ending}}
         when ending in [:failed, :rejected] <- scheduler.frontier.jobs[owner] do
      retry_representation(scheduler, representation)
    else
      _ -> scheduler
    end
  end

  defp retry_representation(scheduler, representation) do
    case scheduler.representations[representation] do
      %{status: :ready} -> scheduler
      %{status: :vacant, evicted?: true} -> scheduler
      _ -> invalidate(scheduler, representation)
    end
  end

  def prepare_control(scheduler, claim, prepared, opts, payload) do
    with %{job: id} <- scheduler.claims[claim],
         %{job: %{kind: :sitemap, prepared_request: nil}} <- scheduler.frontier.jobs[id],
         {:ok, frontier} <- Frontier.park_claim(scheduler.frontier, claim, :request_preparation) do
      {_value, scheduler} = pop_claim(%{scheduler | frontier: frontier}, claim)
      representation = request_identity(scheduler, opts, prepared)
      rebind_prepared(scheduler, id, prepared, opts, representation, payload)
    else
      _ -> scheduler
    end
  end

  def reattempt(scheduler, id, proof) do
    case scheduler.frontier.jobs[id] do
      %{
        job: %{prepared_request: %PreparedRequest{}} = job,
        status: {:waiting, _}
      } ->
        prepared = job |> Job.prepared_request() |> PreparedRequest.bind_cookie_proof(proof)
        opts = job |> Job.options() |> Map.put(:cookie_proof, proof)
        representation = {prepared.equivalence, proof}

        representation =
          if scheduler.representations[job.representation_id].identity == representation,
            do: {representation, make_ref()},
            else: representation

        case payload_bytes(opts, prepared) do
          {:ok, payload} ->
            rebind_prepared(scheduler, id, prepared, opts, representation, payload)

          {:error, _} ->
            limit_rebound(scheduler, id, :max_frontier_bytes)
        end

      _ ->
        scheduler
    end
  end

  defp rebind_prepared(scheduler, id, prepared, opts, representation, payload) do
    identity = %Identity{
      representation: representation,
      interpretation: {URL.canonical(opts.url), interpretation(opts)}
    }

    case Frontier.rebind(scheduler.frontier, id, identity, opts, prepared, payload) do
      {:ok, job, frontier} ->
        previous = scheduler.frontier.jobs[id].job.representation_id
        scheduler = drop_rebound_intent(scheduler, frontier, id)

        scheduler =
          if previous != job.representation_id,
            do: drop_sharer(scheduler, previous, id),
            else: scheduler

        key = Frontier.run_key(job)
        existing = scheduler.representations[job.representation_id]

        {value, frontier} =
          case existing do
            nil ->
              {:ok, frontier} = Frontier.resume(frontier, id)

              {representation(frontier, job), frontier}

            %{status: :ready} = value ->
              {:ok, frontier} = Frontier.resume(frontier, id)
              {value, frontier}

            %{status: {:terminal, _}} = value ->
              {:ok, frontier} = Frontier.resume(frontier, id)
              {value, frontier}

            value ->
              {%{value | waiting: Ring.put(value.waiting, id)}, frontier}
          end

        index =
          Map.update(
            scheduler.run_representations,
            key,
            Ring.put(Ring.new(), job.representation_id),
            &Ring.put(&1, job.representation_id)
          )

        scheduler = %{
          scheduler
          | frontier: frontier,
            representations: Map.put(scheduler.representations, job.representation_id, value),
            run_representations: index,
            outcomes: wake_waiters(scheduler.outcomes, job.representation_id, value)
        }

        scheduler = if existing, do: share(scheduler, job), else: scheduler
        scheduler |> note_unused(previous) |> schedule(key)

      {:limited, key, frontier} ->
        limit_rebound(%{scheduler | frontier: frontier}, id, key)

      _ ->
        scheduler
    end
  end

  defp limit_rebound(scheduler, id, key) do
    {:ok, frontier} = Frontier.settle_job(scheduler.frontier, id, Job.Outcome.limited(key))
    observe_terminal(%{scheduler | frontier: frontier}, id)
  end

  defp request_identity(scheduler, opts, prepared) do
    key = {opts[:scope], opts[:generation]}

    case scheduler.representations[scheduler.initial_sources[{key, prepared.equivalence}]] do
      %{status: :ready, identity: identity} ->
        identity

      %{status: {:terminal, _}, terminal_reuse: %{dependency: :initial}, identity: identity} ->
        identity

      %{evicted?: true, identity: identity} ->
        identity

      _ ->
        {prepared.equivalence, opts[:cookie_proof]}
    end
  end

  defp drop_rebound_intent(scheduler, frontier, target) do
    old = scheduler.frontier.jobs[target]
    id = old.job.representation_id
    value = scheduler.representations[id]

    if is_nil(value.source) and map_size(Map.get(value, :custom_storage, %{})) == 0 and
         not Map.has_key?(frontier.representations, old.representation_key) do
      key = Frontier.run_key(old.job)
      index = Ring.delete(scheduler.run_representations[key], id)
      initial = {key, value.initial}

      %{
        scheduler
        | representations: Map.delete(scheduler.representations, id),
          run_representations: Map.put(scheduler.run_representations, key, index),
          initial_sources:
            if(scheduler.initial_sources[initial] == id,
              do: Map.delete(scheduler.initial_sources, initial),
              else: scheduler.initial_sources
            ),
          outcomes: Ring.delete(scheduler.outcomes, id)
      }
    else
      scheduler
    end
  end

  def retire(
        scheduler,
        key,
        outcome \\ Crawler.Job.Outcome.new(:cancelled, :run_retired),
        dispose? \\ true
      ) do
    {:retired, frontier} = Frontier.retire_run(scheduler.frontier, key, outcome, dispose?)
    %{scheduler | frontier: frontier, maintenance: Ring.delete(scheduler.maintenance, key)}
  end

  def take_retired_source(scheduler, key) do
    ring = Map.get(scheduler.run_representations, key, Ring.new())

    case Ring.take(ring) do
      :empty ->
        {:empty,
         %{
           scheduler
           | run_representations: Map.delete(scheduler.run_representations, key),
             runs: Map.delete(scheduler.runs, key)
         }}

      {:ok, id, ring} ->
        record = scheduler.representations[id]
        markers = if record, do: Map.get(record, :custom_storage, %{}), else: %{}

        case :maps.next(:maps.iterator(markers)) do
          :none ->
            take_retired_representation(scheduler, key, id, ring, record)

          {marker_key, marker, _iterator} ->
            record = Map.put(record, :custom_storage, Map.delete(markers, marker_key))

            scheduler = %{
              scheduler
              | representations: Map.put(scheduler.representations, id, record),
                run_representations:
                  Map.put(scheduler.run_representations, key, Ring.put(ring, id))
            }

            {:marker, Map.merge(marker, %{representation: id, key: marker_key}), scheduler}
        end
    end
  end

  defp take_retired_representation(scheduler, key, id, ring, record) do
    source = if record, do: record.source

    initial =
      if record && record.initial && scheduler.initial_sources[{key, record.initial}] == id,
        do: Map.delete(scheduler.initial_sources, {key, record.initial}),
        else: scheduler.initial_sources

    scheduler = %{
      scheduler
      | representations: Map.delete(scheduler.representations, id),
        initial_sources: initial,
        run_representations: Map.put(scheduler.run_representations, key, ring),
        outcomes: Ring.delete(scheduler.outcomes, id),
        sources: Ring.delete(scheduler.sources, id)
    }

    {:ok, source, scheduler}
  end

  @doc "Claims a job of `queue`, those that gave way before others."
  def checkout(scheduler, queue) do
    case Enum.find([{queue, true}, {queue, false}], &is_map_key(scheduler.first, &1)) do
      nil -> checkout_next(scheduler, queue)
      place -> checkout_first(scheduler, queue, place)
    end
  end

  # One that cannot be claimed now keeps its place in the queue.
  defp checkout_first(scheduler, queue, place) do
    {:ok, id, ring} = Ring.take(scheduler.first[place])
    scheduler = put_ring(scheduler, place, ring)

    case Frontier.claim_target(scheduler.frontier, id) do
      {:ok, claim, job, frontier} -> claimed(scheduler, claim, job, frontier)
      result -> checkout(%{scheduler | frontier: elem(result, tuple_size(result) - 1)}, queue)
    end
  end

  defp checkout_next(scheduler, queue) do
    case Frontier.checkout(scheduler.frontier, queue) do
      {:ok, claim, job, frontier} -> claimed(scheduler, claim, job, frontier)
      {:maintenance, frontier} -> {:maintenance, %{scheduler | frontier: frontier}}
      :empty -> :empty
    end
  end

  def claim_target(scheduler, target) do
    case Frontier.claim_target(scheduler.frontier, target) do
      {:ok, claim, job, frontier} -> claimed(scheduler, claim, job, frontier)
      {:waiting, frontier} -> {:waiting, %{scheduler | frontier: frontier}}
      {:terminal, outcome, frontier} -> {:terminal, outcome, %{scheduler | frontier: frontier}}
      {:maintenance, frontier} -> {:maintenance, %{scheduler | frontier: frontier}}
      {:error, reason, frontier} -> {:error, reason, %{scheduler | frontier: frontier}}
    end
  end

  def take_notification(scheduler) do
    case Ring.take(scheduler.notifications) do
      :empty ->
        :empty

      {:ok, target, ring} ->
        key = Frontier.run_key(scheduler.frontier.jobs[target].job)
        count = Map.fetch!(scheduler.notification_runs, key) - 1

        runs =
          if count == 0,
            do: Map.delete(scheduler.notification_runs, key),
            else: Map.put(scheduler.notification_runs, key, count)

        frontier = Frontier.acknowledge_notification(scheduler.frontier, target)

        {:ok, target,
         %{scheduler | notifications: ring, frontier: frontier, notification_runs: runs}}
    end
  end

  def requeue_notification(scheduler, target) do
    if Map.has_key?(scheduler.notifications.members, target) do
      scheduler
    else
      key = Frontier.run_key(scheduler.frontier.jobs[target].job)

      %{
        scheduler
        | notifications: Ring.put(scheduler.notifications, target),
          notification_runs: Map.update(scheduler.notification_runs, key, 1, &(&1 + 1))
      }
    end
  end

  defp claimed(scheduler, claim, job, frontier) do
    mode =
      case scheduler.representations[job.representation_id] do
        %{status: :ready} -> :interpret
        %{status: {:terminal, _}} -> :terminal
        value -> if kept?(scheduler, value, job.id), do: :interpret, else: :fetch
      end

    value = %{job: job.id, representation: job.representation_id, run: Frontier.run_key(job)}

    scheduler =
      %{scheduler | frontier: frontier}
      |> put_claim(claim, value)
      |> drop_first(job.id)

    {:ok, claim, mode, job, schedule(scheduler, value.run)}
  end

  defp put_claim(scheduler, claim, value) do
    claimed_reps =
      Map.update(scheduler.claimed_representations, value.representation, 1, &(&1 + 1))

    %{
      scheduler
      | claims: Map.put(scheduler.claims, claim, value),
        claimed_representations: claimed_reps
    }
  end

  defp pop_claim(scheduler, claim) do
    case Map.pop(scheduler.claims, claim) do
      {nil, _claims} ->
        {nil, scheduler}

      {value, claims} ->
        claimed_reps =
          case Map.get(scheduler.claimed_representations, value.representation) do
            nil -> scheduler.claimed_representations
            1 -> Map.delete(scheduler.claimed_representations, value.representation)
            n -> Map.put(scheduler.claimed_representations, value.representation, n - 1)
          end

        {value, %{scheduler | claims: claims, claimed_representations: claimed_reps}}
    end
  end

  def publish(scheduler, claim, source) do
    case scheduler.claims[claim] do
      %{representation: representation, job: owner} ->
        case scheduler.representations[representation] do
          %{owner: ^owner} = value ->
            publish_source(scheduler, claim, source, representation, value)

          _ ->
            {:error, :not_response_owner, scheduler}
        end

      _ ->
        {:error, :stale, scheduler}
    end
  end

  defp publish_source(scheduler, claim, source, representation, value) do
    private? = source.reuse.disposition == :private

    value = %{
      value
      | status: if(private?, do: :private, else: :ready),
        source: if(private?, do: nil, else: source),
        retained?: false
    }

    initial =
      if not private? and source.reuse.dependency == :initial,
        do:
          Map.put(
            scheduler.initial_sources,
            {scheduler.claims[claim].run, value.initial},
            representation
          ),
        else: scheduler.initial_sources

    scheduler = %{
      scheduler
      | representations: Map.put(scheduler.representations, representation, value),
        outcomes: Ring.put(scheduler.outcomes, representation),
        initial_sources: initial
    }

    {:ok, scheduler}
  end

  def invalidate(scheduler, representation) do
    case scheduler.representations[representation] do
      nil ->
        scheduler

      value ->
        note_unused(
          %{
            scheduler
            | representations:
                Map.put(scheduler.representations, representation, %{value | status: :private}),
              outcomes: Ring.put(scheduler.outcomes, representation)
          },
          representation
        )
    end
  end

  def park(scheduler, claim, dependency \\ :cookie_proof) do
    case Frontier.park_claim(scheduler.frontier, claim, dependency) do
      {:ok, frontier} ->
        value = scheduler.claims[claim]

        forks =
          if dependency == :direct_retry,
            do: scheduler.forks,
            else: Ring.put(scheduler.forks, value.job)

        scheduler = %{scheduler | frontier: frontier, forks: forks}
        scheduler |> forget(claim) |> note_unused(value.representation)

      _ ->
        scheduler
    end
  end

  @doc """
  What becomes of the source of a job that gives way at `point`, or `nil` when the job
  cannot run again from there. `own` is the private response that its execution holds.

    * `:none` - it has none, and sends its request, or sends it again;
    * `:yield` - it stays until something else needs the room, as it can be requested
      again without another effect;
    * `:keep` - it stays until the job has ended.
  """
  def restart_source(scheduler, claim, point, saved_cookies?, own) do
    with %{representation: representation, job: id} <- scheduler.claims[claim],
         %{status: :running} <- scheduler.frontier.claims[claim] do
      case point do
        :start ->
          :none

        :transport ->
          if saved_cookies?, do: nil, else: :none

        _ ->
          value = scheduler.representations[representation]
          kept = if kept?(scheduler, value, id), do: value.source
          ready = if value.status == :ready, do: value.source
          source_after(kept || ready || own, point)
      end
    else
      _ -> nil
    end
  end

  defp source_after(%{receipt: _, cookies?: cookies?}, point),
    do: if(point == :response and not cookies?, do: :yield, else: :keep)

  defp source_after(_source, _point), do: nil

  @doc """
  Notes that a job gives way. It runs again with the `resumed` deadline, retries and
  order, and from its own response when it has one, which `own` is when no other job
  can use it.
  """
  def gave_way(scheduler, claim, source, own, resumed) do
    %{representation: representation, job: id} = scheduler.claims[claim]
    value = scheduler.representations[representation]
    scheduler = %{scheduler | resumed: Map.put(scheduler.resumed, id, resumed)}

    case {source, value} do
      {:none, _value} ->
        scheduler

      {_, %{owner: ^id, status: :private, source: nil}} ->
        value = %{value | source: own}
        representations = Map.put(scheduler.representations, representation, value)
        keep(%{scheduler | representations: representations}, id, representation, source)

      {_, %{owner: ^id}} ->
        keep(scheduler, id, representation, source)

      _ ->
        yielded(scheduler, id, representation, source)
    end
  end

  defp keep(scheduler, id, representation, source) do
    scheduler = %{scheduler | kept: MapSet.put(scheduler.kept, id)}
    yielded(scheduler, id, representation, source)
  end

  defp yielded(scheduler, id, representation, :yield) do
    scheduler = used(scheduler, representation)
    %{scheduler | yielded: MapSet.put(scheduler.yielded, id)}
  end

  defp yielded(scheduler, id, _representation, :keep), do: pin(scheduler, id)

  # Its response stays until it has ended, so it is to begin again before others do.
  defp pin(scheduler, id) do
    key = Frontier.run_key(scheduler.frontier.jobs[id].job)
    pinned = scheduler.pinned |> Map.get(key, MapSet.new()) |> MapSet.put(id)
    %{scheduler | pinned: Map.put(scheduler.pinned, key, pinned)}
  end

  defp unpin(%{pinned: pinned} = scheduler, _id) when map_size(pinned) == 0, do: scheduler

  defp unpin(scheduler, id) do
    key = Frontier.run_key(scheduler.frontier.jobs[id].job)
    pinned = scheduler.pinned |> Map.get(key, MapSet.new()) |> MapSet.delete(id)

    if MapSet.size(pinned) == 0,
      do: %{scheduler | pinned: Map.delete(scheduler.pinned, key)},
      else: %{scheduler | pinned: Map.put(scheduler.pinned, key, pinned)}
  end

  @doc "Whether the representation of `claim` has its source."
  def holds_source?(scheduler, claim) do
    %{representation: representation} = scheduler.claims[claim]
    in_memory?(scheduler, representation)
  end

  # Whether the source is the response of the job, which gave way after it had it.
  defp kept?(%{kept: kept}, %{owner: id, source: %{}}, id), do: MapSet.member?(kept, id)
  defp kept?(_scheduler, _value, _id), do: false

  @doc "Gives the claim of a job up, and lets the job run again."
  def restart(scheduler, claim) do
    with %{job: id, run: run} <- scheduler.claims[claim],
         {:ok, frontier} <- Frontier.park_claim(scheduler.frontier, claim, :credit),
         {:ok, scheduler} <- resume(forget(%{scheduler | frontier: frontier}, claim), id) do
      {:ok, schedule(scheduler, run)}
    else
      _ -> :error
    end
  end

  @doc "Lets a job that gave up its claim run again, before others when it gave way."
  def resume(scheduler, id) do
    with {:ok, frontier} <- Frontier.resume(scheduler.frontier, id) do
      scheduler = %{scheduler | frontier: frontier}
      {:ok, if(is_map_key(scheduler.resumed, id), do: put_first(scheduler, id), else: scheduler)}
    end
  end

  defp put_first(scheduler, id) do
    place = place(scheduler, id)
    ring = scheduler.first |> Map.get(place, Ring.new()) |> Ring.put(id)
    %{scheduler | first: Map.put(scheduler.first, place, ring)}
  end

  # It can have been claimed on its own.
  defp drop_first(%{first: first} = scheduler, _id) when map_size(first) == 0, do: scheduler

  defp drop_first(scheduler, id) do
    queue = elem(scheduler.frontier.jobs[id].job.authority, 2)

    for place <- [{queue, true}, {queue, false}], reduce: scheduler do
      scheduler ->
        ring = scheduler.first |> Map.get(place, Ring.new()) |> Ring.delete(id)
        put_ring(scheduler, place, ring)
    end
  end

  defp put_ring(scheduler, place, ring) do
    if Ring.size(ring) == 0,
      do: %{scheduler | first: Map.delete(scheduler.first, place)},
      else: %{scheduler | first: Map.put(scheduler.first, place, ring)}
  end

  # Those whose response stays come before the others.
  defp place(scheduler, id) do
    job = scheduler.frontier.jobs[id].job
    {elem(job.authority, 2), id in Map.get(scheduler.pinned, Frontier.run_key(job), [])}
  end

  @doc "Whether the job of a claim comes after one of its queue that is to be claimed."
  def behind?(scheduler, claim, queue),
    do: is_map_key(scheduler.first, {queue, true}) and not pinned_claim?(scheduler, claim)

  @doc "Whether jobs of `run` that gave way hold their responses until they begin again."
  def pinned?(scheduler, run), do: is_map_key(scheduler.pinned, run)

  @doc "Whether the job of a claim is one of them."
  def pinned_claim?(scheduler, claim) do
    case scheduler.claims[claim] do
      %{job: id, run: run} -> id in Map.get(scheduler.pinned, run, [])
      nil -> false
    end
  end

  @doc "Notes that the execution of `claim` has begun."
  def begun(%{yielded: yielded} = scheduler, claim) do
    case scheduler.claims[claim] do
      %{job: id} -> unpin(%{scheduler | yielded: MapSet.delete(yielded, id)}, id)
      nil -> scheduler
    end
  end

  @doc "Whether the source of a job that gave way did so too, after the job was claimed."
  def lost_source?(scheduler, claim) do
    with %{job: id, representation: representation} <- scheduler.claims[claim] do
      case scheduler.representations[representation] do
        %{status: :pending, owner: ^id} -> true
        %{status: :private, owner: ^id, source: nil} -> true
        _ -> false
      end
    end
  end

  @doc "The response for the job of `claim`. `:own` when no one else may use it."
  def response(scheduler, claim, representation) do
    value = scheduler.representations[representation]
    job = scheduler.claims[claim][:job]

    cond do
      value && kept?(scheduler, value, job) -> {:own, value.source}
      match?(%{status: :ready}, value) -> {:ok, value.source}
      true -> {:error, :response_unavailable}
    end
  end

  def note_response(scheduler, claim, reuse) do
    with %{representation: id, job: owner} <- scheduler.claims[claim],
         %{owner: ^owner, status: :pending} = value <- scheduler.representations[id] do
      %{
        scheduler
        | representations:
            Map.put(scheduler.representations, id, %{
              value
              | terminal_reuse: reuse,
                terminal_outcome: nil,
                attempted?: true
            })
      }
    else
      _ -> scheduler
    end
  end

  def note_request_result(scheduler, claim, outcome) do
    with %{representation: id, job: owner} <- scheduler.claims[claim],
         %{owner: ^owner, status: :pending} = value <- scheduler.representations[id] do
      terminal = if match?(%{disposition: :candidate}, value.terminal_reuse), do: outcome

      %{
        scheduler
        | representations:
            Map.put(scheduler.representations, id, %{value | terminal_outcome: terminal})
      }
    else
      _ -> scheduler
    end
  end

  def terminal(scheduler, representation) do
    case scheduler.representations[representation] do
      %{status: {:terminal, outcome}, terminal_reuse: reuse} -> {:ok, outcome, reuse}
      _ -> {:error, :response_unavailable}
    end
  end

  def complete(scheduler, claim, outcome, origin) do
    case scheduler.claims[claim] do
      nil ->
        {:stale, scheduler}

      value ->
        case Frontier.complete(scheduler.frontier, claim, outcome) do
          {:ok, frontier} ->
            scheduler =
              observe_terminal(%{scheduler | frontier: frontier}, value.job, origin)

            {:ok, schedule(scheduler, value.run)}

          {:stale, frontier} ->
            {:stale, %{scheduler | frontier: frontier}}
        end
    end
  end

  def observe_terminal(scheduler, id, origin \\ :external) do
    case scheduler.frontier.jobs[id] do
      %{job: job, outcome: %Crawler.Job.Outcome{} = outcome} ->
        {notify?, frontier} = Frontier.await_notification(scheduler.frontier, id)

        scheduler = %{
          scheduler
          | frontier: frontier,
            notifications: scheduler.notifications
        }

        scheduler = if notify?, do: requeue_notification(scheduler, id), else: scheduler
        scheduler = forget_resumed(scheduler, id)
        scheduler = note_terminal_sharer(scheduler, job.representation_id, id, outcome)
        scheduler = note_ended(scheduler, job.representation_id, outcome)

        case scheduler.representations[job.representation_id] do
          %{owner: ^id, status: :pending} = representation ->
            status =
              cond do
                origin == :completion and outcome == representation.terminal_outcome and
                    match?(%{disposition: :candidate}, representation.terminal_reuse) ->
                  {:terminal, outcome}

                not representation.attempted? and
                    not match?(%{disposition: :private}, representation.terminal_reuse) ->
                  :vacant

                true ->
                  :private
              end

            representation = %{
              representation
              | status: status,
                attempted?: if(status == :vacant, do: false, else: representation.attempted?),
                terminal_reuse:
                  if(status == :vacant, do: nil, else: representation.terminal_reuse),
                terminal_outcome:
                  if(status == :vacant, do: nil, else: representation.terminal_outcome)
            }

            key = Frontier.run_key(job)

            schedule(
              %{
                scheduler
                | representations:
                    Map.put(scheduler.representations, job.representation_id, representation),
                  outcomes: Ring.put(scheduler.outcomes, job.representation_id),
                  initial_sources:
                    if(
                      match?({:terminal, _}, status) and
                        match?(%{dependency: :initial}, representation.terminal_reuse),
                      do:
                        Map.put(
                          scheduler.initial_sources,
                          {key, representation.initial},
                          job.representation_id
                        ),
                      else: scheduler.initial_sources
                    )
              },
              key
            )

          _ ->
            scheduler
        end

      _ ->
        scheduler
    end
  end

  defp forget_resumed(%{resumed: resumed} = scheduler, id) when is_map_key(resumed, id) do
    scheduler = scheduler |> drop_first(id) |> unpin(id)

    %{
      scheduler
      | yielded: MapSet.delete(scheduler.yielded, id),
        kept: MapSet.delete(scheduler.kept, id),
        resumed: Map.delete(resumed, id)
    }
  end

  defp forget_resumed(scheduler, _id), do: scheduler

  defp note_ended(scheduler, id, outcome) do
    scheduler = if in_memory?(scheduler, id), do: used(scheduler, id), else: scheduler
    if outcome.status == :succeeded, do: scheduler, else: note_unused(scheduler, id)
  end

  # No job can use a private source once the last one that read it has left it.
  defp forget(scheduler, claim) do
    {value, scheduler} = pop_claim(scheduler, claim)

    case value && scheduler.representations[value.representation] do
      %{status: :private} -> note_unused(scheduler, value.representation)
      _ -> scheduler
    end
  end

  # A job has ended, or has left the representation for another one.
  defp note_unused(scheduler, id) do
    case scheduler.representations[id] do
      %{source: %{}} -> %{scheduler | unused: Ring.put(scheduler.unused, id)}
      _ -> scheduler
    end
  end

  defp in_memory?(scheduler, id),
    do: match?(%{source: %{receipt: _}}, scheduler.representations[id])

  # The sources that a job has used, the one whose last use is the oldest first.
  defp used(scheduler, id),
    do: %{scheduler | sources: scheduler.sources |> Ring.delete(id) |> Ring.put(id)}

  @doc """
  Takes one representation whose source may have no use any more. Answers whether
  nothing can use it: no job can use a private one, and only a later job one whose
  jobs a limit ended, because their work did not fit. A new root interprets the
  response of a failed job again.
  """
  def take_unused(scheduler) do
    case Ring.take(scheduler.unused) do
      :empty ->
        :empty

      {:ok, id, unused} ->
        scheduler = %{scheduler | unused: unused}
        {:ok, id, unused?(scheduler, id, scheduler.representations[id]), scheduler}
    end
  end

  defp unused?(scheduler, id, %{status: :private, source: %{}} = value),
    do: not kept?(scheduler, value, value.owner) and not claimed?(scheduler, id)

  defp unused?(scheduler, id, %{status: :ready, source: %{receipt: _}, retained?: false}),
    do: ended?(scheduler, id, [:limited, :cancelled])

  defp unused?(_scheduler, _id, _value), do: false

  @doc "Takes the representation whose source was used the longest time ago."
  def take_oldest_source(scheduler) do
    with {:ok, id, sources} <- Ring.take(scheduler.sources),
         do: {:ok, id, %{scheduler | sources: sources}}
  end

  @doc "Puts back what `take_oldest_source/1` took, as the last one."
  def keep_source(scheduler, id), do: used(scheduler, id)

  @doc """
  Whether no job that has been admitted can use the source of a representation, but
  for one that gave way and can send its request again.
  """
  def idle_source?(scheduler, id) do
    yielded?(scheduler, id) or
      ended?(scheduler, id, [:succeeded, :failed, :rejected, :limited, :cancelled])
  end

  @doc "Whether only one job can use the source, and that gave way."
  def yielded?(scheduler, id), do: match?([_], yielders(scheduler, id))

  # The unfinished jobs of a representation, when all of them gave way, and none has
  # begun again.
  defp yielders(scheduler, id) do
    %{owner: owner, sharers: sharers} = scheduler.representations[id]
    jobs = Enum.filter([owner | sharers], &(user(scheduler, id, &1) == :unfinished))

    if Enum.all?(jobs, &(&1 in scheduler.yielded)),
      do: Enum.uniq(jobs),
      else: []
  end

  @doc """
  Forgets the source of a representation, and returns it. With `staged`, what a
  later job needs to read it from the run's archive stage is kept instead of it.
  Otherwise a later job sends its own request. The request keeps its identity, so
  what has been done for it is not done again.
  """
  def evict_source(scheduler, id, staged \\ nil) do
    %{source: source} = value = scheduler.representations[id]
    yielders = yielders(scheduler, id)
    sharers = Enum.filter(value.sharers, &(user(scheduler, id, &1) == :unfinished))
    value = %{value | sharers: sharers} |> evicted(staged) |> reown(yielders)

    {source,
     %{
       scheduler
       | kept: MapSet.delete(scheduler.kept, value.owner),
         representations: Map.put(scheduler.representations, id, value),
         sources: Ring.delete(scheduler.sources, id)
     }}
  end

  defp reown(%{status: :vacant} = value, [job]),
    do: %{value | status: :pending, owner: job, sharers: List.delete(value.sharers, job)}

  defp reown(value, _yielders), do: value

  defp evicted(%{status: :private} = value, _staged), do: %{value | source: nil}

  defp evicted(%{source: source} = value, %{} = staged),
    do: %{value | source: %{staged: staged, reuse: source.reuse}}

  defp evicted(value, nil) do
    %{
      value
      | status: :vacant,
        source: nil,
        evicted?: true,
        retained?: false,
        attempted?: false,
        terminal_reuse: nil,
        terminal_outcome: nil
    }
  end

  defp drop_sharer(scheduler, rep_id, job_id) do
    case scheduler.representations[rep_id] do
      %{sharers: []} ->
        scheduler

      %{sharers: sharers} = value ->
        %{
          scheduler
          | representations:
              Map.put(scheduler.representations, rep_id, %{
                value
                | sharers: List.delete(sharers, job_id)
              })
        }

      nil ->
        scheduler
    end
  end

  defp note_terminal_sharer(scheduler, rep_id, job_id, outcome) do
    case scheduler.representations[rep_id] do
      nil ->
        scheduler

      %{owner: ^job_id} ->
        scheduler

      value ->
        retained? = value.retained? or outcome.status in [:succeeded, :failed, :rejected]

        sharers =
          case value.sharers do
            [] -> []
            list -> List.delete(list, job_id)
          end

        %{
          scheduler
          | representations:
              Map.put(scheduler.representations, rep_id, %{
                value
                | retained?: retained?,
                  sharers: sharers
              })
        }
    end
  end

  defp ended?(scheduler, id, endings) do
    case scheduler.representations[id] do
      %{owner: owner, sharers: sharers} ->
        Enum.all?([owner | sharers], &(user(scheduler, id, &1) in [nil | endings])) and
          not claimed?(scheduler, id)

      nil ->
        false
    end
  end

  defp claimed?(scheduler, id), do: is_map_key(scheduler.claimed_representations, id)

  # How a job that can use the representation has ended. `nil` when it cannot use it.
  defp user(scheduler, id, job) do
    case scheduler.frontier.jobs[job] do
      %{job: %{representation_id: ^id}, outcome: nil} -> :unfinished
      %{job: %{representation_id: ^id}, outcome: %{status: status}} -> status
      _ -> nil
    end
  end

  def release(scheduler, claim) do
    case scheduler.claims[claim] do
      nil ->
        scheduler

      value ->
        case Frontier.release(scheduler.frontier, claim) do
          {:ok, frontier} ->
            release_claim(scheduler, claim, value, frontier)

          {:stale, frontier} ->
            forget(%{scheduler | frontier: frontier}, claim)
        end
    end
  end

  defp release_claim(scheduler, claim, value, frontier) do
    scheduler = forget(%{scheduler | frontier: frontier}, claim)

    scheduler =
      case scheduler.representations[value.representation] do
        %{owner: owner, status: :pending} = representation when owner == value.job ->
          %{
            scheduler
            | representations:
                Map.put(scheduler.representations, value.representation, %{
                  representation
                  | attempted?: true
                })
          }

        _ ->
          scheduler
      end

    scheduler
    |> observe_terminal(value.job, :local)
    |> schedule(value.run)
  end

  def maintenance(scheduler, batch), do: maintain(scheduler, batch, 0)
  defp maintain(scheduler, 0, count), do: {:more, count, scheduler}

  defp maintain(scheduler, remaining, count) do
    case Ring.take(scheduler.outcomes) do
      {:ok, representation, ring} ->
        maintain_outcome(scheduler, representation, ring, remaining, count)

      :empty ->
        maintain_run(scheduler, remaining, count)
    end
  end

  defp maintain_run(scheduler, remaining, count) do
    case Ring.take(scheduler.maintenance) do
      :empty ->
        {:done, count, scheduler}

      {:ok, key, ring} ->
        scheduler = %{scheduler | maintenance: ring}
        {status, _, frontier} = Frontier.maintain_batch(scheduler.frontier, key, 1)
        {settled, ids, frontier} = Frontier.settle_batch(frontier, key, 1)

        scheduler =
          Enum.reduce(ids, %{scheduler | frontier: frontier}, &observe_terminal(&2, &1))

        scheduler =
          if status == :more or settled == :more,
            do: schedule(scheduler, key),
            else: scheduler

        maintain(scheduler, remaining - 1, count + 1)
    end
  end

  defp maintain_outcome(scheduler, representation, ring, remaining, count) do
    scheduler = %{scheduler | outcomes: ring}
    value = scheduler.representations[representation]

    case if(value, do: Ring.take(value.waiting), else: :empty) do
      :empty ->
        maintain(scheduler, remaining - 1, count + 1)

      {:ok, id, waiting} ->
        result =
          case value.status do
            :private -> {:ok, scheduler.frontier}
            _ -> Frontier.resume(scheduler.frontier, id)
          end

        frontier = elem(result, tuple_size(result) - 1)

        live? =
          match?({:ok, _}, result) and
            match?(%{outcome: nil}, frontier.jobs[id]) and
            not frontier.runs[Frontier.run_key(frontier.jobs[id].job)].retired?

        transferred? = value.status == :vacant and live?

        value =
          if transferred?,
            do: %{
              value
              | owner: id,
                status: :pending,
                waiting: waiting,
                sharers: List.delete(value.sharers, id)
            },
            else: %{value | waiting: waiting}

        scheduler = %{
          scheduler
          | frontier: frontier,
            representations: Map.put(scheduler.representations, representation, value),
            outcomes: if(transferred?, do: ring, else: Ring.put(ring, representation)),
            forks:
              if(value.status == :private and live?,
                do: Ring.put(scheduler.forks, id),
                else: scheduler.forks
              )
        }

        maintain(scheduler, remaining - 1, count + 1)
    end
  end

  defp wake_waiters(outcomes, representation, %{status: status})
       when status in [:private, :vacant],
       do: Ring.put(outcomes, representation)

  defp wake_waiters(outcomes, _representation, _value), do: outcomes

  defp schedule(scheduler, key),
    do: %{scheduler | maintenance: Ring.put(scheduler.maintenance, key)}

  defp interpretation(opts), do: Crawler.Options.strip_interpretation(opts)
end

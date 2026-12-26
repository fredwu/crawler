defmodule Crawler.Frontier.ChargeTest do
  use ExUnit.Case, async: true

  alias Crawler.Frontier
  alias Crawler.Frontier.Sharing
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.Job
  alias Crawler.Job.Identity
  alias Crawler.Options
  alias Crawler.Store.Scheduler
  alias Crawler.Store.Server.Completion

  setup do
    scope = make_ref()
    %{scope: scope, generation: {make_ref(), scope, make_ref()}}
  end

  # With a step of the caller, the page of a job is known by a copy of its request identity.
  def own_step(request), do: Req.Request.append_request_steps(request, own: & &1)

  for {name, own?} <- [{"waiting job", false}, {"waiting job with a step of the caller", true}] do
    test "a #{name} is charged at least what the frontier and the scheduler keep", c do
      options = if unquote(own?), do: [plugins: [&__MODULE__.own_step/1]], else: []
      assert_waiting_charged(Map.put(c, :req_options, options))
    end
  end

  defp assert_waiting_charged(c) do
    for count <- [1, 64, 512] do
      before = admit(Scheduler.new(), c, 1..count)
      state = admit(before, c, (count + 1)..(count + 32))
      kept = size(state) - size(before)
      charged = Frontier.bytes(state.frontier)
      previous = Frontier.bytes(before.frontier)

      assert charged.metadata + charged.payload - previous.metadata - previous.payload >= kept
    end
  end

  test "a settled job is charged at least what the frontier and the scheduler keep", c do
    key = {c.scope, c.generation}
    before = settle(admit(Scheduler.new(), c, 1..64), key)
    state = settle(admit(Scheduler.new(), c, 1..96), key)

    charged = Frontier.bytes(state.frontier).metadata - Frontier.bytes(before.frontier).metadata
    assert Frontier.bytes(state.frontier).payload == 0
    assert charged >= size(state) - size(before)
  end

  test "a running job is charged at least what the frontier and the scheduler keep", c do
    before = run_all(admit(Scheduler.new(), c, 1..64))
    state = run_all(admit(Scheduler.new(), c, 1..96))
    charged = bytes(state) - bytes(before)
    assert charged >= size(state) - size(before)
  end

  @many %{
    max_pending: 20_000,
    max_frontier_bytes: 1_000_000_000,
    max_retained_bytes: 1_000_000_000
  }

  # The representation lists each job that can use it besides its owner.
  for count <- [1, 100, 10_000] do
    test "#{count} jobs that share a representation are charged for their places in it", c do
      {_opts, prepared} = request(c, 0)
      scheduler = %{Scheduler.new() | frontier: Frontier.new(@many)}
      owner = sharers(scheduler, c, prepared, 0..0)
      state = sharers(owner, c, prepared, 1..unquote(count))
      assert [{id, %{sharers: sharers}}] = Map.to_list(state.representations)
      assert length(sharers) == unquote(count)
      assert bytes(state) - bytes(owner) >= shared_size(state) - shared_size(owner)

      without = put_in(state.representations[id].sharers, [])
      places = shared_size(state) - shared_size(without)
      assert places <= unquote(count) * Sharing.sharer_bytes()
    end
  end

  test "each representation that a job moves to is charged for its place in it", c do
    c = Map.put(c, :proof, make_ref())
    state = admit(Scheduler.new(), c, 1..2)
    [one, two] = Map.keys(state.frontier.jobs)
    charge = & &1.frontier.jobs[two].charge.metadata

    Enum.reduce(1..20, state, fn _, state ->
      id = state.frontier.jobs[one].job.representation_id
      {_run, identity} = state.frontier.jobs[one].representation_key
      {:ok, frontier} = Frontier.wait(state.frontier, two, :fork)
      {opts, prepared} = request(c, 2)

      {:ok, %{representation_id: ^id}, next} =
        Frontier.rebind(
          frontier,
          two,
          %Identity{representation: identity, interpretation: {"https://charge.test/two", %{}}},
          opts,
          prepared,
          0
        )

      {:ok, next} = Frontier.resume(next, two)
      next = %{state | frontier: next}
      assert charge.(next) >= charge.(state) + Sharing.sharer_bytes()
      next
    end)
  end

  test "five thousand waiting pages of an archive crawl fit the default frontier", c do
    c = Map.put(c, :proof, make_ref())
    limits = %{max_pending: 5_000}
    state = %{Scheduler.new() | frontier: Frontier.new(limits)}
    assert state.frontier.limits.max_frontier_bytes == 16_777_216

    path = String.duplicate("/some/longer/path", 4)
    page = &%{url: "https://charge.test#{path}/page-#{&1}", cookie_site: referrer(&1)}

    state =
      Enum.reduce(1..5_000, state, fn n, state ->
        {opts, prepared} = request(c, n, Map.merge(limits, page.(n)))
        {:accepted, _target, state} = Scheduler.admit(state, opts, prepared, :fetch)
        state
      end)

    assert Frontier.pending(state.frontier, {c.scope, c.generation}) == 5_000
    assert charged(state) <= 16_777_216
    assert length(run(state, c).copies) <= 3
    assert length(run(state, c).requests) == 1
  end

  describe "the copy of the options that jobs have in common" do
    setup do
      %{proof: make_ref()}
    end

    test "is charged once, and released when the last job ends", c do
      state = admit(Scheduler.new(), c, 1..40)
      assert [{_id, {opts, _request}, copied, 40}] = run(state, c).copies
      assert copied >= 8 * :erts_debug.flat_size(opts)
      assert payload(state) == copied + own_payload(state)
      assert own_payload(state) < 40 * 1_024

      state = run_all(state)
      {[last | rest], _} = Enum.split(Map.keys(state.claims), 40)
      state = Enum.reduce(rest, state, &finish(&2, &1))
      assert [{_id, _term, ^copied, 1}] = run(state, c).copies
      assert payload(state) == copied + own_payload(state)

      state = finish(state, last)
      assert run(state, c).copies == []
      assert payload(state) == 0
      assert state.frontier.active_metadata_bytes == 0
      assert run(state, c).payload_bytes == 0
    end

    test "is released when the run is cancelled", c do
      state = settle(admit(Scheduler.new(), c, 1..8), {c.scope, c.generation})
      assert run(state, c).copies == []
      assert payload(state) == 0

      {:done, _count, frontier} =
        Frontier.dispose_batch(state.frontier, {c.scope, c.generation})

      assert Frontier.bytes(frontier) == %{metadata: 0, payload: 0}
    end

    test "is released when the queue is retired", c do
      state = admit(Scheduler.new(), c, 1..8)
      {token, frontier} = Frontier.retire_queue(state.frontier, self())
      {:done, [], _ids, frontier} = Frontier.retire_queue_batch(frontier, token)
      assert run(%{frontier: frontier}, c).copies == []
      assert Frontier.bytes(frontier).payload == 0
    end

    test "belongs to one run of one scope", c do
      scope = make_ref()
      other = %{c | scope: scope, generation: {make_ref(), scope, make_ref()}}
      next = %{c | generation: {make_ref(), c.scope, make_ref()}}

      state = Scheduler.new() |> admit(c, 1..4) |> admit(other, 1..4) |> admit(next, 1..4)
      for run <- [c, other, next], do: assert([{_, _, _, 4}] = run(state, run).copies)

      state = settle(state, {c.scope, c.generation})
      assert run(state, c).copies == []
      for run <- [other, next], do: assert([{_, _, _, 4}] = run(state, run).copies)
      assert payload(state) == run(state, other).payload_bytes + run(state, next).payload_bytes
    end

    test "survives each new attempt with the same charge", c do
      state = admit(Scheduler.new(), c, 1..4)

      for target <- Map.keys(state.frontier.jobs) do
        before = Job.options(state.frontier.jobs[target].job)
        proof = make_ref()
        again = again(state, target, proof)
        assert Job.options(again.frontier.jobs[target].job) == %{before | cookie_proof: proof}

        last = Enum.reduce(1..20, again, fn _, state -> again(state, target, proof) end)
        assert payload(last) == payload(again)
        assert [{_, _, _, 4}] = run(last, c).copies
        assert size(last) <= size(again) + 1_024

        settled = settle(last, {c.scope, c.generation})
        assert run(settled, c).copies == []
        assert payload(settled) == 0
      end
    end

    test "gives each job its own options and its own redirect rule", c do
      requests =
        for n <- 1..6 do
          extra = if rem(n, 2) == 0, do: %{reference_tag: "a", depth: n}, else: %{}
          request(c, n, extra)
        end

      state =
        Enum.reduce(requests, Scheduler.new(), fn {opts, prepared}, state ->
          {:accepted, _target, state} = Scheduler.admit(state, opts, prepared, :fetch)
          state
        end)

      for {opts, prepared} <- requests do
        logical = Crawler.URL.canonical(opts.url)
        records = Map.values(state.frontier.jobs)
        %{job: job} = Enum.find(records, &(&1.job.logical_key == logical))
        assert Job.options(job) === opts
        for {key, value} <- opts, do: assert(Job.option(job, key) === value)
        assert Job.option(job, :missing, :default) == :default

        claimed = Completion.claimed_options(state, job, make_ref(), :fetch).prepared_request
        assert claimed == prepared
      end
    end

    test "is not used by a job that differs in most of its bytes", c do
      [one, two] = for n <- 1..2, do: %{req_options: [headers: [{"x-#{n}", big(n)}]]}
      {opts, prepared} = request(c, 1, one)
      {:accepted, _, state} = Scheduler.admit(Scheduler.new(), opts, prepared, :fetch)
      {opts, prepared} = request(c, 2, two)
      {:accepted, target, state} = Scheduler.admit(state, opts, prepared, :fetch)
      assert [{_, _, _, 1}, {_, _, _, 1}] = run(state, c).copies
      assert Job.options(state.frontier.jobs[target].job) === opts
    end
  end

  test "the jobs of a run hold one interpretation context, which the run pays", c do
    key = {c.scope, c.generation}
    context = Map.new(1..60, &{&1, "value #{&1}"})
    metadata = &Frontier.bytes(&1).metadata

    {first, one} = admit_job(Frontier.new(), c, 1, context)
    {second, two} = admit_job(one, c, 2, copy(context))
    {other, three} = admit_job(two, c, 3, Map.put(context, 1, "other"))

    charge = &three.jobs[&1.id].charge.metadata
    assert charge.(first) == charge.(second)
    assert metadata.(one) - charge.(first) >= 8 * :erts_debug.flat_size(context)
    assert metadata.(two) - metadata.(one) == charge.(second)
    assert metadata.(three) - metadata.(two) > charge.(other)

    held = three.runs[key].contexts
    assert map_size(held) == 2

    {_key, _representation, {_url, shared, _own}, _kind} =
      three.jobs[second.id].identity_key

    assert :erts_debug.same(shared, elem(held[context], 0))
  end

  @own [
    :style_group,
    :css_revision,
    :document_url,
    :document_base,
    :worker_base,
    :referrer_url,
    :json_span
  ]

  test "jobs that differ in an option of their own share a context, and are separate jobs", c do
    key = {c.scope, c.generation}
    context = Map.new(1..60, &{&1, "value #{&1}"})
    representation = make_ref()
    admit = &admit_to(&1, c, "https://charge.test/one", representation, &2)
    {:accepted, _job, one} = admit.(Frontier.new(), context)

    {_, state} =
      for option <- @own, value <- [1, "https://charge.test/two"], reduce: {1, one} do
        {count, state} ->
          own = Map.put(context, option, value)
          assert {:accepted, job, next} = admit.(state, own)
          assert {:existing, id, ^next} = admit.(next, copy(own))
          assert id == job.id
          assert map_size(next.jobs) == count + 1
          assert Map.keys(next.runs[key].contexts) == [context]

          kept = &(8 * :erts_debug.size_shared(&1))
          assert bytes_of(next) - bytes_of(state) >= kept.(next) - kept.(state)
          {count + 1, next}
      end

    # An option that is not there is not one that is nil.
    assert {:accepted, _job, _state} = admit.(state, Map.put(context, :referrer_url, nil))
  end

  test "a page that is visited at a smaller depth each time is charged for each visit", c do
    context = Map.new(1..60, &{&1, "value #{&1}"})
    representation = make_ref()
    admit = &admit_to(&1, c, "https://charge.test/one", representation, &2)
    {:accepted, _job, first} = admit.(Frontier.new(), Map.put(context, :depth, 100))
    kept = &(8 * :erts_debug.size_shared(&1))

    last =
      Enum.reduce(99..1//-1, first, fn depth, state ->
        {:accepted, _job, state} = admit.(state, Map.put(context, :depth, depth))
        state
      end)

    assert bytes_of(last) - bytes_of(first) >= kept.(last) - kept.(first)
  end

  test "a waiting job that shallower visits bring up is charged at least what is kept", c do
    c = Map.put(c, :proof, make_ref())
    before = bring_up(admit(Scheduler.new(), c, 1..64), c, 1..64)
    state = bring_up(admit(Scheduler.new(), c, 1..96), c, 1..96)
    assert map_size(state.frontier.jobs) == 96
    assert bytes(state) - bytes(before) >= size(state) - size(before)
  end

  test "a job is charged for the options of its own", c do
    context = Map.new(1..60, &{&1, "value #{&1}"})
    own = Map.new(@own, &{&1, String.duplicate("long option #{&1} ", 8)})
    {:accepted, plain, one} = admit_to(Frontier.new(), c, "https://a.test/", make_ref(), context)
    with_own = Map.merge(context, own)
    {:accepted, job, two} = admit_to(one, c, "https://b.test/", make_ref(), with_own)

    charge = &two.jobs[&1.id].charge.metadata
    assert charge.(job) - charge.(plain) >= 8 * :erts_debug.flat_size(own)
  end

  defp bytes_of(frontier), do: Frontier.bytes(frontier).metadata

  defp admit_to(state, c, url, representation, context) do
    job = Job.new(:fetch, {c.scope, c.generation, self()}, %{logical_key: url, opts: %{}})
    identity = %Identity{representation: representation, interpretation: {url, context}}
    Frontier.admit(state, job, identity, %{metadata: 0, payload: 0})
  end

  test "a context stays charged until its run forgets it", c do
    key = {c.scope, c.generation}
    context = Map.new(1..60, &{&1, "value #{&1}"})
    {_first, state} = admit_job(Frontier.new(), c, 1, context)
    {_second, state} = admit_job(state, c, 2, context)
    held = state.runs[key].context_bytes
    assert held >= 8 * :erts_debug.flat_size(context)

    {:retired, state} = Frontier.retire_run(state, key)
    state = settle_all(state, key)
    assert forget_all(state, key, held) == 0
  end

  test "a context counts as active only while a job that uses it is", c do
    key = {c.scope, c.generation}
    context = Map.new(1..60, &{&1, "value #{&1}"})
    active = &{&1.active_metadata_bytes, &1.runs[key].active_metadata_bytes}

    {first, one} = admit_job(Frontier.new(), c, 1, context)
    {one_active, _} = active.(one)
    {second, two} = admit_job(one, c, 2, context)
    held = two.runs[key].context_bytes

    half = two |> settle_job(first) |> settle_job(second)
    assert active.(half) == {0, 0}
    assert half.runs[key].context_bytes == held
    assert held > 4_000

    # The run still keeps the context, so the job that uses it again adds no bytes.
    {third, again} = admit_job(half, c, 3, context)
    charge = again.jobs[third.id].charge.metadata
    assert active.(again) == {one_active, one_active}
    assert Frontier.bytes(again).metadata == Frontier.bytes(half).metadata + charge
  end

  test "one of two jobs that end leaves their context active", c do
    context = Map.new(1..60, &{&1, "value #{&1}"})
    {_first, one} = admit_job(Frontier.new(), c, 1, context)
    {second, two} = admit_job(one, c, 2, context)
    assert settle_job(two, second).active_metadata_bytes == one.active_metadata_bytes
  end

  test "a settled context leaves the frontier budget to the next job", c do
    key = {c.scope, c.generation}
    state = Frontier.new(%{max_frontier_bytes: 24_000})

    final =
      Enum.reduce(1..5, state, fn n, state ->
        context = Map.new(1..60, &{&1, "value #{n} #{&1}"})
        {job, state} = admit_job(state, c, n, context)
        settle_job(state, job)
      end)

    assert map_size(final.runs[key].contexts) == 5
  end

  test "a job that changes its context moves the charge with it", c do
    key = {c.scope, c.generation}
    [one, two] = for n <- 1..2, do: Map.new(1..(60 * n), &{&1, "value #{&1}"})
    {job, state} = admit_job(Frontier.new(), c, 1, one)
    before = state.runs[key]
    {:ok, state} = Frontier.wait(state, job.id, make_ref())

    identity = %Identity{representation: make_ref(), interpretation: {"https://x.test/", two}}
    {:ok, _job, state} = Frontier.rebind(state, job.id, identity, %{})
    run = state.runs[key]

    assert run.context_bytes > 2 * before.context_bytes

    assert run.active_metadata_bytes ==
             state.jobs[job.id].charge.metadata + elem(run.contexts[two], 1)

    assert state.active_metadata_bytes == run.active_metadata_bytes
    assert elem(run.contexts[one], 2) == 0
  end

  defp settle_job(state, job) do
    {:ok, claim, _job, state} = Frontier.claim_target(state, job.id)
    {:ok, state} = Frontier.complete(state, claim, Crawler.Job.Outcome.new(:succeeded))
    {:ok, state} = Frontier.release(state, claim)
    state
  end

  # Disposes of the run one step at a time and returns what is charged after it.
  defp forget_all(state, key, held) do
    case Frontier.dispose_batch(state, key, 1) do
      {:more, _count, state} ->
        if Map.has_key?(state.runs, key), do: assert(Frontier.bytes(state).metadata >= held)
        forget_all(state, key, held)

      {:done, _count, state} ->
        refute Map.has_key?(state.runs, key)
        Frontier.bytes(state).metadata + state.active_metadata_bytes
    end
  end

  defp again(state, target, proof) do
    {:ok, frontier} = Frontier.wait(state.frontier, target, :fork)
    Scheduler.reattempt(%{state | frontier: frontier}, target, proof)
  end

  defp run_all(state) do
    case Scheduler.checkout(state, self()) do
      {:ok, _claim, _mode, _job, state} -> run_all(state)
      {:maintenance, state} -> run_all(state)
      :empty -> state
    end
  end

  defp finish(state, claim) do
    {:ok, state} =
      Scheduler.complete(state, claim, Crawler.Job.Outcome.new(:succeeded), :completion)

    Scheduler.release(state, claim)
  end

  defp run(state, c), do: state.frontier.runs[{c.scope, c.generation}]
  defp payload(state), do: Frontier.bytes(state.frontier).payload
  defp charged(state), do: state.frontier.active_metadata_bytes + state.frontier.payload_bytes

  defp bytes(state) do
    bytes = Frontier.bytes(state.frontier)
    bytes.metadata + bytes.payload
  end

  defp own_payload(state),
    do: state.frontier.jobs |> Map.values() |> Enum.map(& &1.charge.payload) |> Enum.sum()

  defp referrer(n), do: "https://charge.test/hub/page-#{div(n, 50)}"
  defp big(n), do: String.duplicate("#{n}", 40_000)

  # Jobs of one request that interpret its response as different pages.
  defp sharers(state, c, prepared, range) do
    {opts, _prepared} = request(c, 0)

    Enum.reduce(range, state, fn n, state ->
      url = "https://charge.test/shared/#{n}"
      opts = opts |> Map.merge(@many) |> Map.put(:url, url) |> copy()
      {:accepted, _target, state} = Scheduler.admit(state, opts, copy(prepared), :fetch)
      state
    end)
  end

  defp shared_size(state), do: 8 * :erts_debug.size_shared(state)

  # Each job comes in its own message, so jobs share nothing.
  defp admit(state, c, range) do
    Enum.reduce(range, state, fn n, state ->
      {opts, prepared} = request(c, n)
      {:accepted, _target, state} = Scheduler.admit(state, opts, prepared, :fetch)
      state
    end)
  end

  # Each page is visited again at three smaller depths.
  defp bring_up(state, c, range) do
    for n <- range, depth <- -1..-3//-1, reduce: state do
      state ->
        {opts, prepared} = request(c, n, %{depth: depth})
        {:existing, id, state} = Scheduler.admit(state, opts, prepared, :fetch)
        assert Job.option(state.frontier.jobs[id].job, :depth) == depth
        state
    end
  end

  defp request(c, n, extra \\ %{}) do
    opts =
      %{
        scope: c.scope,
        generation: c.generation,
        queue: self(),
        url: "https://charge.test/some/longer/path/to/page-#{n}",
        site: "https://charge.test/",
        save_to: "/Users/someone/archives/charge",
        cookie_proof: c[:proof],
        req_options: c[:req_options] || []
      }
      |> Map.merge(extra)
      |> Options.assign_defaults()

    {:ok, prepared} = Crawler.Fetcher.Requester.prepare(Map.drop(opts, [:scope, :generation]))
    copy({opts, PreparedRequest.bind_cookie_proof(prepared, opts.cookie_proof || make_ref())})
  end

  defp admit_job(state, c, n, context) do
    url = "https://charge.test/#{n}"

    job =
      Job.new(:fetch, {c.scope, c.generation, self()}, %{logical_key: url, opts: %{}})

    identity = %Identity{representation: make_ref(), interpretation: {url, context}}

    {:accepted, job, state} =
      Frontier.admit(state, job, identity, %{metadata: 0, payload: 0})

    {job, state}
  end

  defp settle(state, key) do
    {:retired, frontier} = Frontier.retire_run(state.frontier, key)
    %{state | frontier: settle_all(frontier, key)}
  end

  defp settle_all(frontier, key) do
    case Frontier.settle_batch(frontier, key) do
      {:more, _ids, frontier} -> settle_all(frontier, key)
      {:done, _ids, frontier} -> frontier
    end
  end

  defp size(state), do: 8 * :erts_debug.size(state)

  defp copy(term) do
    send(self(), {:copied, term})
    assert_receive {:copied, copied}
    copied
  end
end

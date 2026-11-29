defmodule Crawler.Fetcher.AnalysisShareTest do
  # Sync because it watches every reservation that the Store receives.
  use ExUnit.Case, async: false

  alias Crawler.Analysis.Budget
  alias Crawler.Execution
  alias Crawler.Fetcher
  alias Crawler.Store

  setup do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{scope: scope}
  end

  test "a small page reserves a small share of the analysis budget", c do
    assert {1, reserved} = fetch(c, ~s|<p><a href="/next">next</a></p>|, "text/html")
    assert length(reserved) >= 3
    assert Enum.all?(reserved, &(&1 < 300_000))
  end

  # An inline script has far more tokens than the share of a page allows.
  test "a page that outgrows its share is analyzed again with the whole budget", c do
    html = "<script>" <> String.duplicate("a;", 5_000) <> ~s|</script><a href="/next">next</a>|
    assert {1, [share, lexical, whole | _]} = fetch(c, html, "text/html")

    assert share == Budget.estimate(20_000_000, byte_size(html))
    assert lexical == share
    assert whole > 15_000_000
  end

  test "a script starts with a share that its tokens fit in", c do
    script = String.duplicate("a;", 2_000)

    assert {0, [_decode, lexical | rest]} =
             fetch(c, script, "text/javascript", %{html_tag: "script", assets: ["js"]})

    assert lexical == Budget.estimate(20_000_000, byte_size(script), :script)
    assert Enum.all?(rest, &(&1 <= lexical))
  end

  test "a limit that the whole budget does not lift is reported once it was tried", c do
    html = "<script>" <> String.duplicate("a;", 5_000) <> "</script>"

    assert {{:error, {:limit, _key}}, [_decode, lexical, whole]} =
             fetch(c, html, "text/html", %{max_analysis_bytes: 6_000_000})

    assert lexical == Budget.estimate(6_000_000, byte_size(html))
    assert whole > 5_000_000
  end

  for {name, seed} <- [empty: 0, used: 1_000_000] do
    test "work on a share leaves the budget that work on the whole leaves (#{name})" do
      limits = %{max_total_bytes: 20_000_000, max_facts: 10, max_regions: 10}
      limits = Map.merge(limits, %{max_occurrences: 10, max_edits: 10})
      {:ok, budget} = Budget.charge(Budget.new(limits), unquote(seed))

      work = fn budget, _attempt, restore ->
        with {:ok, budget} <- Budget.reserve(budget, 5_000),
             {:ok, budget} <- Budget.settle(budget, 5_000, 2_000),
             {:ok, budget} <- Budget.charge(budget, 700, facts: 3),
             do: {:ok, restore.(budget)}
      end

      assert {:ok, shared} = Budget.with_estimate(budget, 0, work)
      assert {:ok, ^shared} = work.(budget, 1, & &1)
    end
  end

  test "work that fails for another reason is not repeated" do
    limits = %{max_total_bytes: 20_000_000, max_facts: 10, max_regions: 10}
    budget = Budget.new(Map.merge(limits, %{max_occurrences: 10, max_edits: 10}))
    test = self()

    assert {:error, :invalid} =
             Budget.with_estimate(budget, 0, fn _budget, attempt, _restore ->
               send(test, {:attempt, attempt})
               {:error, :invalid}
             end)

    assert_received {:attempt, 1}
    refute_received {:attempt, 2}
  end

  defp fetch(c, body, type, options \\ %{}) do
    test = self()

    adapter = fn request ->
      {request, Req.Response.new(status: 200, headers: [{"content-type", type}], body: body)}
    end

    watch = fn
      nil, {:in, {:"$gen_call", {executor, _}, {:resources, _, ops, _}}}, _name ->
        for {:reserve_up_to, kind, bytes, _} <- ops, kind in [:analysis, :response] do
          send(test, {:reserved, executor, bytes})
        end

        nil

      nil, _event, _name ->
        nil
    end

    :ok = :sys.install(Store, {watch, nil})
    on_exit(fn -> :sys.remove(Store, watch) end)

    result =
      %{
        url: "https://share.test/page",
        scope: c.scope,
        html_tag: "a",
        respect_robots: false,
        max_body: 1_000_000,
        retries: 0,
        req_options: [adapter: adapter]
      }
      |> Map.merge(options)
      |> Crawler.Options.assign_defaults()
      |> Execution.run_job(fn owned ->
        send(test, {:executor, self()})

        case Fetcher.fetch(owned) do
          %Store.Page{interpretation: %{occurrences: occurrences}} -> length(occurrences)
          other -> other
        end
      end)

    :ok = :sys.remove(Store, watch)
    assert_received {:executor, executor}
    {result, received(executor)}
  end

  defp received(executor) do
    receive do
      {:reserved, ^executor, bytes} -> [bytes | received(executor)]
    after
      0 -> []
    end
  end
end

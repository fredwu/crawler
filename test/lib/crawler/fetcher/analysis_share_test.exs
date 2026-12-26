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
    assert Enum.all?(reserved, &(&1 < 600_000))
  end

  test "the references of a page have a share that its tokens give", c do
    html = String.duplicate("<p>some words <a href=x>here</a>", 30)
    assert {30, [_decode, tokens, tokens, references]} = fetch(c, html, "text/html")
    assert references > tokens

    text = String.duplicate("<p>some words of some other kind", 30)
    assert {0, [_decode, ^tokens, ^tokens, less]} = fetch(c, text, "text/html")
    assert less < references
  end

  # A page of styles only has far more tokens than the share of a page allows.
  test "a page that outgrows its share is analyzed again with a larger one", c do
    html = String.duplicate("<p style='color:red'>x</p>", 1_500)
    assert {_occurrences, [_decode, share, larger | _]} = fetch(c, html, "text/html")
    assert share == Budget.estimate(20_000_000, byte_size(html), :page)
    assert larger == 4 * share

    # The first may be content with less. Another one waits for all.
    assert [:reserve_up_to, :reserve_up_to, :reserve | _] = ops()
  end

  test "an image is decoded in no more than what that needs", c do
    assert {0, [decode]} = fetch(c, String.duplicate("x", 900_000), "image/png")
    assert decode == Budget.estimate(20_000_000, 900_000, :opaque)
    assert decode < 300_000
  end

  test "a script starts with a share that its tokens fit in", c do
    script = String.duplicate("a;", 2_000)

    assert {0, [_decode, lexical | rest]} =
             fetch(c, script, "text/javascript", %{html_tag: "script", assets: ["js"]})

    assert lexical == Budget.estimate(20_000_000, byte_size(script), :script)
    assert Enum.all?(rest, &(&1 <= 2 * lexical))
  end

  test "a limit that the whole budget does not lift is reported once it was tried", c do
    html = String.duplicate("<a href=x>", 1_500)

    assert {{:error, {:limit, :analysis_bytes}}, reserved} =
             fetch(c, html, "text/html", %{max_analysis_bytes: 2_000_000})

    assert List.last(reserved) > 1_500_000
    assert Enum.count(reserved, &(&1 == List.last(reserved))) == 1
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

  # No number of bytes lifts these, and a first attempt already waited for its credit.
  for reason <- [
        :invalid,
        {:limit, :lexical_facts},
        {:limit, :max_control_entries},
        {:limit, :max_retained_bytes}
      ] do
    @tag reason: reason
    test "work that fails with #{inspect(reason)} is not repeated", %{reason: reason} do
      assert {attempts, {:error, ^reason}} = attempts(fn _ -> {:error, reason} end)
      assert [{1, _share}] = attempts
    end
  end

  test "work whose share was too small has four times as much, up to the whole budget" do
    assert {attempts, {:error, {:limit, :analysis_bytes}}} =
             attempts(fn _ -> {:error, {:limit, :analysis_bytes}} end)

    share = Budget.estimate(5_000_000, 0)
    assert attempts == [{1, share}, {2, 4 * share}, {3, 16 * share}, {4, 5_000_000}]
  end

  test "work that can have no more takes what it gets" do
    assert {attempts, :done} =
             attempts(fn
               1 -> {:error, {:limit, :analysis_bytes}}
               2 -> {:error, {:limit, :max_retained_bytes}}
               :last -> :done
             end)

    assert [{1, _}, {2, _}, {:last, 5_000_000}] = attempts
  end

  defp attempts(result) do
    limits = %{max_total_bytes: 5_000_000, max_facts: 10, max_regions: 10}
    budget = Budget.new(Map.merge(limits, %{max_occurrences: 10, max_edits: 10}))
    test = self()

    result =
      Budget.with_estimate(budget, 0, fn budget, attempt, _restore ->
        send(test, {:attempt, attempt, Budget.available(budget)})
        result.(attempt)
      end)

    {received_attempts(), result}
  end

  defp received_attempts do
    receive do
      {:attempt, attempt, share} -> [{attempt, share} | received_attempts()]
    after
      0 -> []
    end
  end

  defp fetch(c, body, type, options \\ %{}) do
    test = self()

    adapter = fn request ->
      {request, Req.Response.new(status: 200, headers: [{"content-type", type}], body: body)}
    end

    watch = fn
      nil, {:in, {:"$gen_call", {executor, _}, {:resources, _, ops, _}}}, _name ->
        for {op, kind, bytes, _} <- ops,
            kind == :analysis or {op, kind} == {:reserve_up_to, :response} do
          send(test, {:reserved, executor, bytes})
          send(test, {:op, executor, op})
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
    send(test, {:fetched, executor})
    {result, received(executor)}
  end

  defp ops do
    assert_received {:fetched, executor}
    ops(executor)
  end

  defp ops(executor) do
    receive do
      {:op, ^executor, op} -> [op | ops(executor)]
    after
      0 -> []
    end
  end

  defp received(executor) do
    receive do
      {:reserved, ^executor, bytes} -> [bytes | received(executor)]
    after
      0 -> []
    end
  end
end

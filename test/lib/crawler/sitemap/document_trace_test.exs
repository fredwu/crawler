defmodule Crawler.Sitemap.DocumentTraceTest do
  # Sync because these cases install VM-wide trace patterns.
  use ExUnit.Case, async: false
  alias Crawler.Analysis.Budget
  alias Crawler.Deadline
  alias Crawler.Sitemap.Document

  def limits(overrides \\ %{}) do
    Map.merge(
      %{
        max_body: 10_485_760,
        max_control_entries: 50_000,
        max_control_token_bytes: 65_536,
        max_xml_depth: 256,
        max_control_tokens: 100_000,
        max_xml_attributes: 1_024,
        max_analysis_bytes: 20_000_000
      },
      overrides
    )
  end

  def parse(body, overrides \\ %{}),
    do: Document.parse(body, "https://example.test/maps/root.xml", limits(overrides))

  test "prose scanning checks the shared absolute deadline during scalar work" do
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        receive do
          :go ->
            body = "<rss><description>" <> String.duplicate("x", 4_096) <> "</description>"
            result = parse(body, %{deadline: Deadline.after_ms(5_000)})
            send(parent, {:finished, self(), result})

            receive do
              :stop -> :ok
            end
        end
      end)

    Code.ensure_loaded!(Deadline)
    assert :erlang.trace_pattern({Deadline, :check, 1}, true, []) == 1
    :erlang.trace(worker, true, [:call])

    try do
      send(worker, :go)
      assert_receive {:finished, ^worker, {:ok, _}}, 5_000
      delivered = :erlang.trace_delivered(worker)
      assert count_checks(worker, delivered, 0) >= 64
    after
      :erlang.trace(worker, false, [:call])
      :erlang.trace_pattern({Deadline, :check, 1}, false, [])
      send(worker, :stop)
    end

    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
  end

  defp count_checks(worker, delivered, count) do
    receive do
      {:trace, ^worker, :call, {Deadline, :check, [_deadline]}} ->
        count_checks(worker, delivered, count + 1)

      {:trace_delivered, ^worker, ^delivered} ->
        count
    after
      5_000 -> flunk("deadline trace did not finish")
    end
  end

  test "a frame reservation fails before base URL resolution begins" do
    body =
      ~s(<feed xml:base="https://example.test/news/"><entry><link href="post"/></entry></feed>)

    {result, checks, calls, _charges} = traced_parse(body, %{max_analysis_bytes: 50_000})
    assert result == {:error, {:limit, :max_analysis_bytes}}
    assert calls == 0
    assert Enum.all?(Enum.drop(checks, -1), fn {out, work, max} -> out + work <= max end)
    {out, work, max} = List.last(checks)
    assert out + work > max
  end

  defp traced_parse(body, overrides) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        receive do
          :go ->
            result = parse(body, overrides)
            send(parent, {:parsed, self(), result})

            receive do
              :stop -> :ok
            end
        end
      end)

    :erlang.trace_pattern({Budget, :capacity, 2}, true, [:local])
    :erlang.trace_pattern({Budget, :charge, 3}, true, [:local])
    :erlang.trace_pattern({Crawler.URL, :resolve_result, 3}, true, [:local])
    :erlang.trace(pid, true, [:call])

    try do
      send(pid, :go)
      assert_receive {:parsed, ^pid, result}, 120_000
      delivered = :erlang.trace_delivered(pid)
      {checks, charges} = collect_budget_checks(pid, delivered, [], [])
      {result, checks, count_received(pid, {Crawler.URL, :resolve_result}), charges}
    after
      :erlang.trace(pid, false, [:call])
      :erlang.trace_pattern({Budget, :capacity, 2}, false, [:local])
      :erlang.trace_pattern({Budget, :charge, 3}, false, [:local])
      :erlang.trace_pattern({Crawler.URL, :resolve_result, 3}, false, [:local])
      send(pid, :stop)

      receive do
        {:DOWN, ^monitor, :process, ^pid, :normal} -> :ok
      after
        5_000 ->
          Process.exit(pid, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 5_000
      end
    end
  end

  defp count_received(pid, {module, function} = call) do
    receive do
      {:trace, ^pid, :call, {^module, ^function, _args}} -> 1 + count_received(pid, call)
    after
      0 -> 0
    end
  end

  defp collect_budget_checks(pid, delivered, checks, charges) do
    receive do
      {:trace, ^pid, :call, {Budget, :capacity, [budget, bytes]}} ->
        collect_budget_checks(
          pid,
          delivered,
          [{budget.retained, budget.scratch + bytes, budget.limit} | checks],
          charges
        )

      {:trace, ^pid, :call, {Budget, :charge, [budget, bytes, _counts]}} ->
        collect_budget_checks(pid, delivered, checks, [{budget.retained, bytes} | charges])

      {:trace_delivered, ^pid, ^delivered} ->
        {Enum.reverse(checks), Enum.reverse(charges)}
    after
      5_000 -> flunk("analysis budget trace did not finish")
    end
  end

  test "Unicode host conversion uses the same residual document allowance" do
    host = String.duplicate("bücher.", 20) <> "example"
    body = ~s(<feed><entry><link href="https://#{host}/a"/></entry></feed>)
    assert {:ok, document} = parse(body)
    ascii = String.duplicate("xn--bcher-kva.", 20) <> "example"
    assert [%{url: url}] = Enum.to_list(Document.entries(document))
    assert url == "https://#{ascii}/a"

    :erlang.trace_pattern({Unicode.IDNA, :to_ascii, 2}, true, [:local])

    try do
      {result, checks, calls, _charges} = traced_parse(body, %{max_analysis_bytes: 200_000})
      assert result == {:error, {:limit, :max_analysis_bytes}}
      assert calls == 1
      refute_received {:trace, _pid, :call, {Unicode.IDNA, :to_ascii, _}}
      assert Enum.all?(Enum.drop(checks, -1), fn {out, work, max} -> out + work <= max end)
      {out, work, max} = List.last(checks)
      assert out + work > max
    after
      :erlang.trace_pattern({Unicode.IDNA, :to_ascii, 2}, false, [:local])
    end
  end
end

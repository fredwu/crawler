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
        max_xml_tokens: 100_000,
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
            body = "<description>" <> String.duplicate("x", 4_096) <> "</description>"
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
      assert count_checks(worker, delivered, 0) > 4_096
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

  @tag timeout: 180_000
  test "the confirmed long-base fixture rejects before exceeding the shared charge" do
    base = "https://example.test/" <> String.duplicate("a", 63_978) <> "/"

    body =
      ~s(<urlset xml:base="#{base}">) <>
        String.duplicate(~s(<n xml:base=".">), 250) <>
        String.duplicate("<url><loc>x</loc></url>", 150) <>
        String.duplicate("</n>", 250) <> "</urlset>"

    assert byte_size(body) == 72_479
    {result, checks, calls, _charges} = traced_parse(body, %{})
    assert result == {:error, {:limit, :max_analysis_bytes}}
    assert calls == 1
    assert length(checks) > calls
    {output, working, limit} = List.last(checks)
    assert output == 4_096
    assert output + working > limit
    assert limit == 20_000_000

    assert Enum.all?(Enum.drop(checks, -1), fn {output, working, limit} ->
             output + working <= limit and working >= 0
           end)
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

  test "output reservation carries the live URL result charge until copying completes" do
    body = ~s(<feed><entry><link href="a"/><link href="b"/></entry></feed>)
    {result, checks, calls, charges} = traced_parse(body, %{})
    assert {:ok, %{stats: stats}} = result
    assert calls == 2
    assert [{0, 4_096}, {first_live, first_charge}, {second_live, second_charge}] = charges
    assert first_live > 4_096
    assert second_live > 4_096 + first_charge
    assert stats.output_bytes == 4_096 + first_charge + second_charge
    assert stats.working_bytes == 0
    assert Enum.all?(checks, fn {out, work, max} -> out + work <= max end)
  end

  test "later URL reservations keep earlier output and active frames charged" do
    body =
      ~s(<feed xml:base="/blog/">) <>
        String.duplicate(~s(<n xml:base="./">), 16) <>
        "<entry>" <>
        String.duplicate(~s(<link href="post"/>), 500) <>
        "</entry>" <>
        String.duplicate("</n>", 16) <> "</feed>"

    {result, checks, calls, charges} = traced_parse(body, %{max_analysis_bytes: 400_000})
    assert result == {:error, {:limit, :max_analysis_bytes}}
    assert calls > 17 and calls < 517
    assert length(charges) > 2
    {out, work, max} = List.last(checks)
    assert out > 4_096
    assert work > 0
    assert out + work > max
    assert max == 400_000
    assert Enum.all?(Enum.drop(checks, -1), fn {out, work, max} -> out + work <= max end)
  end

  test "Unicode host conversion uses the same residual document allowance" do
    host = String.duplicate("bücher.", 20) <> "example"
    body = ~s(<feed><entry><link href="https://#{host}/a"/></entry></feed>)
    assert {:ok, %{entries: [entry], stats: stats}} = parse(body)
    ascii = String.duplicate("xn--bcher-kva.", 20) <> "example"
    assert entry.url == "https://#{ascii}/a"
    assert stats.working_bytes == 0
    assert stats.peak_analysis_bytes > 200_000
    assert {:ok, _} = parse(body, %{max_analysis_bytes: stats.peak_analysis_bytes})

    assert {:error, {:limit, :max_analysis_bytes}} =
             parse(body, %{max_analysis_bytes: stats.peak_analysis_bytes - 1})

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

defmodule Crawler.Store.ExpiredReturnTest do
  use ExUnit.Case, async: true

  import Crawler.TestHelpers, only: [wait: 1]

  alias Crawler.Execution
  alias Crawler.Store
  alias Crawler.Store.Page

  test "an expired suspended caller releases its queued Page only after result discard" do
    parent = self()
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    caller =
      spawn(fn ->
        result =
          Execution.run(
            %{scope: scope, prepared_request: :return_test, attempt_timeout: 100},
            fn opts ->
              result = page(opts)

              send(
                parent,
                {:return_executor, self(), result.credit.retained, opts.crawler_deadline}
              )

              receive do
                :deliver -> result
              end
            end
          )

        send(parent, {:returned, result, Process.info(self(), :messages)})
      end)

    assert_receive {:return_executor, executor, [receipt], deadline}
    assert :erlang.suspend_process(caller)

    try do
      send(executor, :deliver)

      wait(fn ->
        assert {:messages, [_ | _]} = Process.info(caller, :messages)
        refute Process.alive?(executor)
      end)

      Store.dispose_scope(scope)
      assert :sys.get_state(Store).resources.receipts[receipt].holders[caller]

      wait(fn ->
        assert Crawler.Deadline.check(deadline) == {:error, {:deadline, :attempt}}
      end)

      assert :sys.get_state(Store).resources.receipts[receipt].holders[caller]
    after
      if Process.alive?(caller), do: :erlang.resume_process(caller)
    end

    assert_receive {:returned, {:error, {:deadline, :attempt}}, {:messages, []}}

    wait(fn ->
      refute :sys.get_state(Store).resources.receipts[receipt]
      assert returns(caller) == []
    end)
  end

  defp returns(caller) do
    for {token, %{caller: ^caller}} <- :sys.get_state(Store).execution_returns, do: token
  end

  defp page(opts) do
    assert {:ok, receipt} = Store.reserve_resource(opts, :analysis, 1_024)
    assert :ok = Store.commit_resource(receipt, 1_024)

    %Page{
      body: :binary.copy("a", 1_024),
      opts: opts,
      credit: %{retained: [receipt], backing: [], reservation: opts.return_reservation}
    }
  end
end

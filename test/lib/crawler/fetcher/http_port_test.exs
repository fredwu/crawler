defmodule Crawler.Fetcher.HTTPPortTest do
  # Only one test at a time can trace a function.
  use Crawler.TestCase, async: false

  import Crawler.TraceHelpers

  alias Crawler.Fetcher.HTTPPort
  alias Crawler.Options
  alias Crawler.Store
  alias Crawler.Store.Protocol
  alias Crawler.StoreCookieHelpers

  test "a request reads the cookies of its run from the Store only when it has some" do
    scope = unique_scope("no-jar")
    url = "https://jar.test/"
    %{generation: generation} = Store.bind_run(Options.assign_defaults(%{scope: scope, url: url}))
    on_exit(fn -> Store.dispose_scope(scope) end)

    snapshot = fn expected ->
      calls_to(Protocol, :call, 3, fn ->
        HTTPPort.cookie_snapshot(scope, url, generation, %{}, expected)
      end)
    end

    assert {{:ok, nil, {proof, :cookie_proof_unproven}} = answer, 0} = snapshot.(:unbound)
    assert {{:ok, nil, {^proof, nil}}, 1} = snapshot.(proof)

    {:ok, nil, %{proof: ^proof, verdict: :unproven, effect: :unchanged}} =
      Store.cookie_snapshot(scope, url, generation, %{}, :unbound)

    assert answer == HTTPPort.cookie_snapshot(scope, url, generation, %{}, :unbound)

    :ok = StoreCookieHelpers.save_cookies(scope, url, ["id=1"], generation)
    assert {{:ok, "id=1", {changed, :cookie_proof_unproven}}, 1} = snapshot.(:unbound)
    assert changed != proof

    other = put_elem(generation, 2, make_ref())

    assert {:error, :stale} ==
             HTTPPort.cookie_snapshot(scope, url, other, %{}, :unbound)
  end
end

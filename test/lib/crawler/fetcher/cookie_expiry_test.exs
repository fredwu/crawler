defmodule Crawler.Fetcher.CookieExpiryTest do
  # Advances cookie expiry per scope so tests stay async-isolated without sleeping.
  use ExUnit.Case, async: true

  import Crawler.CookieHelpers
  import Crawler.TestHelpers, only: [unique_scope: 1, wait: 1]

  alias Crawler.Cookies.Jar
  alias Crawler.Fetcher.Requester
  alias Crawler.HTTP.PreparedRequest
  alias Crawler.HTTP.PreparedRequest.ReuseDisposition
  alias Crawler.Store
  alias Crawler.StoreCookieHelpers
  alias Crawler.StoreInspection

  defmodule Parser do
    def parse(%Crawler.Store.Page{} = page) do
      send(
        page.opts.representation_observer,
        {:interpreted, page.opts.javascript_goal, page.body}
      )

      {:ok, page}
    end

    def parse(_), do: :ok
  end

  test "a queued terminal replay validates redirect cookie expiry before settling" do
    scope = make_ref()
    queue = start_queue(scope)
    generation = Store.generation(scope)

    assert :ok =
             StoreCookieHelpers.save_cookies(
               scope,
               "https://representation.test/private",
               ["id=A; Path=/private; Secure; Max-Age=60"],
               generation
             )

    {:ok, calls} = Agent.start_link(fn -> [] end)

    plug =
      Crawler.StubPlug.new(fn conn ->
        cookie = List.first(Plug.Conn.get_req_header(conn, "cookie"))
        Agent.update(calls, &[{conn.request_path, cookie} | &1])
        conn = Plug.Conn.put_resp_header(conn, "content-type", "text/plain")

        if conn.request_path == "/expiry-start" do
          conn |> Plug.Conn.put_resp_header("location", "/private") |> Plug.Conn.resp(302, "")
        else
          Plug.Conn.resp(conn, if(cookie, do: 401, else: 200), cookie || "expired")
        end
      end)

    opts =
      Crawler.Options.assign_defaults(%{
        url: "https://representation.test/expiry-start",
        scope: scope,
        queue: queue,
        parser: Parser,
        store: Store,
        respect_robots: false,
        retries: 0,
        html_tag: "script",
        javascript_goal: :script,
        representation_observer: self(),
        max_body: 262_144,
        req_options: [plug: plug]
      })

    assert :ok = Crawler.QueueTicketHelpers.attach(queue, opts.max_queue_tickets)
    assert {:ok, prepared} = Requester.prepare(opts)
    assert {:ok, first} = Store.admit_job(opts, prepared, :fetch, :reference)

    wait(fn ->
      assert %{status: :rejected} = StoreInspection.target_outcome(first.target_handle)
    end)

    OPQ.pause(queue)
    assert {:paused, _, _} = OPQ.info(queue)

    assert {:ok, late} =
             Store.admit_job(
               Map.put(first, :javascript_goal, :module),
               prepared,
               :fetch,
               :reference
             )

    assert StoreInspection.target_outcome(late.target_handle) == nil
    expire_scope_cookies(scope, 120)
    OPQ.resume(queue)

    wait(fn ->
      assert %{status: :succeeded} = StoreInspection.target_outcome(late.target_handle)
    end)

    assert_receive {:interpreted, :module, "expired"}

    assert Agent.get(calls, &Enum.reverse/1) == [
             {"/expiry-start", nil},
             {"/private", "id=A"},
             {"/expiry-start", nil},
             {"/private", nil}
           ]

    assert %{status: :rejected} = StoreInspection.target_outcome(first.target_handle)

    wait(fn ->
      claims = :sys.get_state(Store).scheduler.claims
      assert StoreInspection.owned_by(claims, scope) == []
    end)
  end

  test "real expiration between the frozen first hop and redirect invalidates the admitted proof" do
    scope = unique_scope("cookie-expiry")
    on_exit(fn -> Store.dispose_scope(scope) end)

    name = {__MODULE__, make_ref()}

    Req.Test.stub(name, fn conn ->
      if conn.request_path == "/start-expiring" do
        expire_scope_cookies(scope, 120)
        conn |> Plug.Conn.put_resp_header("location", "/private") |> Plug.Conn.send_resp(302, "")
      else
        cookie = Enum.join(Plug.Conn.get_req_header(conn, "cookie"), "; ")
        Plug.Conn.send_resp(conn, 200, if(cookie == "", do: "none", else: cookie))
      end
    end)

    opts = %{
      scope: scope,
      generation: Store.generation(scope),
      url: "https://seed.test/start-expiring",
      site: "https://seed.test/",
      cookie_site: "https://seed.test/",
      reference_tag: "script",
      max_body: 262_144,
      req_options: [plug: {Req.Test, name}]
    }

    StoreCookieHelpers.save_cookies(
      opts.scope,
      opts.url,
      ["id=expires; Path=/private; Secure; Max-Age=60"],
      opts.generation
    )

    assert {:ok, prepared} = Requester.prepare(opts)
    assert {:ok, response} = Requester.send(prepared)
    assert response.body == "none"

    assert %ReuseDisposition{
             dependency: {:redirect_jar, proof},
             disposition: :private,
             reason: :cookie_state_changed
           } = PreparedRequest.reuse_disposition(response)

    assert proof == prepared.context.cookie_proof

    assert StoreCookieHelpers.cookie_header(
             opts.scope,
             "https://seed.test/private",
             opts.generation
           ) ==
             nil
  end

  defp start_queue(scope) do
    {:links, before_links} = Process.info(self(), :links)
    {:ok, queue} = OPQ.init(worker: Crawler.Dispatcher.Worker, workers: 2, timeout: 5_000)
    {:links, after_links} = Process.info(self(), :links)
    children = after_links -- before_links
    Enum.each(children, &Process.unlink/1)

    on_exit(fn ->
      Store.dispose_scope(scope)
      Enum.each(children, &Process.exit(&1, :kill))
    end)

    queue
  end

  defp expire_scope_cookies(scope, seconds) do
    :sys.replace_state(Store, fn state ->
      case Map.get(state.cookies, scope) do
        %Jar{} = jar ->
          %{state | cookies: Map.put(state.cookies, scope, shift_expiry(jar, -seconds))}

        _ ->
          state
      end
    end)
  end
end

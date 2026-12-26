defmodule Crawler.Example.GoogleSearchTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Crawler.Example.GoogleSearch
  alias Crawler.Example.GoogleSearch.Scraper
  alias Crawler.Example.GoogleSearch.UrlFilter
  alias Crawler.Store
  alias Crawler.Store.Page
  alias Crawler.StoreInspection

  setup do
    scope = make_ref()

    original =
      Enum.map(
        [
          :scope,
          :queue,
          :timeout,
          :req_options,
          :respect_robots,
          :allow_private_hosts,
          :allow_unpinned_transport
        ],
        &{&1, Application.fetch_env(:crawler, &1)}
      )

    existing_queues = queue_owners()
    existing_links = linked_pids(self())

    Application.put_env(:crawler, :scope, scope)
    Application.put_env(:crawler, :queue, nil)
    Application.put_env(:crawler, :timeout, :infinity)
    Application.put_env(:crawler, :respect_robots, false)

    on_exit(fn ->
      Enum.each(queue_owners() -- existing_queues, &Crawler.Queue.stop/1)
      Store.drop_scope(scope)

      Enum.each(original, fn
        {key, {:ok, value}} -> Application.put_env(:crawler, key, value)
        {key, :error} -> Application.delete_env(:crawler, key)
      end)
    end)

    %{scope: scope, existing_queues: existing_queues, existing_links: existing_links}
  end

  test "returns and prints scraped results, then releases owned resources", context do
    parent = self()

    Application.put_env(:crawler, :req_options,
      adapter: fn request ->
        send(parent, {:requested_host, request.url.host})
        refute Enum.any?(Req.Request.get_header(request, "user-agent"), &(&1 =~ "Firefox"))

        body =
          case {request.url.host, request.url.path} do
            {"www.google.com", "/search"} ->
              assert URI.decode_query(request.url.query)["q"] == "github web scrapers in Elixir"

              """
              <a href="https://github.com/fredwu/crawler">crawler</a>
              <a href="https://github.com.evil.test/project">fake GitHub</a>
              <a href="https://www.google.com.evil.test/search">fake Google</a>
              <a href="https://evil.test@github.com/project">credentials</a>
              """

            {"github.com", "/fredwu/crawler"} ->
              project_html("crawler", "A web crawler.")
          end

        response(request, body)
      end
    )

    expected = %{
      "crawler" => %{url: "https://github.com/fredwu/crawler", desc: "A web crawler."}
    }

    output = capture_io(fn -> assert GoogleSearch.run() == expected end)

    assert output == inspect(expected) <> "\n"
    assert_receive {:requested_host, "www.google.com"}
    assert_receive {:requested_host, "github.com"}
    refute_received {:requested_host, _host}
    assert_cleaned_up(context)
  end

  test "run_demo enforces its offline fixture adapter even when caller passes req_options",
       context do
    output =
      capture_io(fn ->
        results = GoogleSearch.run_demo(req_options: [receive_timeout: 1_000])
        assert Map.has_key?(results, "crawler")
      end)

    assert output =~ "crawler"
    assert_cleaned_up(context)
  end

  test "uses only modules that the documentation shows" do
    for example <- [GoogleSearch, Scraper, UrlFilter] do
      {_module, beam, _file} = :code.get_object_code(example)
      {:ok, {_module, [atoms: atoms]}} = :beam_lib.chunks(beam, [:atoms])

      for {_index, atom} <- atoms,
          String.starts_with?(Atom.to_string(atom), "Elixir.Crawler."),
          atom not in [example, GoogleSearch, Scraper, UrlFilter] do
        assert {:docs_v1, _, _, _, %{}, _, _} = Code.fetch_docs(atom), inspect(atom)
      end
    end
  end

  test "skips non-HTML and non-binary bodies cleanly", context do
    {:ok, agent} = Agent.start_link(fn -> %{} end)
    on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

    html = project_html("crawler", "A web crawler.")
    url = "https://github.com/fredwu/crawler"

    for {body, content_type} <- [
          {nil, "text/html"},
          {{:binary, <<1, 2, 3>>}, "text/html"},
          {html, nil},
          {html, "application/json"},
          {<<0x89, 0x50, 0x4E, 0x47>>, "image/png"}
        ] do
      page = %Page{
        url: url,
        body: body,
        opts: %{results_agent: agent, content_type: content_type}
      }

      assert {:ok, ^page} = Scraper.scrape(page)
    end

    assert Agent.get(agent, & &1) == %{}

    html_page = %Page{
      url: url,
      body: html,
      opts: %{results_agent: agent, content_type: "text/html; charset=utf-8"}
    }

    assert {:ok, ^html_page} = Scraper.scrape(html_page)

    assert Agent.get(agent, & &1) == %{
             "crawler" => %{url: url, desc: "A web crawler."}
           }

    Agent.stop(agent)

    Application.put_env(:crawler, :req_options, adapter: &non_html_crawl_response/1)

    expected = %{
      "crawler" => %{url: url, desc: "A web crawler."}
    }

    capture_io(fn -> assert GoogleSearch.run() == expected end)
    assert_cleaned_up(context)
  end

  test "run_demo/1 works offline and run/1 forwards network safety opt-ins", context do
    Application.put_env(:crawler, :allow_private_hosts, false)
    Application.put_env(:crawler, :allow_unpinned_transport, false)
    Application.put_env(:crawler, :respect_robots, true)

    demo_scope = make_ref()
    on_exit(fn -> Store.drop_scope(demo_scope) end)

    demo_expected = %{
      "crawler" => %{
        url: "https://github.com/fredwu/crawler",
        desc: "A web crawler in Elixir."
      }
    }

    capture_io(fn ->
      assert GoogleSearch.run_demo(scope: demo_scope) == demo_expected
    end)

    assert_raise MatchError, fn ->
      GoogleSearch.run(
        url: "https://localhost/search",
        allow_unpinned_transport: true,
        respect_robots: false,
        req_options: [adapter: &local_search_response/1]
      )
    end

    local_expected = %{
      "crawler" => %{url: "https://github.com/fredwu/crawler", desc: "A local fixture."}
    }

    capture_io(fn ->
      assert GoogleSearch.run(
               url: "https://localhost/search",
               allow_private_hosts: true,
               allow_unpinned_transport: true,
               respect_robots: false,
               req_options: [adapter: &local_search_response/1]
             ) == local_expected
    end)

    assert_cleaned_up(context)
  end

  test "concurrent runs use isolated Agents without global name collisions", context do
    parent = self()
    scope_1 = make_ref()
    scope_2 = make_ref()

    on_exit(fn ->
      Store.drop_scope(scope_1)
      Store.drop_scope(scope_2)
    end)

    task_1 =
      start_concurrent_run(
        parent,
        :run_1,
        scope_1,
        "https://search-one.example/results",
        "https://github.com/fredwu/crawler",
        "crawler",
        "First project."
      )

    task_2 =
      start_concurrent_run(
        parent,
        :run_2,
        scope_2,
        "https://search-two.example/results",
        "https://github.com/elixir-crawly/crawly",
        "crawly",
        "Second project."
      )

    on_exit(fn ->
      Process.exit(task_1.pid, :kill)
      Process.exit(task_2.pid, :kill)
    end)

    assert_receive {:concurrent_waiting, :run_1, handler_1}
    assert_receive {:concurrent_waiting, :run_2, handler_2}
    send(handler_1, :release)
    send(handler_2, :release)

    assert await_task(task_1) == %{
             "crawler" => %{url: "https://github.com/fredwu/crawler", desc: "First project."}
           }

    assert await_task(task_2) == %{
             "crawly" => %{
               url: "https://github.com/elixir-crawly/crawly",
               desc: "Second project."
             }
           }

    assert StoreInspection.pending_count(scope_1) == 0
    assert StoreInspection.inflight_count(scope_1) == 0
    assert StoreInspection.pending_count(scope_2) == 0
    assert StoreInspection.inflight_count(scope_2) == 0
    assert_cleaned_up(context)
  end

  test "a crawl startup error propagates and releases the Agent", context do
    Application.put_env(:crawler, :queue, :google_search_unavailable_queue)

    assert_raise MatchError, fn -> GoogleSearch.run() end

    assert_cleaned_up(context)
  end

  test "an output error propagates without retrying and releases owned resources", context do
    {:ok, output} = StringIO.open("")
    gate_request()

    task =
      Task.async(fn ->
        Process.group_leader(self(), output)

        try do
          GoogleSearch.run()
        rescue
          error -> {:error, error}
        end
      end)

    on_exit(fn ->
      Process.exit(task.pid, :kill)
      if Process.alive?(output), do: StringIO.close(output)
    end)

    assert_receive {:request_waiting, handler, _owners}
    [data] = linked_pids(task.pid) -- [self()]
    data_ref = Process.monitor(data)
    StringIO.close(output)
    send(handler, :release)

    assert {:error, %ErlangError{}} = await_task(task)
    assert_receive {:DOWN, ^data_ref, :process, ^data, _reason}
    refute Process.alive?(data)
    assert_cleaned_up(context)
  end

  test "a crawl that stays active times out and releases its Agent, queue and worker", context do
    gate_request()

    task =
      Task.async(fn ->
        receive(do: (:run -> :ok))

        assert_raise RuntimeError, "Google search crawl did not finish within 500 ms", fn ->
          GoogleSearch.run(timeout: 500)
        end
      end)

    on_exit(fn -> Process.exit(task.pid, :kill) end)

    # The example counts its time from the end of the admission, which the request
    # does not wait for.
    hold_at_admission(task.pid)
    send(task.pid, :run)
    assert_receive {:request_waiting, handler, owners}
    on_exit(fn -> send(handler, :release) end)
    [data] = linked_pids(task.pid) -- [self()]
    :sys.replace_state(Store, &resume(&1, task.pid))
    [owner] = owners -- context.existing_queues
    monitors = Enum.map([data, owner, handler], &{&1, Process.monitor(&1)})

    await_task(task, 12_000)

    Enum.each(monitors, fn {pid, ref} ->
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      refute Process.alive?(pid)
    end)

    assert_cleaned_up(context)
  end

  defp hold_at_admission(pid) do
    hold = fn
      :armed, {:in, {:"$gen_call", _from, request}}, _name
      when elem(request, 0) == :admit_job ->
        true = :erlang.suspend_process(pid)
        :done

      state, _event, _name ->
        state
    end

    :ok = :sys.install(Store, {hold, :armed})
  end

  # Only the Store, which suspended the process, can resume it.
  defp resume(state, pid) do
    true = :erlang.resume_process(pid)
    state
  end

  defp gate_request do
    parent = self()

    Application.put_env(:crawler, :req_options,
      adapter: fn request ->
        send(parent, {:request_waiting, self(), queue_owners()})

        receive do
          :release -> response(request, "done")
        end
      end
    )
  end

  defp start_concurrent_run(parent, tag, scope, search_url, project_url, name, desc) do
    adapter = concurrent_adapter(parent, tag, project_url, name, desc)

    Task.async(fn ->
      {:ok, output} = StringIO.open("")
      Process.group_leader(self(), output)

      try do
        GoogleSearch.run(
          scope: scope,
          url: search_url,
          respect_robots: false,
          req_options: [adapter: adapter]
        )
      after
        StringIO.close(output)
      end
    end)
  end

  defp concurrent_adapter(parent, tag, project_url, name, desc) do
    project_path = URI.parse(project_url).path

    fn request ->
      case {request.url.host, request.url.path} do
        {"github.com", ^project_path} ->
          response(request, project_html(name, desc))

        _ ->
          send(parent, {:concurrent_waiting, tag, self()})
          receive(do: (:release -> :ok))
          response(request, ~s(<a href="#{project_url}">#{name}</a>))
      end
    end
  end

  defp local_search_response(request) do
    case {request.url.host, request.url.path} do
      {"localhost", "/search"} ->
        response(request, ~s(<a href="https://github.com/fredwu/crawler">crawler</a>))

      {"github.com", "/fredwu/crawler"} ->
        response(request, project_html("crawler", "A local fixture."))
    end
  end

  defp non_html_crawl_response(request) do
    case {request.url.host, request.url.path} do
      {"www.google.com", "/search"} ->
        response(
          request,
          """
          <a href="https://github.com/fredwu/crawler">crawler</a>
          <a href="https://github.com/fredwu/crawler.json">json</a>
          <a href="https://github.com/fredwu/crawler.png">png</a>
          """
        )

      {"github.com", "/fredwu/crawler"} ->
        response(request, project_html("crawler", "A web crawler."))

      {"github.com", "/fredwu/crawler.json"} ->
        response(request, ~s({"name":"crawler"}), "application/json")

      {"github.com", "/fredwu/crawler.png"} ->
        response(request, <<0x89, 0x50, 0x4E, 0x47>>, "image/png")
    end
  end

  defp project_html(name, desc) do
    """
    <div id="repository-container-header"><strong><a>#{name}</a></strong></div>
    <div class="Layout-sidebar"><p class="f4"> #{desc} </p></div>
    """
  end

  defp response(request, body, content_type \\ "text/html") do
    {request,
     Req.Response.new(status: 200, headers: [{"content-type", content_type}], body: body)}
  end

  defp await_task(task, timeout \\ 5_000) do
    ref = Process.monitor(task.pid)
    result = Task.await(task, timeout)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    result
  end

  defp assert_cleaned_up(context) do
    assert linked_pids(self()) -- context.existing_links == []
    assert queue_owners() -- context.existing_queues == []
    assert StoreInspection.pending_count(context.scope) == 0
    assert StoreInspection.inflight_count(context.scope) == 0
  end

  defp linked_pids(pid) do
    case Process.info(pid, :links) do
      {:links, links} -> for link <- links, is_pid(link), do: link
      nil -> []
    end
  end

  defp queue_owners do
    Crawler.QueueSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.map(fn {_id, pid, _type, _modules} -> pid end)
    |> Enum.sort()
  end
end

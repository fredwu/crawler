defmodule Crawler.CssRevisionTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers
  import Crawler.TestHelpers, only: [physical_tmp: 0, wait: 1]

  alias Crawler.Execution
  alias Crawler.Parser
  alias Crawler.Store

  defmodule Site do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {caller, pages, held}) do
      path = conn.request_path
      send(caller, {:requested, path, self()})
      if path in held, do: await(path)
      respond(conn, path, pages[path])
    end

    defp await(path) do
      receive do
        {:respond, ^path} -> :ok
      end
    end

    defp respond(conn, _path, nil), do: send_resp(conn, 404, "")

    defp respond(conn, path, :svg) do
      body = ~s|<svg xmlns="http://www.w3.org/2000/svg"><style>a{color:red}</style></svg>|
      respond(conn, path, body, "image/svg+xml")
    end

    defp respond(conn, path, body) do
      case Path.extname(path) do
        ".css" -> respond(conn, path, body, "text/css")
        ".png" -> respond(conn, path, body, "image/png")
        _ -> respond(conn, path, body, "text/html")
      end
    end

    defp respond(conn, _path, body, type),
      do: conn |> put_resp_content_type(type) |> send_resp(200, body)
  end

  @host "https://css-revision.test"

  # A scenario has the pages, the sheets that are held, in the order in which they are
  # let go once the group has settled without them, and the pictures that the last
  # revision names, each with the sheet whose text has its link. `early` are those that
  # only an earlier revision names.
  @scenarios %{
    "a property of another sheet that names another picture" => %{
      pages: %{
        "/" =>
          ~s|<link rel="stylesheet" href="/a/use.css"><link rel="stylesheet" href="/a/set.css">|,
        "/a/use.css" => "a{background:var(--bg,url(fallback.png))}i{background:url(/keep.png)}",
        "/a/set.css" => ":root{--bg:url(shown.png)}b{background:url(/keep.png)}",
        "/a/fallback.png" => "fallback",
        "/a/shown.png" => "shown",
        "/keep.png" => "keep"
      },
      held: ["/a/set.css"],
      named: [
        {"/a/set.css", "/a/shown.png"},
        {"/a/use.css", "/keep.png"},
        {"/a/set.css", "/keep.png"}
      ],
      early: ["/a/fallback.png"]
    },
    "a property that another one names in a third sheet" => %{
      pages: %{
        "/" =>
          ~s|<link rel="stylesheet" href="/a/use.css"><link rel="stylesheet" href="/a/mid.css">| <>
            ~s|<link rel="stylesheet" href="/a/end.css">|,
        "/a/use.css" => "a{background:var(--bg)}",
        "/a/mid.css" => ":root{--bg:var(--pic,url(mid.png))}",
        "/a/end.css" => ":root{--pic:url(end.png)}",
        "/a/mid.png" => "mid",
        "/a/end.png" => "end"
      },
      held: ["/a/mid.css", "/a/end.css"],
      named: [{"/a/end.css", "/a/end.png"}],
      early: ["/a/mid.png"]
    },
    "an import that comes later" => %{
      pages: %{
        "/" => ~s|<link rel="stylesheet" href="/a/app.css">|,
        "/a/app.css" =>
          ~s|@import "/a/tokens.css";a{background:var(--bg,url(fallback.png))}i{background:url(/keep.png)}|,
        "/a/tokens.css" => ~s|@import "/a/deep.css";:root{--bg:var(--deep,url(mid.png))}|,
        "/a/deep.css" => ":root{--deep:url(deep.png)}b{background:url(/keep.png)}",
        "/a/deep.png" => "deep",
        "/keep.png" => "keep"
      },
      held: ["/a/tokens.css", "/a/deep.css"],
      named: [
        {"/a/deep.css", "/a/deep.png"},
        {"/a/app.css", "/keep.png"},
        {"/a/deep.css", "/keep.png"}
      ],
      early: []
    },
    "a sheet with an import that comes after the group settled" => %{
      pages: %{
        "/" =>
          ~s|<link rel="stylesheet" href="/a/use.css"><link rel="stylesheet" href="/a/app.css">|,
        "/a/use.css" => "a{background:var(--bg,url(fallback.png))}i{background:url(/keep.png)}",
        "/a/app.css" => ~s|@import "/a/tokens.css";b{background:url(/keep.png)}|,
        "/a/tokens.css" => ":root{--bg:url(shown.png)}",
        "/a/fallback.png" => "fallback",
        "/a/shown.png" => "shown",
        "/keep.png" => "keep"
      },
      held: ["/a/app.css", "/a/tokens.css"],
      named: [
        {"/a/tokens.css", "/a/shown.png"},
        {"/a/use.css", "/keep.png"},
        {"/a/app.css", "/keep.png"}
      ],
      early: ["/a/fallback.png"]
    },
    "an import that is missing" => %{
      pages: %{
        "/" => ~s|<link rel="stylesheet" href="/a/app.css">|,
        "/a/app.css" => ~s|@import "/a/none.css";a{background:var(--bg,url(fallback.png))}|,
        "/a/fallback.png" => "fallback"
      },
      held: ["/a/none.css"],
      named: [{"/a/app.css", "/a/fallback.png"}],
      early: []
    },
    "a sheet that comes after the group of a document with styles settled" => %{
      pages: %{
        "/" =>
          ~s|<link rel="stylesheet" href="/late.css"><style>| <>
            ~s|a{background:var(--bg,url(/fallback.png))}i{background:var(--both,url(/both.png))}| <>
            ~s|</style>|,
        "/late.css" => ":root{--bg:url(late.png);--both:url(/both.png)}",
        "/fallback.png" => "fallback",
        "/late.png" => "late",
        "/both.png" => "both"
      },
      held: ["/late.css"],
      named: [{"/late.css", "/late.png"}, {"/late.css", "/both.png"}],
      early: ["/fallback.png"]
    },
    "a drawing that has a sheet of its own" => %{
      pages: %{
        "/" =>
          ~s|<link rel="stylesheet" href="/a/use.css"><link rel="stylesheet" href="/a/set.css">|,
        "/a/use.css" => "a{background:var(--bg)}i{background:url(/d/draw.svg)}",
        "/a/set.css" => ":root{--bg:url(/d/draw.svg)}",
        "/d/draw.svg" => :svg
      },
      held: ["/a/set.css"],
      named: [
        {"/a/use.css", "/d/draw.svg"},
        {"/a/set.css", "/d/draw.svg"}
      ],
      early: []
    }
  }

  for {name, _scenario} <- @scenarios do
    test "#{name} is fetched once by a crawl" do
      scenario = Map.fetch!(@scenarios, unquote(name))
      opts = run(scenario)
      wait(fn -> refute Crawler.running?(opts) end)
      assert_requested(scenario)
    end

    test "#{name} is fetched once, and linked in the archive" do
      scenario = Map.fetch!(@scenarios, unquote(name))
      export = scenario |> run(save_to: archive()) |> ready_export()
      assert_requested(scenario)

      for {sheet, picture} <- scenario.named do
        source = resource_for_url(export, @host <> sheet)
        target = reference_target(export, source, @host <> picture)
        assert_link_opens(export, source, target)

        if is_binary(scenario.pages[picture]),
          do: assert(read_resource(export, target) == scenario.pages[picture])
      end

      # An image that references of two depths name has an artifact for each.
      archived = MapSet.new(export.manifest["resources"], &URI.parse(&1["url"]).path)
      paths = for {path, _} <- scenario.pages, path not in scenario.early, do: path
      assert MapSet.subset?(MapSet.new(paths -- ["/"]), archived)
    end
  end

  # A property's relative URL is that of the sheet that uses it.
  test "a later sheet of another directory names a picture of the sheet that uses it" do
    scenario = %{
      pages: %{
        "/" =>
          ~s|<link rel="stylesheet" href="/a/use.css"><link rel="stylesheet" href="/b/set.css">|,
        "/a/use.css" => "a{background:var(--bg)}",
        "/b/set.css" => ":root{--bg:url(shown.png)}",
        "/a/shown.png" => "shown"
      },
      held: ["/b/set.css"],
      early: []
    }

    export = scenario |> run(save_to: archive()) |> ready_export()
    assert_requested(scenario)
    sheet = resource_for_url(export, @host <> "/b/set.css")
    picture = reference_target(export, sheet, @host <> "/a/shown.png")
    assert_link_opens(export, sheet, picture)
    assert read_resource(export, picture) == "shown"
  end

  # The sheets join their group while the results of each other are computed. Each order
  # of the two must find the picture that neither names alone.
  for mode <- [:crawl, :archive], round <- 1..6 do
    test "sheets that come at the same time name the picture of both (#{mode} #{round})" do
      scenario = %{
        pages: %{
          "/" =>
            ~s|<link rel="stylesheet" href="/a/use.css"><link rel="stylesheet" href="/b/set.css">|,
          "/a/use.css" => "a{background:var(--bg)}",
          "/b/set.css" => ":root{--bg:url(shown.png)}",
          "/a/shown.png" => "shown"
        },
        held: []
      }

      if unquote(mode) == :archive do
        export = scenario |> run(save_to: archive()) |> ready_export()
        sheet = resource_for_url(export, @host <> "/b/set.css")
        picture = reference_target(export, sheet, @host <> "/a/shown.png")
        assert_link_opens(export, sheet, picture)
        assert read_resource(export, picture) == "shown"
      else
        opts = run(scenario)
        wait(fn -> refute Crawler.running?(opts) end)
        assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(opts)
      end

      assert_requested(scenario)
    end
  end

  # A job resolves its styles in its own group. The revision that its reference was found
  # in does not reach what it finds, so a job for each revision parses the same again.
  for {name, body, type, html_tag} <- [
        {"a sheet", ":root{--a:url(a.png)}b{background:var(--a,url(b.png))}", "text/css", "link"},
        {"a document without styles", "<img src=a.png>", "text/html", "a"},
        {"a document with styles", "<style>b{background:var(--a,url(b.png))}</style>",
         "text/html", "a"},
        {"a drawing with styles",
         ~s|<svg xmlns="http://www.w3.org/2000/svg"><style>b{background:var(--a,url(b.png))}</style></svg>|,
         "image/svg+xml", "a"}
      ] do
    test "the revision that a reference was found in does not change what #{name} refers to" do
      scope = make_ref()
      on_exit(fn -> Store.dispose_scope(scope) end)

      opts =
        Crawler.Options.assign_defaults(%{
          scope: scope,
          generation: Store.generation(scope),
          queue: nil,
          url: @host <> "/page",
          referrer_url: @host <> "/page",
          style_group: @host <> "/",
          html_tag: unquote(html_tag),
          reference_tag: unquote(html_tag),
          content_type: unquote(type),
          assets: ["css", "images"],
          respect_robots: false
        })

      found =
        for inherited <- [nil, [{make_ref(), 1}], [{make_ref(), 2}]] do
          opts = if inherited, do: Map.put(opts, :css_revision, inherited), else: opts
          Execution.run(opts, &found(&1, unquote(body)))
        end

      assert [[_ | _] = occurrences] = Enum.uniq(found)
      assert Enum.all?(occurrences, &is_binary(&1.url))
    end
  end

  # What an occurrence keeps of the revision that it was found in is left out.
  defp found(opts, body) do
    {:ok, prepared} =
      Parser.prepare_for_parse(body, Map.put(opts, :source_revision, :crypto.hash(:sha256, body)))

    for occurrence <- prepared.occurrences,
        do: %{occurrence | context: Map.delete(occurrence.context, :css_revision)}
  end

  # Two documents use one sheet, and only one of them has another picture for it.
  test "a revision of one group does not change the pictures of another" do
    scenario = %{
      pages: %{
        "/" => ~s|<a href="/one">1</a><a href="/two">2</a>|,
        "/one" => document("/one.css"),
        "/two" => document("/two.css"),
        "/use.css" => "a{background:var(--bg)}i{background:url(/keep.png)}",
        "/one.css" => ":root{--bg:url(/one.png)}",
        "/two.css" => ":root{--bg:url(/two.png)}",
        "/one.png" => "one",
        "/two.png" => "two",
        "/keep.png" => "keep"
      },
      held: ["/one.css"],
      early: []
    }

    export = scenario |> run(save_to: archive()) |> ready_export()
    assert_requested(scenario)

    for name <- ["one", "two"] do
      sheet = resource_for_url(export, "#{@host}/#{name}.css")
      picture = resource_for_url(export, "#{@host}/#{name}.png")
      assert reference_target(export, sheet, "#{@host}/#{name}.png") == picture
      assert_link_opens(export, sheet, picture)
      assert read_resource(export, picture) == name
    end

    keep = resource_for_url(export, "#{@host}/keep.png")
    uses = Enum.filter(export.manifest["resources"], &(&1["url"] == "#{@host}/use.css"))
    assert length(uses) == 2
    for use <- uses, do: assert_link_opens(export, use, keep)
  end

  defp document(sheet),
    do: ~s|<link rel="stylesheet" href="/use.css"><link rel="stylesheet" href="#{sheet}">|

  defp archive do
    parent = Path.join(physical_tmp(), "revision-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    Path.join(parent, "archive")
  end

  defp run(scenario, extra \\ []) do
    {:ok, opts} =
      Crawler.crawl(
        @host <> "/",
        [
          scope: make_ref(),
          assets: ["css", "images"],
          max_depths: 8,
          workers: 4,
          retries: 0,
          respect_robots: false,
          req_options: [plug: {Site, {self(), scenario.pages, scenario.held}}, retry: false]
        ] ++ extra
      )

    on_exit(fn -> Crawler.stop(opts) end)
    for path <- scenario.held, do: release(opts, path, scenario.held)
    opts
  end

  # The group has settled all that came before `path`, and its pictures were fetched.
  defp release(opts, path, held) do
    assert_receive {:requested, ^path, pid}, 5_000
    send(self(), {:released, path})
    run = {opts.scope, opts.generation}

    wait(fn ->
      state = :sys.get_state(Store)
      waiting = 1 + length(waiting(held))
      assert Crawler.Frontier.inflight(state.scheduler.frontier, run) == waiting
      assert Crawler.Frontier.pending(state.scheduler.frontier, run) == waiting
      assert Map.get(state.css_unsettled, run, 0) == 0
    end)

    send(pid, {:respond, path})
  end

  defp waiting(held) do
    {:messages, messages} = Process.info(self(), :messages)
    for {:requested, path, _pid} <- messages, path in held, do: path
  end

  # The pictures of an earlier revision were fetched, so the last one did change them.
  defp assert_requested(scenario) do
    requested = requested([])
    paths = Enum.uniq(Map.keys(scenario.pages) ++ scenario.held)
    assert Enum.sort(requested) == Enum.sort(paths)
  end

  defp requested(paths) do
    receive do
      {:requested, path, _pid} -> requested([path | paths])
      {:released, path} -> requested([path | paths])
    after
      0 -> paths
    end
  end
end

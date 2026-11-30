defmodule Crawler.CssPropertyLinksTest do
  use Crawler.TestCase, async: true

  import Crawler.ManagedSnapshotHelpers
  import Crawler.TestHelpers, only: [physical_tmp: 0, wait: 1]

  alias Crawler.Store

  @moduletag timeout: 30_000

  defmodule Site do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {caller, pages, held}) do
      path = conn.request_path
      send(caller, {:requested, path, self()})
      if path in held, do: await(path)

      type =
        case Path.extname(path) do
          ".css" -> "text/css"
          ".png" -> "image/png"
          ".svg" -> "image/svg+xml"
          _ -> "text/html"
        end

      case pages[path] do
        nil -> send_resp(conn, 404, "")
        body -> conn |> put_resp_content_type(type) |> send_resp(200, body)
      end
    end

    defp await(path) do
      receive do
        {:respond, ^path} -> :ok
      end
    end
  end

  @host "https://property.test"
  @sheet ~s|<link rel="stylesheet" href="/b/set.css">|
  @use_a ~s|<link rel="stylesheet" href="/a/use.css">|
  @use_c ~s|<link rel="stylesheet" href="/c/use.css">|

  # An unregistered property is a stream of tokens, which `var()` puts into the
  # declaration that uses it. A relative URL in it resolves against that declaration's
  # sheet, and one of a registered `<url>` property against its own (CSS Properties and
  # Values API, 2.4). Chromium 158 and Firefox 161 request exactly these for this page.
  test "pictures are those that browsers fetch for relative URLs in properties" do
    pages = %{
      "/p/index.html" =>
        @sheet <>
          @use_a <>
          @use_c <>
          ~s|<style>#i{background:var(--inl)}</style><p style="background:var(--sty)">|,
      "/b/set.css" =>
        ~s|@property --reg{syntax:"<url>";inherits:true;initial-value:url("/x.png")}| <>
          ~s|:root{--un:url(un.png);--un2:url(un2.png);--reg:url(reg.png);| <>
          ~s|--fb:var(--none,url(fb.png));--chain:var(--un2);--inl:url(inl.png);| <>
          ~s|--sty:url(sty.png);--set:image-set("set.png" 1x)}|,
      "/a/use.css" =>
        ~s|@import "/d/imp.css";#a{background:var(--un)}#b{background:var(--reg)}| <>
          ~s|#c{background:var(--fb)}#d{background:var(--chain)}| <>
          ~s|#e{background:var(--missing,url(direct.png))}#f{background:var(--set)}|,
      "/c/use.css" => "#g{background:var(--un)}",
      "/d/imp.css" => "#h{background:var(--un)}"
    }

    opts = run(pages, "/p/index.html")
    wait(fn -> refute Crawler.running?(opts) end)
    pictures = Enum.filter(requested(), &String.ends_with?(&1, ".png"))

    assert Enum.sort(pictures) ==
             ~w(/a/direct.png /a/fb.png /a/set.png /a/un.png /a/un2.png /b/reg.png /c/un.png /d/un.png /p/inl.png /p/sty.png)
  end

  # The archive has all of its files in one directory, so one relative reference is right
  # from each of them, whichever sheet a browser resolves it against.
  for {name, text} <- [
        {"an unquoted URL", "url(x.png)"},
        {"a quoted URL", ~s|url("x.png")|},
        {"an image set", ~s|image-set("x.png" 1x)|},
        {"a fallback", "var(--none,url(x.png))"},
        {"a path that steps out", "url(../a/x.png)"}
      ] do
    test "#{name} of a property is that of the sheet which uses it" do
      text = unquote(text)

      pages = %{
        "/" => @sheet <> @use_a,
        "/b/set.css" => ":root{--p:#{text}}",
        "/a/use.css" => "i{background:var(--p)}",
        "/a/x.png" => "picture"
      }

      export = archive(pages)
      sheet = resource_for_url(export, @host <> "/b/set.css")
      picture = reference_target(export, sheet, @host <> "/a/x.png")
      assert_link_opens(export, sheet, picture)
      assert read_resource(export, picture) == "picture"
      refute read_resource(export, sheet) =~ "x.png"
    end
  end

  test "the uses of a property in two sheets of one directory name one picture" do
    pages = %{
      "/" => @sheet <> @use_a <> ~s|<link rel="stylesheet" href="/a/more.css">|,
      "/b/set.css" => ":root{--p:url(x.png#icon)}",
      "/a/use.css" => "i{background:var(--p)}",
      "/a/more.css" => "b{background:var(--p)}",
      "/a/x.png" => "picture"
    }

    export = archive(pages)
    sheet = resource_for_url(export, @host <> "/b/set.css")
    picture = resource_for_url(export, @host <> "/a/x.png")

    assert read_resource(export, sheet) ==
             ":root{--p:url(#{relative_reference(sheet, picture)}#icon)}"
  end

  # The same occurrence twice failed the sheet, and the run did not end.
  for {name, text} <- [
        {"one text", "--p:url(x.png);--q:url(x.png)"},
        {"two texts", "--p:url(x.png);--q:url(./x.png)"}
      ] do
    test "two properties that name one picture by #{name} have one target" do
      pages = %{
        "/" => @sheet <> @use_a,
        "/b/set.css" => ":root{#{unquote(text)}}",
        "/a/use.css" => "i{background:var(--p)}b{background:var(--q)}",
        "/a/x.png" => "picture"
      }

      export = archive(pages)
      sheet = resource_for_url(export, @host <> "/b/set.css")
      href = relative_reference(sheet, resource_for_url(export, @host <> "/a/x.png"))
      assert read_resource(export, sheet) == ":root{--p:url(#{href});--q:url(#{href})}"
      assert Enum.sort(requested()) == Enum.sort(Map.keys(pages))
    end
  end

  # A declaration in a document is used by a sheet, and one in a sheet by a document, also
  # by one that has a base of its own.
  for {name, page, declared} <- [
        {"a style element", "<style>:root{--p:url(x.png)}</style>" <> @use_a, :document},
        {"a style attribute", ~s|<html style="--p:url('x.png')">| <> @use_a, :document},
        {"a document with a base",
         ~s|<base href="/a/"><link rel="stylesheet" href="/b/set.css"><style>i{background:var(--p)}</style>|,
         :sheet},
        {"a style attribute that uses it",
         ~s|<base href="/a/"><link rel="stylesheet" href="/b/set.css"><p style="background:var(--p)">|,
         :sheet}
      ] do
    test "a property of #{name} is linked" do
      pages = %{
        "/doc/page" => unquote(page),
        "/b/set.css" => ":root{--p:url(x.png)}",
        "/a/use.css" => "i{background:var(--p)}",
        "/a/x.png" => "picture"
      }

      export = archive(pages, "/doc/page")
      path = if unquote(declared) == :document, do: "/doc/page", else: "/b/set.css"
      source = resource_for_url(export, @host <> path)
      picture = reference_target(export, source, @host <> "/a/x.png")
      assert_link_opens(export, source, picture)
      assert read_resource(export, picture) == "picture"

      # A base that the page keeps would move the references of its own styles.
      page = resource_for_url(export, @host <> "/doc/page")
      refute read_resource(export, page) =~ ~s|<base href="/a/">|
    end
  end

  describe "a property that two sheets use for different pictures" do
    @pages %{
      "/" => @sheet <> @use_a <> @use_c,
      "/b/set.css" => ":root{--p:url(x.png)}",
      "/a/use.css" => "i{background:var(--p)}",
      "/c/use.css" => "b{background:var(--p)}",
      "/a/x.png" => "a picture",
      "/c/x.png" => "c picture"
    }

    for held <- [[], ["/a/use.css"], ["/b/set.css"], ["/c/use.css"]] do
      test "has the online URL, and both pictures are archived (held: #{inspect(held)})" do
        export = archive(@pages, "/", unquote(held))
        assert_conflict(export, ["/a/x.png", "/c/x.png"])
        assert Enum.sort(requested()) == Enum.sort(Map.keys(@pages))
      end
    end

    # The text was that of the first use, or of the sheet itself, for a while.
    test "has the online URL when its own sheet uses it too" do
      pages = %{
        "/" => @sheet <> @use_a,
        "/b/set.css" => ":root{--p:url(x.png)}b{background:var(--p)}",
        "/a/use.css" => "i{background:var(--p)}",
        "/a/x.png" => "a picture",
        "/b/x.png" => "b picture"
      }

      for held <- [[], ["/a/use.css"]] do
        export = archive(pages, "/", held)
        assert_conflict(export, ["/a/x.png", "/b/x.png"])
        assert Enum.sort(requested()) == Enum.sort(Map.keys(pages))
      end
    end
  end

  test "two properties that name the same two pictures have one target for each" do
    pages = %{
      "/" => @sheet <> @use_a <> @use_c <> ~s|<link rel="stylesheet" href="/a/more.css">|,
      "/b/set.css" => ":root{--p:url(x.png);--q:url(./x.png)}",
      "/a/use.css" => "i{background:var(--p)}b{background:var(--q)}",
      "/a/more.css" => "u{background:var(--p)}",
      "/c/use.css" => "i{background:var(--q)}b{background:var(--p)}",
      "/a/x.png" => "a picture",
      "/c/x.png" => "c picture"
    }

    export = archive(pages)
    sheet = resource_for_url(export, @host <> "/b/set.css")
    url = @host <> "/a/x.png"
    assert read_resource(export, sheet) == ":root{--p:url(#{url});--q:url(#{url})}"

    references = Enum.filter(export.manifest["references"], &(&1["from"] == sheet["id"]))

    assert Enum.sort(Enum.map(references, &{&1["target"], &1["url"]})) ==
             Enum.sort([
               {nil, url},
               {nil, url},
               {resource_for_url(export, url)["id"], url},
               {resource_for_url(export, @host <> "/c/x.png")["id"], @host <> "/c/x.png"}
             ])

    assert Enum.sort(requested()) == Enum.sort(Map.keys(pages))
  end

  test "a crawl without an archive fetches both pictures of such a property once" do
    pages = %{
      "/" => @sheet <> @use_a <> @use_c,
      "/b/set.css" => ":root{--p:url(x.png)}",
      "/a/use.css" => "i{background:var(--p)}",
      "/c/use.css" => "b{background:var(--p)}",
      "/a/x.png" => "a picture",
      "/c/x.png" => "c picture"
    }

    for held <- [[], ["/b/set.css"], ["/c/use.css"]] do
      opts = run(pages, "/", held)
      wait(fn -> refute Crawler.running?(opts) end)
      assert Enum.sort(requested()) == Enum.sort(Map.keys(pages))
    end
  end

  # A runner settles the group in about one of three of these crawls, after the jobs of
  # its sheets have ended.
  for {name, count, saves?} <- [{"without", 30, false}, {"with", 15, true}] do
    test "a picture that a runner finds is crawled in the queue of a crawl #{name} archive" do
      pages = %{
        "/" => @sheet <> @use_a,
        "/b/set.css" => ":root{--p:url(x.png)}",
        "/a/use.css" => "i{background:var(--p)}",
        "/a/x.png" => "picture"
      }

      for _ <- 1..unquote(count) do
        opts = run(pages, "/", [], if(unquote(saves?), do: [save_to: directory()], else: []))
        wait(fn -> refute Crawler.running?(opts) end)
        assert Enum.sort(requested()) == Enum.sort(Map.keys(pages))
        %{owners: owners} = :sys.get_state(Store)

        assert for({queue, %{scope: scope}} <- owners, scope == opts.scope, do: queue) == [
                 opts.queue
               ]

        assert :ok = Crawler.stop(opts)
      end
    end
  end

  test "a crawl whose stylesheets have not settled is running" do
    opts = run(%{"/" => ""}, "/")
    wait(fn -> refute Crawler.running?(opts) end)
    update = &:sys.replace_state(Store, &1)

    update.(fn state -> update_in(state.css_unsettled, &Map.put(&1, run_key(opts), 1)) end)
    assert Crawler.running?(opts)
    assert {:ok, %{running?: true, terminal?: false}} = Crawler.run_status(opts)
    update.(fn state -> update_in(state.css_unsettled, &Map.delete(&1, run_key(opts))) end)
    refute Crawler.running?(opts)
  end

  # Only the text's own reference has no target. Those of the pictures are archived.
  defp assert_conflict(export, [first, _second] = pictures) do
    sheet = resource_for_url(export, @host <> "/b/set.css")
    assert read_resource(export, sheet) =~ "--p:url(#{@host}#{first})"

    references = Enum.filter(export.manifest["references"], &(&1["from"] == sheet["id"]))

    assert [%{"target" => nil, "outcome" => "absent", "url" => url}] =
             Enum.filter(references, &is_nil(&1["target"]))

    assert url == @host <> first

    for path <- pictures do
      picture = resource_for_url(export, @host <> path)
      assert Enum.any?(references, &(&1["target"] == picture["id"]))
      assert read_resource(export, picture) =~ "picture"
    end
  end

  defp archive(pages, path \\ "/", held \\ []),
    do: pages |> run(path, held, save_to: directory()) |> ready_export()

  defp directory do
    parent = Path.join(physical_tmp(), "property-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    on_exit(fn -> Crawler.TestHelpers.remove(parent) end)
    Path.join(parent, "archive")
  end

  defp run(pages, path, held \\ [], extra \\ []) do
    {:ok, opts} =
      Crawler.crawl(
        @host <> path,
        [
          scope: make_ref(),
          assets: ["css", "images"],
          max_depths: 8,
          workers: 4,
          retries: 0,
          run_timeout: 20_000,
          respect_robots: false,
          req_options: [plug: {Site, {self(), pages, held}}, retry: false]
        ] ++ extra
      )

    on_exit(fn -> Crawler.stop(opts) end)
    for path <- held, do: release(opts, path)
    opts
  end

  # The group has settled without the sheet, and its pictures were fetched.
  defp release(opts, path) do
    assert_receive {:requested, ^path, pid}, 5_000
    send(self(), {:released, path})
    run = {opts.scope, opts.generation}

    wait(fn ->
      state = :sys.get_state(Store)
      assert Crawler.Frontier.inflight(state.scheduler.frontier, run) == 1
      assert Crawler.Frontier.pending(state.scheduler.frontier, run) == 1
      assert Map.get(state.css_unsettled, run, 0) == 0
    end)

    send(pid, {:respond, path})
  end

  defp run_key(opts), do: {opts.scope, opts.generation}

  defp requested(paths \\ []) do
    receive do
      {:requested, path, _pid} -> requested([path | paths])
      {:released, path} -> requested([path | paths])
    after
      0 -> paths
    end
  end
end

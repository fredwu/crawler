defmodule Crawler.ReadmeTest do
  @moduledoc "Runs examples as the documents have them; only the address and the path differ."
  use ExUnit.Case, async: true

  import Crawler.TestHelpers

  alias Crawler.LoopbackServer
  alias Crawler.Store.Page

  @site_url "https://elixir-lang.org"
  @archive_path "/path/to/new-archive"
  @pages_path "/path/to/pages"

  setup do
    pages = %{
      "/" => ~s(<a href="/install.html">Install</a>),
      "/install.html" => "<p>How to install</p>",
      "/robots.txt" => ""
    }

    port = LoopbackServer.start(&Map.fetch!(pages, &1))
    %{url: "http://localhost:#{port}"}
  end

  test "the storage example reads the stored pages", %{url: url} do
    result = run("### Crawl and read stored pages", %{@site_url => url})

    assert result.status.state == :succeeded
    assert %Page{body: body} = result.page
    assert body =~ "Install"
    assert Enum.any?(result.urls, &(&1 == url <> "/install.html"))
  end

  test "the archive example saves the site", %{url: url} do
    path = Path.join(private_directory(), "new-archive")

    result =
      run("### Save an offline managed archive", %{@site_url => url, @archive_path => path})

    assert result.archive.state == :ready
    saved = path |> Path.join("**/*.html") |> Path.wildcard() |> Enum.map_join(&File.read!/1)
    assert saved =~ "Install"
    assert saved =~ "How to install"
  end

  test "the custom store example of the guide saves the body of each page", %{url: url} do
    directory = private_directory()
    guide = "guides/custom-modules.md"
    result = run(guide, "## Custom store", %{@site_url => url, @pages_path => directory})

    wait(fn -> assert {:ok, %{state: :succeeded}} = Crawler.run_status(result.opts) end)
    bodies = for name <- File.ls!(directory), do: File.read!(Path.join(directory, name))
    assert Enum.any?(bodies, &(&1 =~ "How to install"))
    assert length(bodies) == 2
  end

  defp private_directory do
    path = Path.join(physical_tmp(), unique_scope("crawler-readme"))
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    on_exit(fn -> remove(path) end)
    path
  end

  defp run(file \\ "README.md", title, replacements) do
    [_before, section] = String.split(File.read!(file), "\n#{title}\n")
    [_text, code | _rest] = String.split(section, ["\n```elixir\n", "\n```\n"])

    code =
      Enum.reduce(replacements, code, fn {from, to}, code ->
        assert code =~ from
        String.replace(code, from, to)
      end)

    {_value, bindings} = Code.eval_string(code, [], file: file)
    result = Map.new(bindings)
    on_exit(fn -> Crawler.stop(result.opts) end)
    result
  end
end

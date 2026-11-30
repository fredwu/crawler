defmodule Crawler.Analysis.RegionScalingTest do
  # Many facts or regions can come from one attribute, one tag, or one document. The
  # reductions of a process measure the work of each phase, so the bounds do not
  # depend on the load of the machine. Linear work doubles with the text, and
  # quadratic work grows 4 times.
  use ExUnit.Case, async: true

  alias Crawler.Analysis
  alias Crawler.Parser.Callbacks

  @html "text/html"
  @xhtml "application/xhtml+xml"
  @candidates "/a~.png 1x, "
  # What the parts of a phase that do not depend on the size can vary by.
  @slack 20_000

  # {name, type, open, unit, size, close}. `~` in a unit becomes its number.
  for {name, type, open, unit, size, close} <- [
        {"the candidates of a srcset", @html, ~s|<img srcset="|, @candidates, 250, ~s|">|},
        {"candidates with references", @html, ~s|<img srcset="|, "/a~.png?b&amp;c 1x, ", 250,
         ~s|">|},
        {"the candidates of a preload", @html, "<link rel=preload as=image imagesrcset='",
         @candidates, 250, "'>"},
        {"the candidates of a srcset in a srcdoc", @html, ~s|<iframe srcdoc="<img srcset='|,
         @candidates, 250, ~s|'>"></iframe>|},
        {"the candidates of an XHTML srcset", @xhtml,
         ~s|<html xmlns="http://www.w3.org/1999/xhtml"><img srcset="|, @candidates, 250,
         ~s|"/></html>|},
        {"the URLs of a style", @html, ~s|<p style="|, "background:url('/a~.png');", 250, ~s|">|},
        {"the URLs of a style with references", @html, ~s|<p style="|,
         "background:url(&quot;/a~.png&quot;);", 250, ~s|">|},
        {"the URLs of a fill", @html, ~s|<svg><path fill="|, "url(/a~.svg#b) ", 250, ~s|">|},
        {"the URLs of a sheet", "text/css", "", ".c~{background:url(/a~.png)}", 250, ""},
        {"the calls of a script", @html, "<script type=module>", "import('./m~.js');", 250,
         "</script>"},
        {"workers with options", "text/javascript", "", "new Worker('./w~.js',{type:'module'});",
         500, ""},
        {"links", @html, "", "<a href=/p~>", 500, ""},
        {"images", @html, "", "<img src=/a~.png srcset='/b~.png 1x, /c~.png 2x'>", 250, ""},
        {"robots tags", @html, "<a href=x>", "<meta name=robots content=index>", 500, ""},
        {"bases", @html, "<a href=x>", "<base href=/b~/>", 500, ""},
        {"documents", @html, "", "<iframe srcdoc='&lt;a href=x~>'></iframe>", 2_000, ""},
        {"attributes of one tag", @html, "<img ", "class~=x ", 500, "srcset='a 1x' src=b>"}
      ] do
    @source {open, unit, size, close}
    @type_option type
    test "the work of each phase grows linearly with #{name}" do
      {open, unit, size, close} = @source

      [one, two, four] =
        for times <- [1, 2, 4],
            do: phases(open <> repeat(unit, times * size) <> close, @type_option)

      assert_linear(one, two, four)
    end
  end

  test "the policy of a tag is not read again for each of its candidates" do
    [one, two, four] =
      for times <- [1, 2, 4] do
        rel = "preload stylesheet " <> String.duplicate("a ", times * 250)
        candidates = repeat(@candidates, times * 250)
        source = ~s|<link rel="#{rel}" as=image integrity=x imagesrcset="#{candidates}">|
        phases(source, @html)
      end

    assert four.occurrences < 6 * one.occurrences + @slack
    assert_linear(one, two, four)
  end

  defp assert_linear(one, two, four) do
    for {phase, work} <- one do
      assert two[phase] < 3 * work + @slack, "#{phase}: #{work}, then #{two[phase]}"
      assert four[phase] < 6 * work + @slack, "#{phase}: #{work}, then #{four[phase]}"
    end
  end

  defp phases(source, type) do
    options = %{
      content_type: type,
      url: "https://example.test/dir/page",
      referrer_url: "https://example.test/dir/page",
      assets: ["js", "css", "images"],
      max_total_bytes: 2_000_000_000,
      max_output_bytes: 2_000_000_000,
      max_xml_attributes: 1_000_000
    }

    task =
      Task.async(fn ->
        {analyze, {:ok, analysis}} = work(fn -> Analysis.analyze(source, options) end)
        {css, {:ok, groups}} = work(fn -> Analysis.css_groups_result(analysis, options) end)

        {interpret, {:ok, collection}} =
          work(fn -> Analysis.occurrences_result(analysis, options, groups) end)

        {callbacks, {:ok, _groups, _members, collection}} =
          work(fn -> Callbacks.prepare(analysis, options, collection) end)

        {bind, {:ok, bound}} = work(fn -> Analysis.bind(collection, & &1.region) end)
        local = fn occurrence -> {:local, "files/#{occurrence.region}/index.html"} end

        {render, {:ok, _body, _stats}} =
          work(fn -> Analysis.render_with_stats(analysis, bound, local) end)

        {keep, {:ok, _source, _stats}} =
          work(fn -> Analysis.render_with_stats(analysis, bound, fn _ref -> :keep end) end)

        %{
          analyze: analyze,
          css_groups: css,
          occurrences: interpret,
          callbacks: callbacks,
          bind: bind,
          render: render,
          keep: keep
        }
      end)

    Task.await(task, 60_000)
  end

  defp work(fun) do
    {:reductions, start} = Process.info(self(), :reductions)
    result = fun.()
    {:reductions, stop} = Process.info(self(), :reductions)
    {stop - start, result}
  end

  defp repeat(unit, size),
    do: Enum.map_join(1..size, &String.replace(unit, "~", Integer.to_string(&1)))
end

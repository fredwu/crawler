defmodule Crawler.Snapper.JavascriptSnapshotTest do
  # End-to-end managed snapshots of JavaScript whose lexical context decides
  # which `import` and `export` specifiers are real. Each case crawls one page,
  # saves it with its dependencies, and checks the exact rewritten bytes.
  use Crawler.TestCase, async: true

  import Crawler.ParseHelpers

  import Crawler.ManagedSnapshotHelpers,
    only: [
      assert_opens: 4,
      read_resource: 2,
      ready_export: 1,
      reference_target: 3,
      relative_reference: 2,
      resource_for_url: 2
    ]

  alias Crawler.Store
  alias Crawler.URL

  @asi_script_source "var await=4;const f=async()=>1/*\n*/const n=await / 2;" <>
                       "const increment=async()=>value\n++await / 2;" <>
                       "const decrement=async()=>value/*\n*/--await / 2;" <>
                       ~S|import("./arrow.js");const r=/x/;|
  @asi_module_source "const f=()=>1\n" <>
                       ~S|await /import(".\/hidden.js")/;import("./arrow.js");|
  @asi_shared_source "class C{x=1/*\n*/" <>
                       ~S|async f(){await /import(".\/hidden.js")/;}| <>
                       "y=async()=>1\n" <>
                       ~S|async g(){await /import(".\/hidden.js")/;}}import("./field.js");| <>
                       "const continued=async()=>value\n" <>
                       ~S|[await /import(".\/hidden.js")/];import("./continued.js");| <>
                       "async function run(){const inner=()=>1\n" <>
                       ~S|await /import(".\/hidden.js")/;import("./restored.js");}|
  @asi_names ~w(arrow field continued restored)

  for {name, type, goal} <- [
        {"asi.js", "application/javascript", :script},
        {"asi.html", "text/html", :script},
        {"module-asi.js", "application/javascript", :module},
        {"module-asi.html", "text/html", :module}
      ] do
    test "saves #{name} with exact ASI and continuation bytes", context do
      goal = unquote(goal)
      source = if goal == :script, do: @asi_script_source, else: @asi_module_source
      source = source <> @asi_shared_source
      assert_snapshot(context, unquote(name), unquote(type), goal, source, @asi_names)
    end
  end

  @returned_shared ~S|const f=()=>class{async m(){await /import(".\/hidden.js")/;}};import("./ordinary.js");| <>
                     ~S|const g=async()=>class{*m(){yield /import(".\/hidden.js")/;}async *g(){await /import(".\/hidden.js")/;yield /import(".\/hidden.js")/;}};import("./async.js");| <>
                     ~S|const nested=()=>function returned(cb=()=>1){return class Named extends (class{async inherited(){await /import(".\/hidden.js")/;}}){async m(){await /import(".\/hidden.js")/;import("./nested.js");}}};| <>
                     ~S|const block=async()=>{await /import(".\/hidden.js")/;import("./block.js");};|
  @returned_script_tail ~S|var await=4;const normal=async()=>class{m(){const n=await / 2;import("./normal.js");const r=/x/;}};|
  @returned_module_tail ~S|const normal=async()=>class{m(){return import("./normal.js");}};|
  @returned_names ~w(ordinary async nested block normal)

  for {name, type, goal} <- [
        {"returned.js", "application/javascript", :script},
        {"returned.html", "text/html", :script},
        {"module-returned.js", "application/javascript", :module},
        {"module-returned.html", "text/html", :module}
      ] do
    test "saves #{name} with exact returned class and regex bytes", context do
      goal = unquote(goal)
      tail = if goal == :script, do: @returned_script_tail, else: @returned_module_tail
      source = @returned_shared <> tail
      assert_snapshot(context, unquote(name), unquote(type), goal, source, @returned_names)
    end
  end

  @owners_prefix "#! import(\"./phantom.js\") '\"\r\n"
  @owners_shared ~S|async function f(cb=()=>1){await /import(".\/hidden.js")/;import("./parameters.js");}| <>
                   ~S|function* g(cb=async()=>()=>1){yield /import(".\/hidden.js")/;}| <>
                   "class C{x\n" <>
                   ~S|*f(cb=()=>1){yield /import(".\/hidden.js")/;}| <>
                   "y/*\n*/" <>
                   ~S|async *g(cb=async()=>1){await /import(".\/hidden.js")/;yield /import(".\/hidden.js")/;}}import("./fields.js");| <>
                   ~S|const object={async f(cb=()=>1){await /import(".\/hidden.js")/;}};import("./methods.js");|
  @owners_script_tail ~S|var await=4;function normal(cb=async()=>()=>1){const n=await / 2;import("./normal.js");const r=/x/;}|
  @owners_module_tail ~S|function normal(cb=async()=>()=>1){import("./normal.js");}|
  @owners_names ~w(parameters fields methods normal)

  for {name, type, goal} <- [
        {"owners.js", "application/javascript", :script},
        {"owners.html", "text/html", :script},
        {"module-owners.js", "application/javascript", :module},
        {"module-owners.html", "text/html", :module}
      ] do
    test "saves #{name} with exact parameter field and hashbang bytes", context do
      goal = unquote(goal)
      tail = if goal == :script, do: @owners_script_tail, else: @owners_module_tail
      source = @owners_prefix <> @owners_shared <> tail
      assert_snapshot(context, unquote(name), unquote(type), goal, source, @owners_names)
    end
  end

  @boundaries_script_source ~S|class C{f(){}async g(){await /import(".\/hidden.js")/;}static{}*h(){yield /import(".\/hidden.js")/;}}| <>
                              ~S|const \u{0000000000000000000061}wait=4;const f=ready?async()=>await /x/:await / 2;import("./conditional.js");const r=/x/;| <>
                              ~S|async function run(){const text=`${()=>import("./inside.js")}`;await /import(".\/hidden.js")/;}| <>
                              ~S|const text=`${async()=>await /x/}`;const n=await / 2;import("./template.js");const s=/x/;| <>
                              ~S|const object={async [key({a:1})](){await /import(".\/hidden.js")/;},*[key([{},{}])](){yield /import(".\/hidden.js")/;}};| <>
                              ~S|import(".\u{000000000000000000002f}computed.js");| <>
                              ~S|const \u{0000000000000000000079}ield=4;const m=yield / 2;import("./identifier.js");const t=/x/;|
  @boundaries_module_source ~S|class C{f(){}async g(){await /import(".\/hidden.js")/;}static{}*h(){yield /import(".\/hidden.js")/;}}| <>
                              ~S|const f=async()=>ready?await /import(".\/hidden.js")/:await /import(".\/hidden.js")/;import("./conditional.js");| <>
                              ~S|async function run(){const text=`${()=>import("./inside.js")}`;await /import(".\/hidden.js")/;}| <>
                              ~S|const text=`${()=>1}`;await /import(".\/hidden.js")/;import("./template.js");| <>
                              ~S|const object={async [key({a:1})](){await /import(".\/hidden.js")/;},*[key([{},{}])](){yield /import(".\/hidden.js")/;}};| <>
                              ~S|import(".\u{000000000000000000002f}computed.js");| <>
                              ~S|const \u{00000000000000000003c0}=4;import("./identifier.js");|
  @boundaries_specifiers [
    {"./conditional.js", "./conditional.js"},
    {"./inside.js", "./inside.js"},
    {"./template.js", "./template.js"},
    {~S|.\u{000000000000000000002f}computed.js|, "./computed.js"},
    {"./identifier.js", "./identifier.js"}
  ]

  for {name, type, goal} <- [
        {"boundaries.js", "application/javascript", :script},
        {"boundaries.html", "text/html", :script},
        {"module.js", "application/javascript", :module},
        {"module.html", "text/html", :module}
      ] do
    test "saves #{name} with exact boundary and escape bytes", context do
      goal = unquote(goal)
      source = if goal == :script, do: @boundaries_script_source, else: @boundaries_module_source
      assert_snapshot(context, unquote(name), unquote(type), goal, source, @boundaries_specifiers)
    end
  end

  @feff_source "const of=4;const n=of / 2;import(\"./division.js\");const r=/x/;" <>
                 "\uFEFFimport\uFEFF\"./side.js\";" <>
                 "\uFEFFimport π from\uFEFF\"./from.js\";" <>
                 "\uFEFFexport {π} from\uFEFF\"./named.js\";" <>
                 "\uFEFFexport * from\uFEFF\"./star.js\";" <>
                 ~S|for (const value of /import(".\/hidden.js")/.exec(text)) {}|

  for {name, type} <- [{"app.js", "application/javascript"}, {"index.html", "text/html"}] do
    test "saves #{name} with original interior FEFF and division bytes", context do
      specifiers = ~w(division side from named star)
      assert_snapshot(context, unquote(name), unquote(type), :module, @feff_source, specifiers)
    end
  end

  @classic_source ~S|const \u0061wait=4;const n=await / 2;import("./division.js");| <>
                    ~S|const y=yield / 2;function yield(){}const r=/x/;| <>
                    ~S|const object={"f"(){const n=await / 2;import("./method.js");},| <>
                    ~S|get 12(){const n=await / 2;import("./getter.js");},| <>
                    ~S|async "a"(){await /import(".\/hidden.js")/;},| <>
                    ~S|* 0xFF(){yield /import(".\/hidden.js")/;}};|

  for {name, type} <- [{"classic.js", "application/javascript"}, {"classic.html", "text/html"}] do
    test "saves #{name} with escaped names later declarations and complete method grammar",
         context do
      specifiers = ~w(division method getter)
      assert_snapshot(context, unquote(name), unquote(type), :script, @classic_source, specifiers)
    end
  end

  # Each specifier is a name, saved as "./name.js", or a `{raw, specifier}` pair
  # whose raw spelling appears quoted in the source.
  defp assert_snapshot(context, name, type, goal, source, specifiers) do
    scope = unique_scope("javascript-snapshot-#{name}")
    root = Path.join(tmp(scope), "archive")
    page = context.url <> "/modules/" <> name
    body = wrap(source, type, goal)
    on_exit(fn -> File.rm_rf(Path.dirname(root)) end)

    ReqTestSite.expect_once(context.site, "GET", URI.parse(page).path, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", type)
      |> Plug.Conn.resp(200, body)
    end)

    targets =
      Enum.map(specifiers, fn specifier ->
        {raw, specifier} =
          if is_tuple(specifier),
            do: specifier,
            else: {"./#{specifier}.js", "./#{specifier}.js"}

        {:ok, target} = URL.resolve(specifier, page)
        dependency = "export const π=1;"

        ReqTestSite.expect_once(context.site, "GET", URI.parse(target).path, fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/javascript")
          |> Plug.Conn.resp(200, dependency)
        end)

        {raw, target, dependency}
      end)

    assert {:ok, opts} =
             start_crawl(page,
               scope: scope,
               workers: 1,
               max_depths: 2,
               assets: ["js"],
               javascript_goal: goal,
               store: Store,
               save_to: root,
               req_options: context.req_options
             )

    export = ready_export(opts)
    resource = resource_for_url(export, page)

    rewritten =
      Enum.reduce(targets, source, fn {raw, target, _dependency}, source ->
        String.replace(
          source,
          ~s|"#{raw}"|,
          ~s|"#{relative_reference(resource, reference_target(export, resource, target))}"|
        )
      end)

    prefix = if type == "text/html", do: <<0xEF, 0xBB, 0xBF>>, else: ""
    actual = read_resource(export, resource)
    assert actual == prefix <> wrap(rewritten, type, goal)
    emitted = js_specs(script_source(actual, type), goal)
    assert length(emitted) == length(targets)
    assert Store.find_processed({page, scope}).body == body

    for {_raw, target, dependency} <- targets do
      target_resource = reference_target(export, resource, target)
      assert read_resource(export, target_resource) == dependency
      assert Store.find_processed({target, scope}).body == dependency

      assert [href] =
               Enum.filter(emitted, &(&1 == relative_reference(resource, target_resource)))

      assert_opens(export, resource, target_resource, href)
    end
  end

  defp script_source(body, "text/html") do
    body
    |> String.split(">", parts: 2)
    |> List.last()
    |> String.replace_suffix("</script>", "")
  end

  defp script_source(body, "application/javascript"), do: body

  defp wrap(source, "text/html", :script), do: "<script>#{source}</script>"
  defp wrap(source, "text/html", :module), do: ~s|<script type="module">#{source}</script>|
  defp wrap(source, "application/javascript", _goal), do: source
end

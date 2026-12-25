defmodule Crawler.DenseSourceTest do
  # In a VM of its own because it counts the work of the Store that all crawls share.
  use Crawler.OwnVM

  alias Crawler.Store
  alias Crawler.Store.Page
  alias Crawler.Store.Retained

  @bytes 1_000_000
  @minified_script ~S|!function(e,t){"object"==typeof exports&&"undefined"!=typeof module?| <>
                     ~S|module.exports=t():"function"==typeof define&&define.amd?define(t):| <>
                     ~S|(e=e?e:self).A=t()}(this,function(){var n=/[a-z]+/gi,o={k:"v",m(e)| <>
                     ~S|{return e?e.x:[]}};o.k+=n.a("-",'',"b",'c',"d")});|
  @minified_sheet ~S|.btn:hover>.icon[data-x="1"]{color:#fff;margin:0 1px;font:12px "Arial"}| <>
                    ~S|@media (min-width:640px){.sm\:flex{--tw:1;transform:var(--tw)}}/*!*/|

  # The options and the receipts of the requests, and nothing for a token.
  @visits 5_000

  for {name, type, unit} <- [
        {"statements", "text/javascript", "a=b+c;f(a,b);"},
        {"strings", "text/javascript", "a('b');"},
        {"comments", "text/javascript", "a/**/;"},
        {"minified code", "text/javascript", @minified_script},
        {"rules", "text/css", ".a{b:c}"},
        {"comments", "text/css", "/**/a{}"},
        {"minified rules", "text/css", @minified_sheet}
      ] do
    test "1 MB of #{name} in #{type} is crawled in short turns of the Store" do
      source = String.duplicate(unquote(unit), div(@bytes, byte_size(unquote(unit))))
      {visits, crawl} = visits(fn -> crawl(unquote(type), source) end)

      assert {:ok, %{state: :succeeded, reason: nil}} = Crawler.run_status(crawl)
      assert %Page{} = Store.find_processed({"http://dense.test/", crawl[:scope]})
      assert visits < @visits
    end
  end

  defp crawl(type, source) do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)

    plug = fn conn ->
      conn |> Plug.Conn.put_resp_content_type(type) |> Plug.Conn.send_resp(200, source)
    end

    assert {:ok, crawl} =
             Crawler.crawl("http://dense.test/",
               req_options: [plug: plug],
               respect_robots: false,
               max_depths: 1,
               assets: ["js", "css"],
               scope: scope
             )

    on_exit(fn -> Crawler.stop(crawl) end)
    assert finished?(crawl, 1_200)
    crawl
  end

  # The terms that the measures of the Store visit.
  defp visits(fun) do
    store = Process.whereis(Store)
    walk = {Retained, :walk, 6}
    Code.ensure_loaded!(Retained)
    :erlang.trace(store, true, [:call])
    assert :erlang.trace_pattern(walk, true, [:local, :call_time]) == 1

    try do
      result = fun.()
      {:call_time, times} = :erlang.trace_info(walk, :call_time)
      {Enum.sum(for {^store, count, _s, _us} <- times, do: count), result}
    after
      :erlang.trace_pattern(walk, false, [:local, :call_time])
      :erlang.trace(store, false, [:call])
    end
  end

  defp finished?(_crawl, 0), do: false

  defp finished?(crawl, attempts) do
    if Crawler.running?(crawl) do
      Process.sleep(50)
      finished?(crawl, attempts - 1)
    else
      true
    end
  end
end

defmodule Crawler.OwnVMTest do
  use Crawler.OwnVM

  setup do
    %{pid: System.pid()}
  end

  setup %{pid: pid} do
    %{other: pid}
  end

  setup :from_function

  test "a test and its setups run in the other VM, with a Store of its own", c do
    assert Crawler.OwnVM.here?()
    assert c.pid == System.pid()
    assert c.other == c.pid
    assert c.function == c.test
    assert :sys.get_state(Crawler.Store).resources.runs == %{}
  end

  test "it has the settings of this VM" do
    assert Application.fetch_env!(:ex_unit, :assert_receive_timeout) == 5_000
    assert Application.get_all_env(:crawler) != []
  end

  for value <- [1, 2] do
    @tag value: value
    test "a test has its own values and tags (#{value})", %{value: value} do
      assert value == unquote(value)
    end
  end

  defp from_function(context), do: %{function: context.test}
end

defmodule Crawler.OwnVMFailureTest do
  use ExUnit.Case, async: true

  alias Crawler.OwnVM

  @moduletag :tmp_dir

  @source """
  defmodule Crawler.OwnVMFailureTest.Fixture do
    use Crawler.OwnVM

    setup c, do: if(c[:broken], do: raise("setup"), else: :ok)

    test("passes", do: assert(1 + 1 == 2))
    test("fails", do: assert(1 + 1 == 3))
    test("ends", do: exit(:ended))

    @tag :broken
    test("has no setup", do: :ok)

    @tag timeout: 50
    test("takes too long", do: Process.sleep(:infinity))
  end
  """

  test "a test that fails there fails here", %{tmp_dir: directory} do
    file = Path.join(directory, "fixture.exs")
    File.write!(file, @source)
    vm = OwnVM.start(file)
    on_exit(fn -> OwnVM.stop(vm) end)
    module = Module.concat(__MODULE__, Fixture)
    run = &OwnVM.run(%{own_vm: vm, module: module, test: &1}, fn _ -> :ok end)

    assert run.(:"test passes") == :ok
    error = assert_raise ExUnit.AssertionError, fn -> run.(:"test fails") end
    assert error.left == 2 and error.right == 3
    assert catch_exit(run.(:"test ends")) == :ended
    assert_raise RuntimeError, "setup", fn -> run.(:"test has no setup") end
    assert_raise ExUnit.TimeoutError, fn -> run.(:"test takes too long") end
    assert catch_exit(run.(:"test is not there")) == {:no_result, :"test is not there"}
    assert run.(:"test passes") == :ok
  end
end

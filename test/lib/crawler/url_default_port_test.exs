defmodule Crawler.URLDefaultPortTest do
  # Sync because it changes the VM's default ports.
  use ExUnit.Case, async: false

  alias Crawler.URL.Plain

  for {scheme, standard} <- [{"http", 80}, {"https", 443}] do
    test "a join leaves the configured default port of #{scheme} to the general path" do
      base = "#{unquote(scheme)}://h.test:8080/a"
      assert {:ok, _url, _size} = Plain.join("b.js", base)
      on_exit(fn -> URI.default_port(unquote(scheme), unquote(standard)) end)
      URI.default_port(unquote(scheme), 8_080)
      assert Plain.join("b.js", base) == :error
      assert Plain.join("b.js", "#{unquote(scheme)}://h.test:#{unquote(standard)}/a") == :error
    end
  end
end

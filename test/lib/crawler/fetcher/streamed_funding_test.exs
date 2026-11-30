defmodule Crawler.Fetcher.StreamedFundingTest do
  use ExUnit.Case, async: true

  import Crawler.BodyFundingHelpers

  alias Crawler.Fetcher
  alias Crawler.Store

  # What the fetch layer reserves first, and the response structure beside it.
  @initial 65_536
  @overhead 16_384

  setup do
    scope = make_ref()
    on_exit(fn -> Store.dispose_scope(scope) end)
    %{scope: scope, observer: self()}
  end

  # Sizes below and above the first reservation, where the body must grow it.
  for size <- [1, 60_000, 65_536, 82_000, 150_000, 600_000, 1_999_999, 2_000_000],
      coding <- [:identity, :gzip] do
    test "a streamed #{coding} body of #{size} bytes is funded as it arrives and kept", c do
      size = unquote(size)
      test = self()

      url =
        serve(fn ->
          body = :crypto.strong_rand_bytes(size)
          send(test, {:sent, body})

          if unquote(coding) == :gzip,
            do: {"content-encoding: gzip\r\n", :zlib.gzip(body)},
            else: {"", body}
        end)

      run(c, url, [], fn owned ->
        grown = watch_growth(test, self())
        assert %Store.Page{body: body} = Fetcher.fetch(owned)
        :ok = :sys.remove(Store, grown)
        send(test, {:kept, body})
        :ok
      end)

      assert_received {:sent, body}
      assert_received {:kept, ^body}
      # The flattened copy is funded beside the chunks.
      if 2 * size > @initial, do: assert(Enum.max(received(:extended)) >= 2 * size + @overhead)
    end
  end
end

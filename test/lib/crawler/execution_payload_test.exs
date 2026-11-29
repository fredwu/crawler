defmodule Crawler.ExecutionPayloadTest do
  # Sync because it watches every message that the Store receives.
  use ExUnit.Case, async: false

  alias Crawler.Store

  defmodule Parser do
    @moduledoc false
    @behaviour Crawler.Parser.Spec

    def parse({:ok, page}), do: parse(page)

    def parse(%Store.Page{opts: %{extra: extra}} = page),
      do: {:ok, %{page | url: page.url <> String.duplicate("x", extra)}}

    def parse(other), do: other
  end

  for {name, extra, range} <-
        Enum.map(
          [
            nothing: {0, 0..200_000},
            binary: {1_000_000, 1_000_000..3_000_000}
          ],
          fn {name, {extra, range}} -> {name, extra, Macro.escape(range)} end
        ) do
    test "a queue worker's page is charged for what its parser added: #{name}" do
      test = self()
      scope = make_ref()
      on_exit(fn -> Store.dispose_scope(scope) end)
      body = "<p>" <> String.duplicate("page ", 20_000)

      adapter = fn request ->
        {request,
         Req.Response.new(status: 200, headers: [{"content-type", "text/html"}], body: body)}
      end

      watch = fn
        nil, {:in, {:"$gen_call", _, request}}, _name ->
          # A result without a page ends its execution without a credit.
          with {:finish_execution, _, _, %{}, bytes, _, _, _} <- request,
               do: send(test, {:returned, bytes})

          nil

        nil, _event, _name ->
          nil
      end

      :ok = :sys.install(Store, {watch, nil})
      on_exit(fn -> :sys.remove(Store, watch) end)

      {:ok, opts} =
        Crawler.crawl("https://payload.test/",
          scope: scope,
          parser: Parser,
          extra: unquote(extra),
          respect_robots: false,
          retries: 0,
          req_options: [adapter: adapter]
        )

      on_exit(fn -> Crawler.stop(opts) end)
      assert_receive {:returned, bytes}
      assert bytes in unquote(range)
    end
  end
end

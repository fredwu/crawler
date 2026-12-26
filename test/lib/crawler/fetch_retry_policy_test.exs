defmodule Crawler.FetchRetryPolicyTest do
  use ExUnit.Case, async: true

  import Crawler.TestHelpers

  alias Crawler.Deadline
  alias Crawler.Fetcher
  alias Crawler.Fetcher.Retrier
  alias Crawler.Fetcher.Retryable
  alias Crawler.Store

  @site "http://retry-policy.test"

  defmodule ObservedRetrier do
    @behaviour Crawler.Fetcher.Retrier.Spec

    def perform(fetch_url, opts) do
      result = Crawler.Fetcher.Retrier.perform(fetch_url, opts)
      send(opts.retry_observer, {:retried, opts.url, result})
      result
    end
  end

  defmodule SingleAttemptRetrier do
    @behaviour Crawler.Fetcher.Retrier.Spec

    def perform(fetch_url, opts) do
      result = fetch_url.()
      send(opts.retry_observer, {:single_attempt, opts.url, result})
      result
    end
  end

  defmodule ReqRetryModifier do
    @behaviour Crawler.Fetcher.Modifier.Spec

    def headers(_opts), do: []
    def opts(_opts), do: [retry: :transient, max_retries: 5, retry_delay: 0]
  end

  describe "page fetches" do
    test "a 429 is retried no sooner than its Retry-After allows" do
      hits = hits()
      test = self()

      adapter =
        respond(hits, fn
          "/page", 1 -> status(429, [{"retry-after", "1"}])
          "/page", _ -> html("ready")
        end)

      assert %Store.Page{body: "ready"} =
               fetch("/page", adapter,
                 retries: 1,
                 retry_sleep: &send(test, {:retry_sleep, &1})
               )

      assert_received {:retry_sleep, delay}
      assert delay >= 1_000
      assert length(times(hits, "/page")) == 2
    end

    test "a Retry-After that does not fit the deadline fails at once without a retry" do
      hits = hits()
      adapter = respond(hits, fn "/page", _ -> status(503, [{"retry-after", "120"}]) end)

      assert fetch("/page", adapter, retries: 3, attempt_timeout: 10_000) ==
               {:error, "Failed to fetch #{@site}/page, status code: 503"}

      assert length(times(hits, "/page")) == 1
    end

    test "a custom retrier replaces the default policy and receives the evidence" do
      hits = hits()
      adapter = respond(hits, fn "/page", _ -> status(503, [{"retry-after", "0"}]) end)

      assert {:error, _message} =
               fetch("/page", adapter,
                 retries: 3,
                 retrier: SingleAttemptRetrier,
                 retry_observer: self()
               )

      assert_received {:single_attempt, _url,
                       {:error,
                        %Retryable{status: 503, retry_after: 0, result: {:error, message}}}}

      assert message =~ "status code: 503"
      assert length(times(hits, "/page")) == 1
    end

    test "Req retry options from a modifier do not add a second retry layer" do
      hits = hits()
      adapter = respond(hits, fn "/page", _ -> status(503, []) end)

      assert {:error, _message} =
               fetch("/page", adapter,
                 retries: 1,
                 retry_base_delay: 0,
                 modifier: ReqRetryModifier
               )

      assert length(times(hits, "/page")) == 2
    end

    test "a permanent status or transport error is not retried" do
      hits = hits()

      adapter = fn request ->
        record(hits, request.url.path)

        case request.url.path do
          "/missing" -> {request, Req.Response.new(status: 404, body: "")}
          "/nxdomain" -> {request, %Req.TransportError{reason: :nxdomain}}
          "/timeout" -> {request, %Req.TransportError{reason: :timeout}}
        end
      end

      assert {:warn, _} = fetch("/missing", adapter, retries: 2, retry_base_delay: 0)
      assert {:error, _} = fetch("/nxdomain", adapter, retries: 2, retry_base_delay: 0)
      assert {:error, _} = fetch("/timeout", adapter, retries: 2, retry_base_delay: 0)
      assert length(times(hits, "/missing")) == 1
      assert length(times(hits, "/nxdomain")) == 1
      assert length(times(hits, "/timeout")) == 3
    end
  end

  describe "name resolution" do
    test "a failure is retried, and is not a blocked address" do
      for failure <- [{:error, :servfail}, {:error, :timeout}, {:ok, []}, []] do
        hits = hits()
        assert {:error, message} = resolve(hits, failure)
        assert message == "Failed to fetch #{@site}/page, reason: :dns_failure"
        assert length(times(hits, "retry-policy.test")) == 3
      end
    end

    test "a missing name and a blocked address are final" do
      for {answer, reason} <- [
            {{:error, :nxdomain}, "Failed to fetch #{@site}/page, reason: :nxdomain"},
            {[{10, 0, 0, 1}], {:ssrf_blocked, "retry-policy.test"}}
          ] do
        hits = hits()
        assert resolve(hits, answer) == {:error, reason}
        assert length(times(hits, "retry-policy.test")) == 1
      end
    end
  end

  describe "sitemap fetches" do
    test "a 503 sitemap is retried no sooner than its Retry-After allows" do
      hits = hits()
      test = self()

      adapter =
        respond(hits, fn
          "/map.xml", 1 -> status(503, [{"retry-after", "1"}])
          "/map.xml", _ -> urlset("/later")
          path, _ -> site_page(path)
        end)

      opts = crawl(adapter, retries: 1, retry_sleep: &send(test, {:retry_sleep, &1}))

      assert Store.find_processed({"#{@site}/later", opts.scope}).body == "later"
      assert_received {:retry_sleep, delay}
      assert delay >= 1_000
      assert length(times(hits, "/map.xml")) == 2
    end

    test "a sitemap Retry-After that does not fit the deadline fails without a retry" do
      hits = hits()

      adapter =
        respond(hits, fn
          "/map.xml", _ -> status(503, [{"retry-after", "120"}])
          path, _ -> site_page(path)
        end)

      crawl(adapter,
        retries: 3,
        attempt_timeout: 10_000,
        retrier: ObservedRetrier,
        retry_observer: self()
      )

      sitemap = "#{@site}/map.xml"

      assert_received {:retried, ^sitemap,
                       {:error, %Retryable{status: 503, retry_after: 120_000}}}

      assert length(times(hits, "/map.xml")) == 1
    end

    test "a custom retrier replaces the default sitemap policy" do
      hits = hits()

      adapter =
        respond(hits, fn
          "/map.xml", _ -> status(429, [{"retry-after", "0"}])
          path, _ -> site_page(path)
        end)

      crawl(adapter, retries: 3, retrier: SingleAttemptRetrier, retry_observer: self())
      sitemap = "#{@site}/map.xml"

      assert_received {:single_attempt, ^sitemap,
                       {:error,
                        %Retryable{
                          status: 429,
                          retry_after: 0,
                          result: {:error, {:http_status, 429}}
                        }}}

      assert length(times(hits, "/map.xml")) == 1
    end

    test "Req retry options from a modifier do not add a second sitemap retry layer" do
      hits = hits()

      adapter =
        respond(hits, fn
          "/map.xml", _ -> status(503, [])
          path, _ -> site_page(path)
        end)

      crawl(adapter, retries: 1, retry_base_delay: 0, modifier: ReqRetryModifier)
      assert length(times(hits, "/map.xml")) == 2
    end
  end

  defp fetch(path, adapter, extra) do
    Map.merge(
      %{
        url: @site <> path,
        scope: unique_scope("retry-policy-fetch"),
        depth: 0,
        html_tag: "a",
        store: Store,
        save_to: nil,
        respect_robots: false,
        retrier: Retrier,
        req_options: [adapter: adapter]
      },
      Map.new(extra)
    )
    |> Fetcher.fetch()
  end

  defp resolve(hits, answer) do
    resolver = fn name ->
      record(hits, name)
      answer
    end

    fetch("/page", Req.Finch,
      retries: 2,
      retry_base_delay: 0,
      allow_private_hosts: false,
      allow_unpinned_transport: false,
      dns_resolver: resolver
    )
  end

  defp crawl(adapter, extra) do
    {:ok, opts} =
      start_crawl(
        @site <> "/start",
        Keyword.merge(
          [
            store: Store,
            workers: 1,
            scope: unique_scope("retry-policy"),
            max_depths: 3,
            req_options: [adapter: adapter]
          ],
          extra
        )
      )

    await_idle(opts)
    opts
  end

  defp hits, do: start_supervised!({Agent, fn -> [] end}, id: make_ref())

  defp record(hits, path), do: Agent.update(hits, &[{path, Deadline.now()} | &1])

  defp times(hits, path) do
    hits
    |> Agent.get(& &1)
    |> Enum.reverse()
    |> Enum.flat_map(fn {hit, at} -> if hit == path, do: [at], else: [] end)
  end

  defp respond(hits, fun) do
    fn request ->
      path = request.url.path
      record(hits, path)
      {request, fun.(path, length(times(hits, path)))}
    end
  end

  defp site_page("/robots.txt"),
    do: Req.Response.new(status: 200, body: "User-agent: *\nSitemap: #{@site}/map.xml\n")

  defp site_page("/start"), do: html("start")
  defp site_page("/later"), do: html("later")

  defp status(code, headers), do: Req.Response.new(status: code, headers: headers, body: "")

  defp html(body),
    do: Req.Response.new(status: 200, headers: [{"content-type", "text/html"}], body: body)

  defp urlset(path) do
    Req.Response.new(
      status: 200,
      headers: [{"content-type", "application/xml"}],
      body: "<urlset><url><loc>#{@site}#{path}</loc></url></urlset>"
    )
  end
end

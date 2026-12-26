# Custom Modules

Pass custom modules to `:url_filter`, `:retrier`, `:modifier`, `:scraper`, `:parser`, or `:store` to customize crawl behaviour. Each hook implements a behaviour module.

## URL filter

Behaviour: `Crawler.Fetcher.UrlFilter.Spec` (default: `Crawler.Fetcher.UrlFilter`).

```elixir
defmodule CustomUrlFilter do
  @behaviour Crawler.Fetcher.UrlFilter.Spec

  @impl true
  def filter(url, _opts), do: {:ok, String.starts_with?(url, "https://elixir-lang.org/")}
end
```

Return values:

- `{:ok, true}` — allow the URL
- `{:ok, false}` — reject the URL
- `{:error, reason}` — report a filter failure; the URL is not fetched, and a [custom parser](#parser) gets this error

`Crawler.crawl/2` does not call the filter, so it returns `{:ok, opts}` for each of them. For the starting URL, `{:ok, false}` ends the run as `:rejected` and `{:error, reason}` ends it as `:failed`. See [Running Crawls](running-crawls.md#checking-progress-and-outcomes).

A redirect target is followed only when `filter/2` returns `{:ok, true}`. Network safety checks ([Crawl Policy](crawl-policy.md#ssrf-and-network-safety)) still apply regardless of a custom filter.

The default filter keeps ordinary links, image maps, and meta refreshes on the seed site: one leading `www.` label is ignored, and `http` on port 80 matches `https` on port 443. Scripts, stylesheets, images, and fonts may load from other hosts such as CDNs.

## Retrier

Behaviour: `Crawler.Fetcher.Retrier.Spec` (default: `Crawler.Fetcher.Retrier`).

```elixir
defmodule CustomRetrier do
  @behaviour Crawler.Fetcher.Retrier.Spec

  @impl true
  def perform(fetch_url, _opts), do: fetch_url.()
end
```

One retry policy covers pages, assets, sitemaps, and `robots.txt`. `opts.url` is the URL of the request, such as that of the `robots.txt` file:

- `fetch_url.()` returns `{:error, %Crawler.Fetcher.Retryable{}}` for transient failures (transport errors such as a timeout, a refused connection, or a DNS failure, or `408`, `429`, and `5xx` responses). Every other result is final, such as a host name that does not exist, a blocked address, a limit, or a `404`.
- `%Crawler.Fetcher.Retryable{}` includes `:status` and `:retry_after` (parsed `Retry-After` delay in milliseconds, when present).
- The default retrier performs up to `:retries` extra attempts. It waits for `:retry_after` if provided; otherwise it backs off by `:retry_base_delay * 2^n` milliseconds (capped at 30 seconds) with jitter over the upper half.
- If the required wait cannot complete before the attempt or run deadline, the fetch fails immediately.
- Callback and programming exceptions propagate without retrying.
- A custom retrier may return the `Retryable` tuple unchanged; the fetcher reports it as `{:error, reason}`.
- Req's own retry options (`:retry`, `:max_retries`, `:retry_delay`, `:retry_log_level`) are stripped from every request.

## Modifier

Behaviour: `Crawler.Fetcher.Modifier.Spec` (default: `Crawler.Fetcher.Modifier`).

```elixir
defmodule CustomModifier do
  @behaviour Crawler.Fetcher.Modifier.Spec

  @impl true
  def headers(_opts), do: [{"accept-language", "en"}]

  @impl true
  def opts(_opts), do: [connect_options: [timeout: 1_000]]
end
```

`headers/1` returns request headers and `opts/1` returns [Req request options](https://hexdocs.pm/req/Req.html#new/1-options).

Settings merge in this order (later values override earlier ones, and header names merge case-insensitively):

1. Req application defaults
2. Crawler fetch settings (`:timeout` as receive timeout and connect limit, and `:user_agent`)
3. Modifier `headers/1`
4. Modifier `opts/1`
5. Per-crawl `:req_options`

[Seed-origin isolation](crawl-policy.md#seed-origin-isolation-of-caller-data) applies to all of these settings, so what a modifier or `:req_options` adds to requests does not reach another origin.

## Scraper

Behaviour: `Crawler.Scraper.Spec` (default: `Crawler.Scraper`).

```elixir
defmodule CustomScraper do
  @behaviour Crawler.Scraper.Spec

  @impl true
  def scrape(%Crawler.Store.Page{url: url} = page) do
    IO.puts("Scraped #{url}")
    {:ok, page}
  end
end
```

## Parser

Behaviour: `Crawler.Parser.Spec` (default: `Crawler.Parser`).

```elixir
defmodule CustomParser do
  @behaviour Crawler.Parser.Spec

  @impl true
  def parse(%Crawler.Store.Page{} = page), do: Crawler.Parser.parse(page)
  def parse(_failure), do: :ok
end
```

`parse/1` receives each fetched `%Crawler.Store.Page{}`. When a fetch did not produce a page, it receives `{:error, reason}`, or `{:warn, message}` for a URL that the depth, the URL filter, or `robots.txt` refused. The default parser discovers links, enqueues them on the crawl dispatcher, and calls the configured `:scraper`. A custom parser can invoke `Crawler.Parser.parse_links/3` with its own link handler.

## Custom store

Pass a module to `:store` to keep page bodies outside the memory of `Crawler.Store`:

```elixir
defmodule FileStore do
  def add_page_data({url, _scope}, body, opts) do
    name = Base.url_encode64(:crypto.hash(:sha256, url), padding: false)
    File.write(Path.join(opts[:pages_dir], name), body)
  end
end

{:ok, opts} = Crawler.crawl("https://elixir-lang.org", store: FileStore, pages_dir: "/path/to/pages")
```

The module has one function, `add_page_data({url, scope}, body, opts)`. There is no behaviour module for it.

- **When**: once for each page or asset fetched with status `200` or `203`, before the parser and the scraper. After a redirect it is called for the requested URL and for the landing URL. A page that is [fetched again](running-crawls.md#pause-resume-and-stop) is stored again.
- **Where**: in the process of the page, so several calls run at the same time, and the time counts toward `:attempt_timeout`.
- **`body`**: the decoded body, which is UTF-8 for text and the raw bytes for other types.
- **`opts`**: the options of the crawl, with your own options, and `:url`, `:content_type`, `:headers`, `:html_tag`, and `:referrer_url` of the page.
- **Result**: `{:error, reason}` fails the page: it is not parsed, and a custom parser gets this error. Every other value is a success. An exception also fails the page. In both cases the crawl continues.

`Crawler.Store.find_processed/1` still finds the page, but without its body.

## Complete example

See [examples/google_search.ex](https://github.com/fredwu/crawler/blob/master/examples/google_search.ex) for an end-to-end example combining a custom URL filter and scraper to query a search results page and extract GitHub repository names and descriptions (enforcing exact HTTPS hosts and rejecting URL credentials).

Run the self-contained offline demo from a cloned repository:

```shell
mix run -e "Crawler.Example.GoogleSearch.run_demo()"
```

Live Google Search disallows `/search` in `robots.txt` under Crawler's default `respect_robots: true` policy. To run Crawler.Example.GoogleSearch.run/1 against your own permitted endpoint or fixture instead, pass `:url` and any needed options (such as `:req_options`, `:allow_private_hosts`, or `:allow_unpinned_transport`):

```elixir
Crawler.Example.GoogleSearch.run(
  url: "https://localhost:4000/search",
  allow_private_hosts: true
)
```

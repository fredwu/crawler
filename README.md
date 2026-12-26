# Crawler

[![Build Status](https://github.com/fredwu/crawler/actions/workflows/ci.yml/badge.svg)](https://github.com/fredwu/crawler/actions)
[![Module Version](https://img.shields.io/hexpm/v/crawler.svg)](https://hex.pm/packages/crawler)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/crawler/)
[![Total Download](https://img.shields.io/hexpm/dt/crawler.svg)](https://hex.pm/packages/crawler)
[![License](https://img.shields.io/hexpm/l/crawler.svg)](LICENSE.md)
[![Last Updated](https://img.shields.io/github/last-commit/fredwu/crawler.svg)](https://github.com/fredwu/crawler/commits/master)

A high-performance web crawler and scraper in Elixir with worker pooling and rate limiting via [OPQ](https://github.com/fredwu/opq).

## Features

- Crawl HTML pages, sitemaps, RSS/Atom feeds, and optional CSS, JavaScript, image, import-map, preload, and source-map assets.
- Enforce SSRF protection with DNS IP pinning, `robots.txt`, meta robots, `X-Robots-Tag`, browser-rule cookies, and seed-origin credential isolation.
- Save complete offline copies as atomically published managed archives or individual standalone snapshots.
- Customize URL filtering, retries, request headers/options, parsing, scraping, and storage through behaviour hooks.
- Bound every crawl by depth, page count, concurrency, rate, memory, work, and time limits with structured run and export status.
- Decode gzip/deflate bodies and transcode text responses to UTF-8 from BOM, HTTP charset, or document declarations.
- Pause, resume, stop, and share queues across concurrent crawls.

## Installation

Crawler requires Elixir 1.17 or later. Add `:crawler` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:crawler, "~> 1.6"}
  ]
end
```

## Quick Start

### Crawl and read stored pages

Crawling is asynchronous; keep the returned `opts` for status, control, and lookup calls. Pass `store: Crawler.Store` to retain fetched bodies in memory, and wait until the run is terminal before you read them:

```elixir
url = "https://elixir-lang.org"
{:ok, opts} = Crawler.crawl(url, max_depths: 2, store: Crawler.Store)

# Ask every 100 ms, for 10 minutes at most.
{:ok, status} =
  Stream.interval(100)
  |> Stream.take(6_000)
  |> Stream.map(fn _ -> Crawler.run_status(opts) end)
  |> Enum.find(&match?({:ok, %{terminal?: true}}, &1))

status.state # => :succeeded
page = Crawler.Store.find_processed({url, opts[:scope]})
urls = Crawler.Store.all_urls()
```

### Save an offline managed archive

Pass a fresh destination path to `:save_to` and wait until `Crawler.export_status/1` reports the end of the save. Read the files only when it is `:ready`:

```elixir
{:ok, opts} = Crawler.crawl("https://elixir-lang.org", save_to: "/path/to/new-archive")

{:ok, archive} =
  Stream.interval(100)
  |> Stream.take(6_000)
  |> Stream.map(fn _ -> Crawler.export_status(opts) end)
  |> Enum.find(&match?({:ok, %{state: s}} when s in [:ready, :failed, :limited, :cancelled], &1))

archive.state # => :ready
```

The parent directory must exist, and [the path has other rules](guides/archives-and-snapshots.md#path-policy). `archive.reason` tells why an archive is not ready.

### Hook in a custom scraper

```elixir
defmodule CustomScraper do
  @behaviour Crawler.Scraper.Spec

  @impl true
  def scrape(%Crawler.Store.Page{url: url} = page) do
    IO.puts("Scraped #{url}")
    {:ok, page}
  end
end

{:ok, opts} = Crawler.crawl("https://elixir-lang.org", scraper: CustomScraper)
```

### Pause, resume, and stop

```elixir
{:ok, opts} = Crawler.crawl("https://elixir-lang.org")
Crawler.pause(opts)
Crawler.resume(opts)
Crawler.stop(opts)
```

## Architecture

```mermaid
flowchart TD
    app(["Your application"])
    handler["<b>Crawler.QueueHandler</b><br/>admits URLs"]
    modifier{{"Modifier"}}
    store[("<b>Crawler.Store</b><br/>frontier, limits, status")]
    queue["<b>Crawler.Queue</b> (OPQ)<br/>worker pool, rate limit"]
    worker["<b>Crawler.Worker</b><br/>checks out one job"]
    fetcher["<b>Crawler.Fetcher</b><br/>robots.txt, decoding"]
    filter{{"URL filter"}}
    retrier{{"Retrier"}}
    http["<b>Crawler.HTTP</b> (Req)<br/>SSRF guard, redirects, cookies"]
    web(["Web"])
    pages[("<b>Crawler.Store.DB</b><br/>page table")]
    custom{{":store module"}}
    parser{{"Parser<br/>links via Crawler.Analysis"}}
    scraper{{"Scraper"}}
    export["<b>Crawler.Export</b><br/>rewrites links"]
    archive(["Offline archive"])

    app -->|"Crawler.crawl/2"| handler
    handler --- modifier
    handler -->|"prepared request"| store
    store -->|"ticket"| queue
    queue --> worker
    worker --> fetcher
    fetcher --- filter
    fetcher --- retrier
    fetcher --> http
    http <--> web
    fetcher -->|"page"| parser
    fetcher -->|"page"| pages
    fetcher -.-> custom
    parser --> scraper
    parser -.->|"linked URLs"| handler
    parser -.->|":save_to"| export
    export --> archive

    classDef hook fill:#fff3d6,stroke:#b7791f,color:#3d2a00
    classDef core fill:#e3edfb,stroke:#3b6fb6,color:#10233f
    classDef io fill:#e4f4e8,stroke:#3a8a52,color:#12331d
    class modifier,filter,retrier,parser,scraper,custom hook
    class handler,store,queue,worker,fetcher,http,pages,export core
    class app,web,archive io
```

Yellow hexagons are replaceable behaviour hooks; dotted lines are optional paths.

- Queue admission feeds `Crawler.Store`, which manages the bounded frontier, run authority, retained-memory budget, ETS page table, and export status.
- Each crawl queue supervises OPQ worker pools and rate limits, checking out jobs from the Store for execution.
- `Crawler.Fetcher` enforces URL filtering, robots rules, and retries; `Crawler.HTTP` applies SSRF/IP-pinning checks, redirect validation, and per-scope cookies.
- `Crawler.Parser` extracts links through `Crawler.Analysis` and invokes the configured `:scraper`.
- With `:save_to`, the export pipeline stages fetched sources, rewrites links to local paths, and publishes archives atomically.

## Guides

| Guide | Topics |
| --- | --- |
| [Running Crawls](guides/running-crawls.md) | Lifecycle, `run_status/1`, page identity, storage, pause/resume/stop, shared queues |
| [Options and Limits](guides/options-and-limits.md) | Crawl options, validation, resource/time limits, memory budget, adapter funding |
| [Archives and Snapshots](guides/archives-and-snapshots.md) | Managed archives, path policy, `export_status/1`, recovery after a killed VM, `Crawler.Snapper`, `Crawler.Analysis` |
| [Crawl Policy](guides/crawl-policy.md) | SSRF and DNS IP pinning, `robots.txt`, response decoding, cookies, credentials, redirects |
| [Custom Modules](guides/custom-modules.md) | URL filters, retriers, modifiers, scrapers, parsers, custom stores, example app |
| [Development](guides/development.md) | Toolchain, verification commands, CI workflow, testing conventions |

See also the [HexDocs API reference](https://hexdocs.pm/crawler/), [CHANGELOG.md](CHANGELOG.md), and [LICENSE.md](LICENSE.md).

## Copyright and License

Copyright (c) 2016 Fred Wu. Released under the [MIT License](LICENSE.md).

Maintained by [Fred Wu](https://github.com/fredwu) — maker of [Hourbun](https://hourbun.com), simple time tracking and invoicing for freelancers and dev teams.

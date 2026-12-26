# Running Crawls

## Asynchronous lifecycle

`Crawler.crawl/2` puts the starting URL in the queue and returns. The [README](../README.md#quick-start) has complete examples that wait for stored pages and for an archive.

Keep the returned `opts` map. Every status, control, and lookup function uses it to identify the crawl's scope and run generation.

### What `Crawler.crawl/2` returns

| Result | Meaning |
| --- | --- |
| `{:ok, opts}` | The starting URL was accepted. It is not fetched yet. The result is the same when the scope already has this page; it is then not fetched again. |
| `{:error, {:ssrf_blocked, host}}` | The starting URL has a blocked IP address or local host name. See [Blocked addresses](#blocked-addresses). |
| `{:error, {:unpinned_transport, kind}}` | The request options need [`allow_unpinned_transport: true`](crawl-policy.md#unpinned-transports-allow_unpinned_transport). |
| `{:error, {:request_preparation, reason}}` | Crawler or Req does not accept the request options. For example, `:follow_redirects` gives `:unsupported_follow_redirects`. |
| `{:error, %{url: url}}` | The starting URL is not an `http` or `https` URL with a host. The error is an exception struct. |
| `{:error, {:limit, key}}` | A limit has no room for the starting URL, for example `:max_pages` in a scope that already has that number of pages. |
| `{:error, {:deadline, kind}}` | The deadline of the run, or of the calling work, has passed. |
| `{:error, {:queue_unavailable, queue}}` | The `:queue` does not exist or has stopped. |
| `{:error, {:queue_capacity_conflict, capacity}}` | The shared queue already runs with another `:max_queue_tickets` value. |
| `{:error, :stale}` | The options belong to a stopped or replaced run. |

An option with an [invalid value](options-and-limits.md#option-validation) raises `ArgumentError`.

All later errors, such as a `404`, a `robots.txt` rule, a URL filter, or a failed DNS lookup, are not in this result. Read them as the next section shows.

### Checking progress and outcomes

`Crawler.running?(opts)` tells whether the crawl still has work. `false` does not mean success, and a paused crawl also returns `false`. A crawl that its run deadline or a limit of the whole run ended returns `false` at once, although work that has started can still end.

For the outcome, call `Crawler.run_status(opts)`. It returns `{:ok, status}`, or `{:error, :stale}` when `opts` belongs to a stopped or replaced run.

| Field | Description |
| --- | --- |
| `:state` | `:running` or `:paused` while the run has work. Then `:limited` when a limit or deadline was reached, or else the outcome of the starting URL: `:succeeded`, `:failed`, `:rejected`, or `:cancelled`. |
| `:root_status` | Outcome of the starting URL: one of those four or `:limited`. `nil` until it ends. |
| `:reason` | `{:limit, key}` or `{:deadline, kind}` as soon as one was reached. Otherwise `:root_failed`, `:root_rejected`, or `:root_cancelled` when the starting URL did not succeed, or `nil`. |
| `:reported_limit` | The first `{:limit, key}` or `{:deadline, kind}` of the run, or `nil`. |
| `:running?` | `true` while the run has work and is not paused. |
| `:paused?` | `true` while the queue is paused. |
| `:terminal?` | `true` when all work of the run has ended. A run deadline, or a limit of the whole run, sets `:state` to `:limited` before that. |
| `:pending` | Number of jobs that wait. |
| `:inflight` | Number of jobs that run. |

- `:succeeded` means that the starting URL succeeded. It says nothing about linked pages.
- `:rejected` means that a rule or the server refused the starting URL: `robots.txt`, the URL filter, a refused redirect, any other status than `200` and `203` that is not retried, such as `404`, or an unsupported content encoding.
- `:failed` means that it could not be fetched or processed: a status such as `503` after the last retry, a transport or DNS error, a blocked address, too many redirects, or an error of a custom module.
- `max_pages: n` gives `:limited` with `{:limit, :max_pages}` when the crawl finds more pages than `n`. The pages that it fetched are complete.

The status has no more detail than this. For the exact error of each URL, pass a [custom parser](custom-modules.md#parser), or read the debug log.

### Blocked addresses

[Network safety](crawl-policy.md#ssrf-and-network-safety) blocks a request to a non-global address. How you see it depends on the URL:

| Blocked URL | Result |
| --- | --- |
| Starting URL with an IP address or a local name such as `localhost` | `Crawler.crawl/2` returns `{:error, {:ssrf_blocked, host}}`. |
| Starting URL with a name that resolves to a blocked address | The run ends as `:rejected`, because its `robots.txt` cannot be read. With `respect_robots: false` it ends as `:failed`. |
| Redirect of the starting URL to a blocked address | The run ends as `:failed`. |
| Linked page or asset | It is not fetched, and the crawl continues. |

## Page identity

Page identity follows browser semantics:

- Equivalent spellings of a host or an escaped path share one page.
- URL fragments (`#section`) are dropped and are not part of page identity.
- `http` and `https`, userinfo, path case, encoded slashes (`%2F`), empty queries (`?`), and query parameter order stay separate pages.
- When an allowed redirect lands on another URL, the fetched page is stored under both the requested URL and the landing URL.

## Storing and reading pages

How fetched page bodies are retained depends on `:store`:

- **`store: nil` (default)**: The Store ETS page table records each seen URL without storing its body or options. Use this when processing pages via a custom `:scraper`, custom `:parser`, or `:save_to` archive.
- **`store: Crawler.Store`**: Retains processed page bodies and metadata in the Store ETS page table.
- **Custom `:store` module**: Calls your module's `add_page_data/3` callback. See [Custom Modules](custom-modules.md).

Read them from `Crawler.Store`:

- `Crawler.Store.find_processed({url, opts[:scope]})` returns a `%Crawler.Store.Page{}`, or `nil` when the page is not processed.
- `Crawler.Store.all_urls()` returns the recorded URLs of all crawls.

To save an offline copy with rewritten local links instead of holding bodies in memory, pass `:save_to`. See [Archives and Snapshots](archives-and-snapshots.md).

## Pause, resume, and stop

```elixir
{:ok, opts} = Crawler.crawl("https://elixir-lang.org")

Crawler.running?(opts) # => true
Crawler.pause(opts)
Crawler.running?(opts) # => false
Crawler.resume(opts)
Crawler.running?(opts) # => true
Crawler.stop(opts)
Crawler.running?(opts) # => false
```

- **Pausing** stops new queue dispatches. Jobs that have already started can still finish. Pausing does not extend `:run_timeout`.
- **Stopping** (`Crawler.stop/1`) drops the scope's URLs, counters, and in-flight page slots. When the crawl started its own queue, `stop/1` also shuts down that queue, its workers, and its rate limiter. Pass the `opts` returned by `Crawler.crawl/2`.
- **Normal completion**: A crawl that finishes on its own preserves pages stored with `:store`.
- **Retrying failed URLs**: A failed URL is attempted once per crawl. Once the crawl becomes idle, a subsequent `Crawler.crawl/2` in the same scope can fetch that URL again without `:force`.

## Store restarts

If `Crawler.Store` restarts:

- Queues started by Crawler stop automatically; start a new crawl.
- Caller-created queues keep running, but their in-flight jobs from before the restart cannot mutate the new Store state.

## Multiple crawls and shared queues

Multiple crawls can share one caller-created `OPQ` queue:

```elixir
{:ok, queue} = OPQ.init(worker: Crawler.Dispatcher.Worker, workers: 2)

{:ok, opts_a} = Crawler.crawl("https://elixir-lang.org", queue: queue)
{:ok, opts_b} = Crawler.crawl("https://github.com", queue: queue)
```

- `:queue` accepts an `OPQ` pid or a registered process name.
- `Crawler.stop/1` does not stop a queue created by the caller.
- To share a queue that Crawler started, pass `queue: opts[:queue]` from the first crawl. Stopping the crawl that owns the queue shuts the queue down; other crawls on that queue stop making progress, while their stored pages remain readable.

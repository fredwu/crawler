# Running Crawls

## Asynchronous lifecycle

`Crawler.crawl/2` starts a crawl asynchronously and returns `{:ok, opts}` (or an admission error):

```elixir
url = "https://elixir-lang.org"
{:ok, opts} = Crawler.crawl(url, max_depths: 2, store: Crawler.Store)
```

Keep the returned `opts` map. Every status, control, and lookup function uses it to identify the crawl's scope and run generation.

### Checking progress and outcomes

`Crawler.running?(opts)` reports whether the crawl currently has active work. It reports inactivity, not success: a paused crawl also returns `false`.

For the authoritative run outcome, call `Crawler.run_status(opts)`. It returns `{:ok, status}` or `{:error, :stale}` (when `opts` belongs to a stopped or replaced run).

| Field | Description |
| --- | --- |
| `:state` | `:running` or `:paused` while active; then the root outcome (`:succeeded`, `:failed`, `:rejected`, or `:cancelled`), or `:limited` when a limit or deadline stopped the run. |
| `:root_status` | Outcome of the root URL (`:succeeded`, `:failed`, `:rejected`, `:cancelled`, or in-progress state). |
| `:reported_limit` | First limit or deadline reason recorded for the run, or `nil`. |
| `:reason` | Detailed failure, rejection, cancellation, or limit reason when present. |
| `:running?` | `true` while work is actively executing. |
| `:paused?` | `true` while queue dispatch is paused. |
| `:terminal?` | `true` once the run has reached a final state. |
| `:pending` | Count of admitted jobs waiting in the frontier. |
| `:inflight` | Count of jobs currently executing. |

A root outcome of `:succeeded` means the starting URL succeeded; it does not guarantee that every linked page succeeded.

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

Read retained pages and seen URLs from `Crawler.Store`:

```elixir
# Returns %Crawler.Store.Page{} or nil if not processed
page = Crawler.Store.find_processed({url, opts[:scope]})

# Returns all recorded URLs in the page table
urls = Crawler.Store.all_urls()
```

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

- **Pausing** stops new queue dispatches. Requests that have already started can still finish. Pausing does not extend `:run_timeout`.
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

- `:queue` accepts an `OPQ` pid or a registered process name. An unavailable named queue returns `{:error, {:queue_unavailable, name}}`.
- `Crawler.stop/1` does not stop a queue created by the caller. If a caller-created queue has already stopped, `Crawler.crawl/2` does not run the crawl.
- To share a queue that Crawler started, pass `queue: opts[:queue]` from the first crawl. Stopping the crawl that owns the queue shuts the queue down; other crawls on that queue stop making progress, while their stored pages remain readable.

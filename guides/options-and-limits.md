# Options and Limits

Pass options directly to `Crawler.crawl/2`, or configure application defaults under `config :crawler`.

## Crawl options

| Option | Default | Meaning |
| --- | --- | --- |
| `:assets` | `[]` | Asset types to fetch: `"css"`, `"js"`, `"images"`. |
| `:javascript_goal` | `:module` | Source goal for a direct JavaScript crawl (`:module` or `:script`). HTML script references select their goal from their script type. |
| `:save_to` | `nil` | Fresh destination path for a [managed archive](archives-and-snapshots.md). |
| `:workers` | `10` | Maximum concurrent workers. |
| `:interval` | `0` | Milliseconds between dispatches; `0` disables rate limiting. |
| `:max_depths` | `3` | Maximum link depth to crawl. |
| `:max_pages` | `:infinity` | Maximum number of pages in the scope. |
| `:timeout` | `5_000` | HTTP receive timeout in milliseconds, or `:infinity`. It is also the limit to resolve the host with the system resolver and connect, unless `:req_options` or a modifier sets `connect_options: [timeout: ms]`. Not a full-fetch deadline; see `:attempt_timeout`. |
| `:retries` | `2` | Extra attempts after a transient failure. See [Custom Modules](custom-modules.md#retrier). |
| `:retry_base_delay` | `1_000` | Base backoff in milliseconds for the default retrier. |
| `:store` | `nil` | `Crawler.Store` to retain page bodies, or a [custom module](custom-modules.md#custom-store). |
| `:force` | `false` | Reset the scope before a root crawl: remove its pages, counters, and cookies, and start a new run deadline. |
| `:scope` | unique per crawl | Seen URLs, cookies, and `:max_pages` belong to one scope. Pass the same scope to share them across crawls. |
| `:user_agent` | `"Crawler/<version> (https://github.com/fredwu/crawler)"` | `User-Agent` header. Its product token selects the `robots.txt` group. |
| `:respect_robots` | `true` | Honour `robots.txt`, `nofollow`, meta robots, and `X-Robots-Tag`. See [Crawl Policy](crawl-policy.md#robots). |
| `:allow_private_hosts` | `false` | Permit requests to loopback, private, link-local, metadata, and other non-global hosts. See [Crawl Policy](crawl-policy.md#ssrf-and-network-safety). |
| `:allow_unpinned_transport` | `false` | Permit caller-owned transports (`:finch`, `:finch_request`, proxies, custom `:adapter`, `:unix_socket`) that bypass DNS IP pinning. See [Crawl Policy](crawl-policy.md#ssrf-and-network-safety). |
| `:dns_resolver` | `nil` | Function that resolves a host name in place of the system resolver. See [Crawl Policy](crawl-policy.md#dns-ip-pinning). |
| `:max_body` | `10_485_760` | Maximum decoded response size in bytes. Larger responses are discarded without retry. |
| `:url_filter` | `Crawler.Fetcher.UrlFilter` | URL filter module. See [Custom Modules](custom-modules.md#url-filter). |
| `:retrier` | `Crawler.Fetcher.Retrier` | Retry policy module. See [Custom Modules](custom-modules.md#retrier). |
| `:modifier` | `Crawler.Fetcher.Modifier` | Request header and option module. See [Custom Modules](custom-modules.md#modifier). |
| `:req_options` | `[]` | Advanced [Req request options](https://hexdocs.pm/req/Req.html#new/1-options). Req retry options are stripped. |
| `:scraper` | `Crawler.Scraper` | Scraper module called with each parsed page. |
| `:parser` | `Crawler.Parser` | Parser module. |
| `:encode_uri` | `false` | Apply `URI.encode/1` to the URL before crawling. |
| `:queue` | `nil` | An `OPQ` pid or registered name to share a queue. See [Running Crawls](running-crawls.md#multiple-crawls-and-shared-queues). |

### Application settings

Crawler reads these settings from `config :crawler` when the application starts. They apply to all crawls:

| Setting | Default | Meaning |
| --- | --- | --- |
| `:max_pools` | `512` | Maximum number of open connection pools. There is one for each origin, or one for each of its addresses in use, and set of connection options. A pool closes after 60 seconds without a request, or earlier when a new pool needs its place. A pool counts until its connections are closed, and a request that needs its place waits for that as a part of its time to connect. When all pools are in use, or the wait takes too long, a request to another origin fails with the transient transport reason `:pool_exhausted`. |
| `:dns_cache_ttl` | `30_000` | Milliseconds that resolved addresses are kept, or `0`. See [Crawl Policy](crawl-policy.md#dns-ip-pinning). |

### Option validation

Invalid options raise `ArgumentError`:

- `:workers` must be a positive integer.
- `:max_depths`, `:interval`, `:retries`, `:retry_base_delay`, and `:max_body` must be non-negative integers.
- `:max_pages` and `:timeout` must be a non-negative integer or `:infinity`.
- `:allow_private_hosts` and `:allow_unpinned_transport` must be booleans.
- Every limit, deadline, and TTL option below must be a positive integer.

## Limits and deadlines

Every crawl is bounded by resource, work, and time limits. All values below can be passed per crawl or set under `config :crawler`.

| Option | Default | Meaning |
| --- | --- | --- |
| `:attempt_timeout` | `30_000` | Deadline in milliseconds for one fetch attempt, including redirects, retry waits, decoding, and analysis. |
| `:run_timeout` | `600_000` | Deadline in milliseconds for the whole run. Pausing does not extend it. |
| `:robots_failure_ttl` | `60_000` | Milliseconds that a `robots.txt` fetch that failed after its retries disallows its origin. |
| `:max_pending` | `5_000` | Admitted jobs waiting to run. |
| `:max_frontier_bytes` | `16_777_216` | Bytes kept by waiting jobs in the frontier. |
| `:max_representations` | `10_000` | Distinct effective requests (URL plus credentials and headers). |
| `:max_interpretations` | `20_000` | Jobs retained by the run, one per URL and interpretation context (script goal or stylesheet context), and one more for each later visit at a smaller depth if the earlier job has started. |
| `:max_retained_bytes` | `67_108_864` | Retained memory for responses, analysis, and archive bookkeeping. Also triggered when one page analysis exceeds 2,000,000 terms. |
| `:max_queue_tickets` | `32` | Outstanding Crawler notifications on one queue. |
| `:max_tracked_queues` | `1_024` | Queues tracked by Crawler at once. |
| `:max_control_documents` | `128` | Sitemap documents. `robots.txt` files do not count. |
| `:max_control_bytes` | `33_554_432` | Total decoded bytes of all `robots.txt` and sitemap responses, with their redirects and retries. |
| `:max_control_depth` | `16` | Nested sitemap index depth. |
| `:max_control_entries` | `50_000` | Addresses in one sitemap or feed, also of other sites. The pages and images that Crawler takes from them wait as jobs, so `:max_pending` and `:max_interpretations` also limit them. |
| `:max_control_tokens` | `2_000_000` | XML tokens (such as tags and texts) or lines in one sitemap or feed: 40 for each of 50,000 entries. |
| `:max_control_token_bytes` | `65_536` | Bytes in one token or address inside a sitemap or feed. |
| `:max_analysis_bytes` | `41_943_040` | Memory budget to analyze one document and maximum size of its rewritten output. |
| `:max_analysis_regions` | `100_000` | Source regions in one document. |
| `:max_analysis_depth` | `16` | Nesting depth of source regions. |
| `:max_analysis_facts` | `200_000` | Source facts in one document. |
| `:max_analysis_occurrences` | `100_000` | Reference occurrences in one document. |
| `:max_analysis_edits` | `100_000` | Reference rewrites in one document. |
| `:max_xml_depth` | `256` | XML element depth. |
| `:max_xml_tokens` | `100_000` | XML tokens in one document that is not a sitemap or feed. |
| `:max_xml_attributes` | `1_024` | Attributes on one XML element. |
| `:max_css_work` | `100_000` | CSS graph work for one stylesheet group. |
| `:max_css_pictures` | `10_000` | Resolved CSS images in one stylesheet group. |
| `:max_css_depth` | `256` | CSS graph depth. |
| `:max_manifest_bytes` | `16_777_216` | Archive manifest bookkeeping (~3 KB for a small page). |
| `:max_artifacts` | `10_000` | Published files in an archive. |
| `:max_edges` | `100_000` | References between archive files. |
| `:max_staged_bytes` | `1_073_741_824` | Disk bytes staged by an archive (each page counts for source and output). |
| `:max_staged_metadata_bytes` | `134_217_728` | Disk bytes of staged archive metadata. |
| `:max_file_bytes` | `33_554_432` | Bytes of one staged archive file. |
| `:max_files` | `20_000` | Staged archive files (a page uses up to three: source, analysis, output). |
| `:max_fs_entries` | `40_000` | Entries in the archive filesystem journal. |
| `:max_fs_journal_bytes` | `8_388_608` | Bytes in the archive filesystem journal. |
| `:max_cookies` | `3_000` | Cookies in the scope jar; oldest cookie is evicted first. |
| `:max_cookies_per_site` | `180` | Cookies per registrable site. |
| `:max_cookie_bytes` | `4_096` | Bytes of one `Set-Cookie` value; larger values are rejected. |
| `:max_cookie_jar_bytes` | `1_048_576` | Total serialized cookie bytes in the scope jar. |
| `:max_cookie_updates` | `256` | `Set-Cookie` headers read from one response. |

## Error shapes

- Reached limits stop the affected work with `{:error, {:limit, key}}`.
- Expired deadlines return `{:error, {:deadline, :attempt}}` or `{:error, {:deadline, :run}}`.

`Crawler.crawl/2` can return these errors immediately at admission. Errors that occur during execution are reported through `Crawler.run_status/1` and `Crawler.export_status/1`. The default retrier does not retry limit or deadline errors.

## Memory budget, eviction, and turn-taking

- **Shared 64 MiB budget**: All crawls share one 64 MiB retained-memory budget in `Crawler.Store`. A crawl's `:max_retained_bytes` bounds that crawl inside the shared budget and cannot enlarge it.
- **LRU eviction**: A fetched response stays cached in memory while room exists so other references can reuse it. When memory runs low, the least recently used response is evicted first. Later references read it from the staged archive or re-fetch it. Pages retained by `:store` stay in memory.
- **Turn-taking and giving way**: Work waiting for memory credit blocks within its deadline. If every active job is waiting, younger jobs that have not stored a page yet give way to the oldest job and re-run later within the same attempt. That can repeat a request, except for a response that set a cookie.
- **Queue-ticket startup ceiling**: The queue-ticket service reads `:max_queue_tickets` and `:max_tracked_queues` from the application environment when it starts. Per-crawl options can lower these ceilings but cannot raise them above the startup values.

## Streaming vs full-body adapter funding

With a streaming adapter (such as the default Finch adapter), response bytes are funded from the memory budget as chunks arrive.

With an adapter that delivers the full body at once (such as `Req.Test` or a custom `:adapter` in `:req_options`), Crawler reserves `:max_body` bytes before each request starts. Under the default 10 MiB `:max_body` and 64 MiB shared budget, roughly five such requests run concurrently while others wait. Lowering `:max_body` increases concurrency for full-body adapters.

# Crawl Policy

## SSRF and network safety

Crawler enforces network safety by default across pages, redirects, subresources, `robots.txt`, and sitemaps. These checks cannot be bypassed by a custom `:url_filter`.

### Private-host blocking (`:allow_private_hosts`)

`:allow_private_hosts` defaults to `false`. Unless explicitly enabled, Crawler blocks each request to a non-global host with the reason `{:ssrf_blocked, target}`. [Running Crawls](running-crawls.md#blocked-addresses) describes how a crawl reports it. Blocked are:

- Local hostnames: `localhost`, `*.localhost`, and `*.local`
- Loopback: `127.0.0.0/8` and `::1`
- RFC 1918 private networks: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`
- Link-local and cloud metadata ranges: `169.254.0.0/16` and `fe80::/10`
- Unspecified addresses: `0.0.0.0/8` and `::`
- CGNAT: `100.64.0.0/10`
- IPv6 unique-local addresses (`fc00::/7`, including AWS IPv6 metadata `fd00:ec2::254`)
- Multicast, reserved, documentation, and benchmarking ranges
- IPv4-mapped IPv6 (`::ffff:0:0/96`) and NAT64 (`64:ff9b::/96`) addresses wrapping any non-global IPv4 address
- Deprecated IPv4-compatible IPv6 addresses (`::a.b.c.d`), 6to4 (`2002::/16` and its relays in `192.88.99.0/24`), and the IETF protocol block `2001::/23`, which has Teredo, rejected unconditionally

Set `allow_private_hosts: true` only when intentionally crawling local or private-network targets.

### DNS IP pinning

When both `:allow_private_hosts` and `:allow_unpinned_transport` are `false`, Crawler resolves DNS at the Finch transport boundary before opening a socket:

- If **any** returned address is non-global, the request is blocked with the reason `{:ssrf_blocked, host}`.
- Otherwise, Crawler pins the socket connection directly to a validated IP address while preserving the original `Host` header and TLS SNI `hostname`. This prevents DNS rebinding between validation and connection.
- If an address does not accept a connection, Crawler tries the next one (at most eight) within the same connect limit. After a connection was made, a failure never moves the request to another address.
- A name that does not exist fails with the transport reason `:nxdomain`, which is final. An empty answer or a resolver failure (`:dns_failure`) and a lookup that takes too long (`:dns_timeout`) are transient, so the default retrier tries them again.

Requests for the same host share one lookup, and its validated addresses are kept for 30 seconds, for at most 1,024 hosts. Failures and rejected answers are not kept. Set `config :crawler, dns_cache_ttl: 0` to keep no answers.

A `:dns_resolver` option replaces the system resolver for that crawl. It is a function that gets the host name and returns a list of `:inet` address tuples, `{:ok, addresses}`, `{:error, :nxdomain}`, or `{:error, reason}`. It runs in the process of each request, its answers must pass the same checks, and they are neither kept nor shared with other crawls. `:timeout` does not stop it, so it must limit its own time. Only the [deadline](options-and-limits.md#limits-and-deadlines) of the attempt or of the run, whichever is earlier, ends a resolver that does not return.

### Unpinned transports (`:allow_unpinned_transport`)

`:allow_unpinned_transport` defaults to `false`. Transports that bypass Crawler's socket-level IP pinning are refused with `{:error, {:unpinned_transport, kind}}`:

- Caller-owned `:finch` named pools (`:finch`)
- Custom `:finch_request` callbacks (`:finch_request`)
- HTTP proxies configured via `connect_options: [proxy: ...]` (`:proxy`)
- Custom `:adapter` functions or modules (`:adapter`)
- Unix domain sockets via `:unix_socket` (`:unix_socket`)

Set `allow_unpinned_transport: true` to opt in to those transports. Doing so delegates connect-time IP pinning to the caller, while URL, redirect-hop, and literal-IP checks remain active unless `allow_private_hosts: true` is also set.

In-memory `plug:` adapters (such as `Req.Test`) do not open network sockets and are exempt from `:allow_unpinned_transport`.

## Robots

With `respect_robots: true` (the default):

- Crawler fetches `robots.txt` once per origin and scope. The product token of `:user_agent` selects the matching rule group.
- A transient failure is retried with the [retry policy](custom-modules.md#retrier) of pages. The rules below apply to the result after the last retry.
- A `4xx` response allows crawling that origin, also a `408` or a `429`.
- Non-`2xx`/non-`4xx` responses, transport failures, and invalid `robots.txt` encodings (`:invalid_robots_encoding`) disallow that origin for `:robots_failure_ttl` milliseconds, after which the next check re-fetches `robots.txt`.
- Pages of one origin wait for one `robots.txt` fetch, each until its own deadline. If the attempt that makes the fetch ends first, a page that waits makes the fetch.
- The size of a `robots.txt` file is limited by `:max_analysis_bytes`, of which each byte of the file uses 32. The default accepts 1.2 MiB, with any number and length of lines. A larger file ends the page with `{:error, {:limit, :max_analysis_bytes}}`.
- Redirects to disallowed URLs are refused.
- Crawler discovers and crawls sitemaps listed in the seed site's `robots.txt` (sitemap indexes, text lists, and RSS/Atom feeds). Sitemap files do not consume `:max_pages` slots.
- Crawler also reads a sitemap or a feed that a page links to, when its media type is XML, RSS, Atom, or RDF.
- A document is a sitemap or a feed when its first element is `urlset`, `sitemapindex`, `rss`, `feed`, or `RDF`. It does not have to be well-formed XML: a raw `&`, a missing end tag, or an unquoted attribute does not hide its addresses. An archive keeps the text of the author.
- Other XML must be well-formed, and gives no sitemap addresses.
- Page-level `nofollow`, meta robots directives, and `X-Robots-Tag` headers are honoured.

Set `respect_robots: false` to skip robots checks and avoid fetching `robots.txt`.

## Responses

- **Media-type gating**: Crawler interprets each response by its declared media type—stylesheets only for CSS, scripts only for JavaScript, and HTML only when declared as HTML. A response without a `Content-Type` header is not treated as HTML.
- **Compression**: `gzip` and `deflate` response bodies are decompressed up to `:max_body`. All members of a `gzip` body are read. Bytes after the last member that do not start another one are ignored.
- **Empty and unread bodies**: A body without bytes is empty, whatever its `Content-Encoding`. The body of a followed redirect, and of a `robots.txt` response other than `2xx`, is not read, so it can have an unknown or corrupt encoding. `:max_body` still limits it.
- **Character encoding**: Text responses are transcoded to UTF-8 from their BOM, HTTP `charset` parameter, or document declaration before parsing and saving.

## Cookies and credentials

Each crawl scope maintains an isolated cookie jar governed by browser rules:

- Enforces `SameSite` (`Lax` by default), `Secure`, `__Host-` and `__Secure-` cookie prefixes, `Partitioned`, and the request's credentials mode (for example from HTML `crossorigin`).
- Ignores an empty `Domain`. A `Domain` that is the IP address or the public suffix of the host itself keeps the cookie on that host only.
- Accepts any cookie name of printable ASCII characters, such as `cart[0]`.
- Rebuilds the `Cookie` header from the live jar on every redirect hop.
- Resetting a scope with `force: true` clears its cookie jar.
- Does not send a cookie whose value has bytes outside ASCII, such as `city=Zürich`, because the HTTP/1 client cannot send them. The cookie still replaces or deletes an earlier one with its name.

### Seed-origin isolation of caller data

What you put in requests is sent only while the scheme, host, and effective port match the seed origin:

- Credentials: `Authorization`, custom request headers, the caller `Cookie` header, `:auth`, `:aws_sigv4`, and a client certificate in `connect_options: [transport_opts: ...]`
- Parameters: `:params` and `:path_params`
- Bodies: `:form`, `:form_multipart`, `:json`, and `:body`

A request to another origin, such as a third party's image, is made without them. `User-Agent`, `Accept`, and `Accept-Language` are always sent.

A redirect that leaves the seed origin, which includes an HTTPS-to-HTTP downgrade or a port change, drops the credentials for the rest of the chain. If the next request would still have a caller body, as after a `307` or `308`, the redirect is refused with `{:error, {:redirect_rejected, url}}`. Crawler follows the location that it checked, also if a response step changes it. It does not enable Req's `:redirect_trusted`, and setting it does not widen this policy.

The rule also applies after your request and response steps, to the first request and to each redirect hop:

- A step that moves a request with caller parameters or a caller body to another origin ends it with `{:error, {:request_preparation, :caller_data_off_origin}}`. A body that a step adds to the first request of another origin does the same, and one that it adds to a later hop is refused like a redirect.
- A step that moves a request without them drops the credentials, for the rest of the chain. The new address must pass the network safety checks.
- Credentials that a step adds to a request of another origin are removed. Only the cookies of the crawl's own jar are sent.
- A step that writes data directly into a URL is your own responsibility, because Crawler cannot tell that data from the address of the page.

The rule covers the request that Crawler gives to the transport. What a transport of your own adds to it, after you opt in with `:allow_unpinned_transport`, is up to you.

### Inspecting cookie outcomes

Call `Crawler.cookie_outcome(opts)` to inspect cookie-jar activity:

- `{:ok, nil}` before the first cookie save
- `{:ok, outcome}` for the latest save
- `{:error, :stale}` for a stopped or replaced run

The redacted `outcome` map contains `:status` (`:ok` or `:limited`), `:processed`, `:expired`, `:evicted`, `:rejected`, `:unprocessed?`, and `:limits`. Cookie values and domains are omitted.

## Redirects

Crawler follows up to 5 redirects per request. Every redirect hop must pass the URL filter, robots policy, and network safety checks before being fetched. A URL that your own request step makes after that, like one that it makes for the first request, gets only the network safety checks.

- Pass `req_options: [redirect: false]` to return redirect responses instead of following them.
- Passing `:follow_redirects` in `:req_options` returns `{:error, {:request_preparation, :unsupported_follow_redirects}}` from `Crawler.crawl/2`; use `:redirect`.

# Crawler Changelog

## Unreleased

### Breaking

- `:allow_private_hosts` now defaults to `false`. Crawler blocks requests to non-global addresses (loopback, RFC 1918 private networks, link-local and cloud metadata ranges, unspecified, CGNAT, IPv6 unique-local, multicast, and wrapped IPv4-mapped/NAT64 addresses) across pages, redirects, subresources, `robots.txt`, and sitemaps, and pins Finch socket connections to the DNS-validated IP, with the original `Host` header and TLS SNI name. A custom `:url_filter` cannot bypass this.
- `:allow_unpinned_transport` now defaults to `false`. Caller-owned `:finch` pools, `:finch_request` callbacks, HTTP proxies, custom `:adapter` functions/modules, and `:unix_socket` transports require explicit opt-in (`plug:` test adapters remain exempt).
- Remove unused `Crawler.Parser.HtmlParser`, `Crawler.HTMLSpans.parser_source/1`, `Crawler.URL.Host.fold/1`, `Crawler.URL.Host.domain/1`, and `Crawler.Robots.Rules.product_token/1`.
- Move `:floki` out of production runtime dependencies (`only: [:dev, :test]`).

### Added

- Add the `:max_pools` and `:dns_cache_ttl` application settings, and document `:dns_resolver`.
- Add `Crawler.recover_archive/2`. It frees an archive or snapshot path that a killed VM still holds, and the path of a published archive that you deleted.

### Security

- Keep caller data on the seed origin. Requests to other origins, such as third-party assets, no longer get `:params`, `:path_params`, `:form`, `:form_multipart`, `:json`, `:body`, `:auth`, `:aws_sigv4`, or a client certificate from `:req_options` or a modifier. A cross-origin redirect that would send a caller body again, and a request step that moves caller data to another origin, are refused.
- Apply this rule, and the address checks, also to a redirect hop that a Req step of the caller changes.
- Follow exactly the redirect location that was checked, and block 6to4, Teredo, and the other special addresses in `2001::/23`, `2002::/16`, `3fff::/20`, and `192.88.99.0/24`.
- Harden DoS resource bounds, HTTP protocol compliance, and resource-leak cleanup paths.

### Performance

- Requests for one host share a DNS lookup, and its validated addresses are kept for 30 seconds.
- Find the job of a known link before measuring or copying it. A page with many links to known pages takes about 87% less Store work, and 93% less at `max_depths: 3`.
- Send the options of a crawl to the Store once for each link, not twice.
- Replace Store/Queue contention points with an ETS-backed queue roster and a decoupled Store architecture.
- Optimize HTML, CSS, JavaScript, sitemap, cookie jar, analysis, and fetcher hot paths.
- Optimize the managed export pipeline, raw filesystem I/O, and `Crawler.Snapper` budget sharing.
- Hash a staged source once each time an archive reads it, and not again in memory. An archive of 40 pages with 3 stylesheets hashes a third less.
- Read a page with many inline scripts in linear time. The analysis of 4,000 scripts takes about 0.2 seconds, not 1.6.
- Read an HTML page once when it declares UTF-8 with another spelling, such as `UTF-8`, `utf8`, or `text/html; charset=utf-8`.
- Read a sitemap or a feed once, and keep only its addresses. A sitemap with 50,000 addresses takes about 9 MB beside its text.

### Changed

- Crawler owns its connection pools, under a supervisor apart from the crawl state. A pool closes after 60 seconds without a request, and a pool in use never closes to make place for another one.
- `:timeout` also limits the time to resolve a host and connect, for each request by itself. Before, a connection had 5 seconds whatever `:timeout` was. A `connect_options: [timeout: ms]` of the caller still comes first.
- Parse and scrape a page once for all depths at which links reach it. It is processed again only when a shorter path arrives after its job started. An archive has fewer duplicate files, and links open the copy that the shortest path reached.
- Declare Finch (`>= 0.22.0 and < 0.26.0`) as a dependency. Before, it came only through Req.
- Break all module dependency cycles and eliminate `compile-connected` dependency edges.
- Restructure `README.md` into a concise landing page and split detailed reference and policy documentation into six guides under `guides/`.
- Make Dialyzer and `--warnings-as-errors` for tests part of the required CI gate, and make every test file pass alone.
- Remove internal functions, Store routes and job kinds that only tests used.
- `:max_control_documents` counts only sitemaps. A page with assets on more than 127 origins reached it with their `robots.txt` files. `:max_control_bytes` still includes `robots.txt`.
- `:max_control_entries` and `:max_control_token_bytes` apply only to sitemaps. The size of `robots.txt` is limited by `:max_analysis_bytes`, and the default accepts any file up to 1.2 MiB.
- A `robots.txt` or sitemap transfer that fails is charged to `:max_control_bytes` with the bytes that arrived, not with `:max_body`. An adapter that does not stream is still charged `:max_body`.
- Sitemaps and feeds have their own token limit, `:max_control_tokens` (2,000,000), so 50,000 entries fit the default limits. `:max_xml_tokens` applies to other XML only.
- A document that `robots.txt` names is a sitemap only when its first element is `urlset`, `sitemapindex`, `rss`, `feed`, or `RDF`, or when it is a list of addresses. Addresses in other XML are ignored.

### Fixed

- Read a sitemap or a feed that a page links to with the same rules as one that `robots.txt` names. A raw `&`, a missing end tag, or a few thousand entries failed the page.
- Do not analyze a document again with more memory when it exceeds a limit that memory does not change.
- Recognize the known pages of a crawl that has a custom `:url_filter`, or a Req step or adapter of the caller. Each link to such a page fetched, parsed and scraped it again.
- Try the next address of a host when one does not accept a connection.
- Report a DNS failure as a transport error (`:dns_failure` or `:dns_timeout`) that is retried, and a missing name as `:nxdomain`. Both were reported as `:ssrf_blocked`.
- A request that waits too long for a connection of a busy pool fails with the transient transport error `:pool_timeout` instead of a `RuntimeError`.
- Save snapshots with different IDs below one root at the same time. Each one claimed the whole `resources` directory, so all but one failed with `:destination_owned`. A snapshot that fails no longer removes that directory.
- Report every exceeded filesystem limit of an archive as `state: :limited` with `{:limit, option}`. `:max_file_bytes`, `:max_fs_entries` and `:max_fs_journal_bytes` were reported as `:failed`.
- Retry `robots.txt` with the same policy as pages and sitemaps, through the `:retrier` of the crawl. One `503` blocked the whole origin.
- A page that waits for the `robots.txt` fetch of another page makes the fetch itself when the attempt of the other page ends. It ended with that page's deadline.
- Accept `robots.txt` files with very many or very long lines, and charge their memory by measured use.
- Read all members of a `gzip` body. Only the first member was read.
- Accept an empty body with any `Content-Encoding`, and follow a redirect whose body has an unknown or corrupt encoding.
- Recognize all labels of UTF-8, and keep the spelling of the author in a saved file.
- Keep cookies that have an empty `Domain`, a `Domain` that is the IP address or the public suffix of the host itself, or a name such as `cart[0]`.
- Do not send a cookie whose value has bytes outside ASCII, such as `city=Zürich`. The HTTP/1 client refuses such a header, so every later request to the site failed.
- `Crawler.running?/1` stays `true` until the run has settled. It could answer `false` a moment before `Crawler.run_status/1` was terminal.
- A `Crawler.crawl/2` call that fails at once no longer leaves an internal message in the mailbox of its caller.
- Correct the documentation against the code: what `Crawler.crawl/2` returns, the fields of `Crawler.run_status/1`, how blocked addresses are reported, which failures are retried, and what a custom `:store` module gets. The archive and storage examples wait for their result, and tests run them as written.
- The Google Search example uses only documented modules.

## v1.6.0 [2026-12-01]

### Breaking

- Require Elixir 1.17 or later.
- Replace HTTPoison with Req. `Crawler.Fetcher.Modifier.opts/1` and the new `:req_options` take Req request options, and `:timeout` is the Req receive timeout. Use `:redirect` for redirect policy; `:follow_redirects` returns `{:error, {:request_preparation, :unsupported_follow_redirects}}`.
- Each crawl gets its own scope unless you pass `:scope`. `:force` now resets the scope before a root crawl: it removes the scope's pages and counters and starts a new run deadline.
- The default URL filter keeps links, image maps, and meta refresh on the seed site. Scripts, stylesheets, images, and fonts can still come from another host.
- `:respect_robots` defaults to `true`: Crawler honours `robots.txt`, `nofollow`, meta robots, and `X-Robots-Tag`.
- Every crawl is bounded by per-crawl limits and deadlines, including `:attempt_timeout` (30 seconds) and `:run_timeout` (10 minutes). A reached limit or deadline returns `{:error, {:limit, key}}` or `{:error, {:deadline, kind}}`, and invalid numeric options raise `ArgumentError`.
- Keep caller `Authorization`, custom headers, and the caller `Cookie` only while the scheme, host, and effective port match the seed origin. An HTTPS-to-HTTP redirect or a port change drops them. Crawler no longer sets Req's `:redirect_trusted`.
- Retry only transient failures (a transport error, or a 408, 429, or 5xx response) for pages and sitemaps. The default retrier honours `Retry-After`, otherwise backs off from `:retry_base_delay` with jitter, and fails at once when the wait does not fit the attempt or run deadline. A custom `:retrier` receives `{:error, %Crawler.Fetcher.Retryable{}}`, and Req retry options are ignored.
- `:save_to` creates a managed archive. The destination must be new, and its parent an existing directory that you own and that is not group- or other-writable, with no symlinked ancestor. Archive directories have mode 0700, file names come from opaque IDs and the content type instead of the URL, and publication is atomic. Check `Crawler.export_status/1` for `:ready` before you use the files.
- `Crawler.Snapper.snap/2` requires an opaque `:public_id` and an existing isolated `:save_to` root, and returns `{:ok, %{public_id: id, path: path}}`. Text input must be decoded UTF-8.
- Remove the URL-derived Crawler.Linker.offline_url/2, offline_link/2, and link/2, with Crawler.Linker.PathBuilder, PathExpander, PathFinder, PathOffliner, and PathPrefixer, and remove Crawler.Snapper.DirMaker. Use `Crawler.Linker.url/2`; archive paths come from the export manifest.
- Remove Crawler.Parser.LinkParser.parse/3, Crawler.Parser.LinkParser.LinkExpander.expand/2, and Crawler.Parser.CssParser.parse/1. Use `Crawler.Parser.parse_links/3` or the `Crawler.Analysis` occurrence API.
- Remove Crawler.Snapper.LinkReplacer.replace_links/2. Use `Crawler.Snapper.snap/2`, or bind and render through `Crawler.Analysis`.
- Remove Crawler.Fetcher.Policer.police/1 and Crawler.Fetcher.Recorder.record/1; `Crawler.Fetcher.fetch/1` runs these checks itself.
- Crawler.Store.DB is an ETS page table that the Store owns, not a `Registry`. Read pages with `Crawler.Store.find/1`, `find_processed/1`, and `all_urls/0`. Store calls report a revoked run as `{:error, :stale}`.
- Crawler.Fetcher.Requester.make/1 returns a tagged error, such as `{:error, {:transport, exception}}`, `{:error, {:limit, key}}`, `{:error, {:encoding, name}}`, or `{:error, {:redirect_rejected, url}}`, instead of a bare exception.

### Added

- Add `Crawler.run_status/1` for the bounded run outcome, `Crawler.export_status/1` for managed archive status, and `Crawler.cookie_outcome/1` for the latest redacted cookie save.
- Add the `:retries`, `:retry_base_delay`, `:req_options`, `:respect_robots`, `:max_body`, `:javascript_goal`, and `:robots_failure_ttl` options, and the per-crawl limit options in [Options and Limits](guides/options-and-limits.md).
- Accept a registered `OPQ` name in `:queue`. An unavailable name returns `{:error, {:queue_unavailable, name}}`.
- Add the `Crawler.Analysis` API for source facts, occurrences, binding, and rendering.
- Keep cookies per crawl scope with browser `SameSite`, `Secure`, `__Host-`/`__Secure-` prefix, and `Partitioned` rules, and the credentials mode of each request.
- Crawl the sitemaps that `robots.txt` lists, including sitemap indexes, text lists, RSS and Atom feeds, and language versions, and the sitemaps and feeds that a page links.
- Follow import maps, `new URL(..., import.meta.url)`, workers, worklets, `importScripts`, preloads, prefetch, prerender, web manifests, and speculation rules, and save those files.
- Save the source map that a script, a stylesheet, or a `SourceMap` header names, and the original files that the map lists.
- Decode text responses to UTF-8 from their BOM, HTTP charset, HTML meta charset, XML declaration, or CSS `@charset`, and rewrite those declarations to `utf-8`.

### Changed

- The memory charge of an analysis follows what a document has, instead of a flat rate per byte. Under the default limits, a script of 1 MB, a stylesheet of 500 KB, and a page of 1 MB with 2,000 links are analyzed. A page or a stylesheet with more references can reach `:max_analysis_bytes` sooner, because the charge now covers the heap that the process has.
- XML and JSON documents are charged for the memory that they hold. An analysis of XML keeps only the elements that references, feeds, and sitemaps need, and one of JSON only the members that are read, so a large drawing or source map takes less memory. A drawing with many references, or a page close to `:max_analysis_bytes`, can reach that limit sooner.
- An analysis of a page keeps the places of its tags instead of the tags, and an analysis collects its heap before it exceeds its charge. Under the default limits, a page of 1 MB that has a reference for each 160 bytes, and a page of 5,000 plain links, are analyzed and returned. `:max_analysis_bytes` is 41,943,040 by default, so that a dense page of 600 KB is also archived.
- The charge of an analysis also covers the second heap of a collection.
- A script or a stylesheet of 1 MB with dense strings, comments, or rules is crawled under the default limits. An analysis keeps the places of strings and comments, and the facts of a stylesheet, packed, so the Store no longer ends such a file with `{:limit, :max_retained_bytes}`.
- A nested or unbalanced script is analyzed in linear work. A script whose argument list has brackets that do not match no longer ends at a limit.
- A response body is funded as it arrives with a streaming adapter. A request through an adapter that returns the whole body at once, such as `Req.Test`, reserves `:max_body` bytes first, so fewer of them run at once.
- Large requests take turns when the shared budget cannot hold them together: the oldest keeps the memory that it can still need, and the others wait. When nothing can release the memory that they wait for, the jobs of younger ones that have not stored a page yet give way and run again later, with the deadline and the retries that they had left, and for a time fewer jobs run at once. A job runs again with the response that it has when that set a cookie or when no other job can use it; another response can be requested a second time. `{:error, {:limit, :max_retained_bytes}}` ends only work that does not fit when no job can give way, without a delay.
- Reserve for the decoding and the analysis of a page what each step needs: at most 2 MB instead of 6.6 MB for most pages of 100 KB, and next to nothing for the decoding of an image. A page that needs more waits for it instead of failing with `{:limit, :analysis_bytes}`.
- Drop the response of a request that a limit ended when nothing can use it any more, instead of when its run ends. A later reference to it sends the request again.
- Hold in memory what a crawl works on, not all that it has fetched. When memory is short, the response that was used the longest time ago goes first, so a site larger than `:max_retained_bytes` is crawled. A later reference reads it from the archive that the crawl saves, or sends the request again. Pages that a `:store` keeps stay in memory.
- A body and the copy that Crawler keeps are funded together, so a body close to `:max_body` can reach a memory limit slightly sooner.
- A `robots.txt` request whose run ends returns the error of that run. An unexpected local error blocks its page but is not cached for the origin.
- Archive staging writes one metadata file for each page, hard-links copied files to their staged source when the filesystem allows it, and no longer fsyncs. Atomicity still covers process and VM failure, not power loss.
- Finalize a managed archive with up to `:workers` pages rendering at once, each in a workspace sized from its page.
- Require Req 0.7. Crawler still accepts an adapter function, `:finch_request`, and a Finch pool name, and sends no credentials from the userinfo of a URL. Req 0.7 removes `:output`, replaces a query parameter that `:params` names, and follows a 303, or a POST redirected by a 301 or 302, with a GET that has no body.
- The Google Search example accepts only the exact Google Search and GitHub hosts, rejects URL credentials, and waits with a bound.
- The waiting pages of a crawl share one copy of the options and request data that are equal for them, so about 5,500 pages of an archive crawl, instead of about 640, fit the default `:max_frontier_bytes`.

### Fixed

- Publish an archive only when no limit or deadline stopped part of the crawl. Otherwise `Crawler.export_status/1` reports `:limited` with that reason. `:max_pages`, `:max_body`, the attempt deadline of one page, and a script, stylesheet, or picture that is too large to analyze do not refuse an archive that has at least one page.
- Count a page once when a redirect stores it and a request of its own also completes. The direct request could complete first, and both counted toward `:max_pages`. A page that was requested before the redirect reached it still counts beside the redirect.
- A nested execution of another scope that has no run returns `{:error, :stale}`. It stopped the Store.
- Archive a file that two references share when the later request stages it first. It could fail the whole archive with `:source_staging_failed`.
- Archive flat sites of about 600 pages under the default limits. Memory charges follow the size of the data, and idle source caches give way when memory is short. Exports of more than about 500 targets can seal.
- Keep a `robots.txt` failure only when the request's adapter or the origin caused it, not when a Req step did.
- Treat scopes as the running OTP version compares them, such as `0.0` and `-0.0`.
- Answer an invalid size in a Store request with an error.
- Reserve memory for an internationalized host by its real size, so a long one no longer exceeds the analysis budget.
- Cache a temporary `robots.txt` failure as a disallow for its origin for `:robots_failure_ttl` milliseconds, so one failure is fetched once per origin.
- Refuse a redirect to a URL that its `robots.txt` disallows, and do not download a disallowed sitemap.
- Run up to `:workers` fetches at once under the default limits; an execution now draws memory credit as it needs it instead of reserving its worst case first.
- Reserve analysis memory by the size of a page, stylesheet, script, or sitemap, so many more of them are analyzed at once. A document that needs more is analyzed again with the whole `:max_analysis_bytes`.
- Check archive directories without the Erlang file server, so concurrent archive writes do not wait for one process.
- Admit concurrent crawls and archives while other crawls hold memory credit. Work that the Store funds waits within its deadline instead of failing with `{:limit, :max_retained_bytes}`.
- Measure a direct fetch against both the shared budget and its own run's `:max_retained_bytes`.
- Publish a managed archive of many small pages under the default limits; about 12 pages used to fail with `{:limit, :max_manifest_bytes}` or `{:limit, :max_retained_bytes}`.
- Publish a managed archive of 5,000 small pages under the default limits. Pages share their archive bookkeeping, the archive is finished in batches, and the defaults of `:max_manifest_bytes` (16 MiB) and `:max_files` (20,000) have room for what is left.
- Archive a page of about 6,000 links under the default limits; a page that is too large reports a limit. An archive without a page is not published when a page failed: `Crawler.export_status/1` reports `:failed` with `{:snapshot, :no_page}`.
- Sheets that join one stylesheet group at the same time no longer end the crawl with `{:limit, :css_snapshot}`, and an archive no longer leaves out a picture that two of them name together.
- A crawl whose pages load stylesheets no longer stalls until its deadline when the credit for a stylesheet group is short, and a group keeps about 9 KB of the retained budget instead of about 100 KB.
- Two custom properties that name one picture for a stylesheet of another directory no longer fail that stylesheet or keep an archive from ending.
- Link an archived picture from a custom property whose relative URL is that of a stylesheet of another directory. A property that names different pictures for its uses keeps an online URL, and its reference in the manifest has no target.
- Read the archive metadata cap from `:max_staged_metadata_bytes` instead of `:max_file_bytes`.
- An export no longer fails with `{:limit, :max_pending}` when many executions wait for one shared source, and those executions fail at once when the source fails.
- An archive that cannot be finished ends with its reason instead of waiting for `:run_timeout`: when the refresh of a file fails, when a stylesheet group is over a limit, when its CSS work keeps failing, or when a `:parser` does not stage a page (`{:snapshot, :unstaged_metadata}`).
- An archive whose refresh was cut off by its attempt deadline is continued from where it stopped, also when that leaves more files to refresh than before.
- A CSS runner that starts a new revision and then fails is not started again without end, and a stylesheet group has one runner at a time.
- `Crawler.stop/1` no longer lets a worker that it frees begin a job of another crawl on the queue that it stops.
- `Crawler.running?/1` no longer answers `false` now and then while a page is in flight, or while a stylesheet can still name pictures.
- A crawl whose archive failed no longer stays `:running` now and then when nothing else of it moves.
- A stylesheet whose group was computed first by a later one is no longer dropped with its imports and pictures (`:stale`).
- Two stylesheets of a page that are read at the same time no longer make the crawl settle them again and again until `:run_timeout`.
- A picture that a crawl finds when its stylesheets settle is crawled in the crawl's queue, with its workers, interval and pause. Each such picture started a queue of its own that nothing stopped, until `:max_tracked_queues` refused new crawls.
- A page that loads one stylesheet address twice, and gets different bytes, no longer refreshes its archive until a limit ends it.
- An archive needs a page that was stored: neither the settlement of a failed page's styles nor a picture that it embeds is one.
- Stylesheet groups compute within what they reserved, and are charged for all that they keep.
- An archive whose pages share stylesheets no longer fails now and then with `{:snapshot, :eexist}`: two refreshes of one file could write it at the same time.
- Keep link discovery on link-rich pages, on pages with a large inline `data:` URL, and for long URLs under the default `:max_analysis_bytes`. JavaScript URL extraction is linear in the number of calls.
- Render a long `srcset`, and analyze a page of many `srcdoc` frames, in linear work. Read the robots tags of a page one at a time, within the reserved memory.
- Analyze a page in a process that keeps data of its own without collecting its heap again and again, which took up to nine times as long.
- Supervise CSS settlement runners under `Crawler.CssRunners`, and settle up to `:workers` stylesheet groups at once for each crawl.
- Load a CSS `@import` only from the import prelude, as browsers do, and resolve images in custom properties, `var()` fallbacks, and registered `<url>` properties from the right stylesheet.
- Leave a CSS `url()` that starts with `#` and a CSS `@namespace` URL unfetched, and fetch the HTML `background` attribute and `image` tag as images.
- Fetch image submit buttons, audio and video preloads, document and worker preloads, paint and audio worklets, CSS `image()`, and the older Apple touch icons.
- Decode character references in HTML attribute values as HTML does, including legacy names without a semicolon.
- Read a stylesheet only when the response is CSS and a script only when it is JavaScript. A missing content type is not HTML, and plain text, CSV, and markdown stay text.
- Read feed titles that contain markup, `xml:base`, Latin-1, Windows-1252, and UTF-16 feeds, Atom content `src`, RSS permalink GUIDs, and RSS 1.0 documents.
- Send cookies by the kind of request: modules, workers, worklets, fonts, and anonymous requests stay on the page origin, and each redirect hop rebuilds `Cookie`.
- Store `__Host-` and `__Secure-` cookies only when their prefix rules pass, and do not let an http response create or replace a Secure cookie.
- A scheme URL in the `User-Agent` comment no longer selects a `robots.txt` group.
- Keep the browser address as the request and the stored page: a trailing DNS dot, encoded userinfo, and literal path and query characters stay as written, and a rejected authority is not fetched.
- Fetch addresses that a browser treats as the same page once and save them as one file. `http` and `https`, userinfo, path case, an encoded slash, an empty query, and query order stay separate pages.
- A saved link opens the page that was fetched. A redirect is stored under both the requested and the landing address, a rejected or blank redirect is not followed, and a redirect past the hop limit stays an error.
- Correct URL resolution, target schemes, charset parameters, media types, and HTML, CSS, and JavaScript reference boundaries, and use the same links and boundaries for discovery and offline rewriting.
- Stop managed queues when the Store restarts, and stop old jobs on external queues from changing new crawl state.
- An initial URL-filter error returns unchanged without a fetch or retry, and error logs omit callback reasons.
- Running status follows the requested scope, and a failed redirect fallback releases its pending work.
- Stopping a crawl shuts down the queue processes it started, without changing the caller's exit trapping, and releases that scope's URLs, counters, and in-flight slots.
- A failed or crashed URL is fetched once per crawl and can be fetched again after the crawl is idle.
- Saving a page no longer blocks other crawls, and an older save cannot replace a newer crawl of the same page.
- Linked pages no longer inherit the parent page's redirect alias or response headers.
- Passing a stopped queue no longer pins that scope's counters.

## v1.5.0 [2023-10-10]

- [Added] Add `:force` option
- [Added] Add `:scope` option

## v1.4.0 [2023-10-07]

- [Added] Allow multiple instances of Crawler sharing the same queue
- [Improved] Logger will now log entries as `debug` or `warn`

## v1.3.0 [2023-09-30]

- [Added] `:store` option, defaults to `nil` to save memory usage
- [Added] `:max_pages` option
- [Added] `Crawler.running?/1` to check whether Crawler is running
- [Improved] The queue is being supervised now

## v1.2.0 [2023-09-29]

- [Added] `Crawler.Store.all_urls/0` to find all scraped URLs
- [Improved] Memory usage optimisations

## v1.1.2 [2021-10-14]

- [Improved] Documentation improvements (thanks @kianmeng)

## v1.1.1 [2020-05-15]

- [Improved] Updated `floki` and other dependencies

## v1.1.0 [2019-02-25]

- [Added] `:modifier` option
- [Added] `:encode_uri` option
- [Improved] Varies small fixes and improvements

## v1.0.0 [2017-08-31]

- [Added] Pause / resume / stop Crawler
- [Improved] Varies small fixes and improvements

## v0.4.0 [2017-08-28]

- [Added] `:scraper` option to allow scraping content
- [Improved] Varies small fixes and improvements

## v0.3.1 [2017-08-28]

- [Improved] Crawler.Store.DB now stores the `opts` meta data
- [Improved] Code documentation
- [Improved] Varies small fixes and improvements

## v0.3.0 [2017-08-27]

- [Added] `:retrier` option to allow custom fetch retrying logic
- [Added] `:url_filter` option to allow custom url filtering logic
- [Improved] Parser is now more stable and skips unparsable files
- [Improved] Varies small fixes and improvements

## v0.2.0 [2017-08-21]

- [Added] `:workers` option
- [Added] `:interval` option
- [Added] `:timeout` option
- [Added] `:user_agent` option
- [Added] `:save_to` option
- [Added] `:assets` option
- [Added] `:parser` option to allow custom parsing logic
- [Improved] Renamed `:max_levels` to `:max_depths`
- [Improved] Varies small fixes and improvements

## v0.1.0 [2017-07-30]

- [Added] A semi-functioning prototype
- [Added] Finished the very basic crawling function
- [Added] `:max_levels` option

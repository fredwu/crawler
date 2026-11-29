# Crawler Changelog

## master

- [Breaking] [Security] Keep caller `Authorization`, custom headers, and the caller `Cookie` only while the scheme, host, and effective port match the seed origin. An HTTPS-to-HTTP redirect or a port change no longer sends them. Crawler no longer sets Req's `:redirect_trusted`.
- [Breaking] Retry only transient fetch failures: a transport error, or a 408, 429, or 5xx response, for pages and sitemaps. The default retrier honours `Retry-After`, backs off from `:retry_base_delay` (default 1 second) with jitter, and fails at once when the wait does not fit the attempt or run deadline. A custom `:retrier` receives `{:error, %Crawler.Fetcher.Retryable{}}` for those failures. Req retry options are ignored; Req no longer retries under the fetch retrier.
- [Breaking] Remove the v1.5.0 tuple discovery API Crawler.Parser.LinkParser.parse/3, together with Crawler.Parser.LinkParser.LinkExpander.expand/2 and Crawler.Parser.CssParser.parse/1. Use `Crawler.Parser.parse_links/3`, or the `Crawler.Analysis` occurrence API. Remove the v1.5.0 Crawler.Snapper.LinkReplacer.replace_links/2; use `Crawler.Snapper.snap/2`, or bind and render through `Crawler.Analysis`. Remove the v1.5.0 Crawler.Fetcher.Policer.police/1 and Crawler.Fetcher.Recorder.record/1; `Crawler.Fetcher.fetch/1` runs these checks itself. There is no compatibility layer.
- [Breaking] `Crawler.Store.DB` is now an ETS page table that the Store owns, not a `Registry`. Read pages with `Crawler.Store.find/1`, `find_processed/1`, and `all_urls/0`; `Registry` calls on `Crawler.Store.DB` no longer work. Store calls report a revoked run as `{:error, :stale}` in every case.
- [Fixed] Cache a temporary robots.txt failure as a disallow for its origin for `:robots_failure_ttl` milliseconds (default 60 seconds), so one failure is fetched once per origin. Robots checks receive only the rules matched for their user agent.
- [Fixed] Read the archive metadata cap from `:max_staged_metadata_bytes` instead of `:max_file_bytes`.
- [Fixed] Publish a managed archive of many small pages under the default limits; about 12 pages used to fail with `{:limit, :max_manifest_bytes}` or `{:limit, :max_retained_bytes}`. Export bookkeeping is charged at its measured size, targets share one dispatch context, superseded CSS versions release their staged metadata, and sealing no longer reserves four times the export's bookkeeping.
- [Fixed] An export no longer fails with `{:limit, :max_pending}` when many executions wait for one shared source; waiters back off within their deadline.
- [Fixed] When the execution that stages a shared archive source ends, the executions waiting for that source get the export failure at once, instead of a Store call timeout after 5 seconds.
- [Changed] Each staged page writes one metadata file without a copy of its source, and copied archive files are hard links to their staged source when the filesystem supports links. Staging no longer fsyncs or starts a process per write; the atomicity guarantee covers process and VM failure, as before, and not power loss.
- [Fixed] Keep link discovery on link-rich pages and on pages with a large inline `data:` URL under the default `:max_analysis_bytes`. Keep a link whose URL is longer than about 9.6 KB. Analysis now charges about the memory it keeps: each tag once, each attribute value decoded once, URL resolution by its measured working size, and no URL resolution for a reference with a non-HTTP scheme. Under the default crawl limits, about 3,100 list links fit, up from about 670, and a URL of about 75 KB resolves. JavaScript URL extraction grows linearly with the number of calls. Parser callbacks select SVG elements in XML by the same policy as discovery.
- [Fixed] Decode character references in HTML attribute values as HTML does. A legacy named reference such as `&amp` or `&copy` decodes without its semicolon, except before `=` or an ASCII letter or digit. A numeric reference decodes without its semicolon. A named reference to two code points, such as `&nGt;`, decodes. Discovery and offline rewriting use the same decoded value.
- [Fixed] Run up to `:workers` fetches at once under the default limits. Each execution used to reserve its worst case (about 30 MB) before it started, so about two ran at a time. An execution now draws retained credit as it needs it, a response body is funded as it arrives, and a reservation that current credit cannot pay waits within its deadline while other work holds credit. Exceeding the per-execution worst case still fails with `{:limit, :arena_capacity}`.
- [Fixed] Admit crawls and managed archives while other crawls hold retained credit. A crawl admission used to keep a whole execution's worst case (about 30 MB) free in the Store-wide 64 MiB budget, and each archive reserved its whole `:max_manifest_bytes` when it opened, so a few concurrent crawls, or about 15 concurrent archives under default limits, were refused with `{:limit, :production_headroom}` or `{:limit, :max_retained_bytes}`. Admission now needs only the bookkeeping of the empty arena an execution starts with, and an archive charges its manifest as the manifest grows; a growth that the budget cannot pay ends the archive with `{:limit, :max_retained_bytes}`. An execution that its own run's `:max_retained_bytes` limits fails at once instead of waiting for credit that only other runs hold. A worst-case reservation that the budget cannot pay in full (decode and analysis, a sitemap document or gzip body, a sitemap control request, a CSS group output) takes the room that is free when that is at least an eighth of the budget, and running out of that share fails with `{:limit, :max_retained_bytes}`. A robots.txt body funds its credit as it arrives instead of reserving `:max_body` first, and a direct fetch waits for Store-wide credit within its deadline. Concurrent executions no longer all wait for each other's worst-case credit until their attempt deadlines.
- [Fixed] Work that the Store funds for a crawl, such as cookie writes, control documents, robots readers, stored pages, retained copies, archive writes and finalization steps, and closing a finished archive, waits within its deadline while other crawls hold retained credit, instead of failing at once with `{:limit, :max_retained_bytes}`. A request over its own execution's cap still fails at once. An archive's seal and refresh replies reserve their measured size instead of the whole `:max_manifest_bytes` up front, so many concurrent archive crawls no longer stall until their attempt deadline while each waits for a 4 MB block.
- [Fixed] A direct fetch without a queue and a CSS settlement wait for retained credit against two budgets separately: the Store-wide budget and the fetch's own run under `:max_retained_bytes`. Other runs' usage no longer counts against the fetch's per-run limit, so a crawl with a small `:max_retained_bytes` is not refused while the Store-wide budget still has room. Under the default limits the result is unchanged.
- [Changed] Finalize a managed archive with up to `:workers` pages rendering at once. Each render reserves a workspace sized from its staged metadata, source, and links instead of the whole `:max_analysis_bytes`, so a small page reserves well under a megabyte instead of 20 MB. A render that outgrows its workspace retries once under the whole budget and then fails with the same limit as before. Archive contents are unchanged.
- [Fixed] Supervise CSS settlement runners under `Crawler.CssRunners`. A crawl settles up to `:workers` stylesheet groups at once, instead of two for all crawls together.
- [Fixed] Load a CSS `@import` only while it is still the prelude of a stylesheet. A leading `@charset` and an `@layer` statement may sit in front of the imports. An `@layer` statement after an import, an `@layer` block, `@namespace`, or an ordinary rule ignores that import and every import after it. An import nested in another rule is ignored, and an import with two addresses, two layer clauses, an empty `supports()`, or a block loads nothing, including a picture inside that block. A custom property loads a picture only when a background, mask, border image, list image, cursor, content, or SVG paint value uses it. An unregistered picture resolves from the sheet that uses the variable. A variable registered as `<url>` resolves from the sheet that sets it. A style attribute and an SVG presentation attribute are not stylesheets, so an `@import` there stays as written while a `url()` still loads. An empty `layer()` is not an import. A fragment or bad `url()` still occupies the import address. A `var()` fallback, including `image-set()` and a nested variable, loads only when that variable is unset. An alias uses a registered `<url>` initial value when no binding wins. The declaration on the rule that uses a variable wins over a later rule. A picture in an earlier style element is rewritten once a later style element uses it, including an unregistered picture when both elements share a base. A stylesheet that was already fetched joins each later document, so that document still loads the pictures it uses. A srcdoc rewrites that picture in the style element that defined it. A style attribute ignores a `url()` in an import `supports()` test or an import block, and still loads a picture after that import. A `layer()` name must be one dotted ident sequence. An `@media`, `@supports`, `@keyframes`, or `@page` statement with no block does not end the import prelude. Parentheses in a `layer()` name are not an import. A custom property used as an image resolves every variable in its value. A declaration after a nested block keeps the rule that contains it. A fallback image waits for an imported sheet in the same group, and it is skipped when that sheet sets the variable. The fallback still loads when the import never joins. A later sheet does not wait on an import that already failed or already landed at another URL.
- [Fixed] Leave a CSS `url()` that starts with `#` unfetched in a style element, a style attribute, and a stylesheet. A file in the same rule is still fetched, and a fragment on that file stays on the saved reference. An HTML `image` start tag reads `src` and `srcset` when image assets are on. An inline speculation rule resolves its list against the page, including one that says `relative_to` is `ruleset`, and a document source stays unfetched. A rules file still resolves `ruleset` against that file and `document` against the page. A CSS `@namespace` `url()` stays a name, in a style element or a stylesheet. The `background` attribute on `body`, `table`, `thead`, `tbody`, `tfoot`, `tr`, `td`, and `th` is fetched as an image when image assets are on. `bgcolor` stays a colour.
- [Fixed] Load a worker, shared worker, service worker, or worklet from `new URL` with `import.meta.url`, `location.href`, `self.location.href`, or `document.baseURI`. `location` is the opened page after redirects, and a base element does not change it. Inside a worker it is that worker. `import(new URL(...))` stays a module import and keeps that script's cookies. A module worker, shared worker, or worklet accepts credentials `include` or `omit`. A classic worker and a service worker stay on the page origin. `importScripts(new URL(...))` loads the classic script and the scripts it loads. A `Link` header keeps `crossorigin`, including a bare flag, and uses the same cookies as that link in the page. A font stays on the page origin.
- [Fixed] Limit cookies by the kind of request. A module, worker, worklet, font, or anonymous image, script, stylesheet, or prefetch sends cookies only to the page origin. `https` port 443 and `http` port 80 match an omitted port. A speculation-rules list prefetch sends nothing to another site. An ordinary image, classic script, stylesheet, or prefetch still sends `SameSite=None` to another site and Lax to another host on the same site. A link, area, meta refresh, and prerender still open the page. An iframe, object, and embed do not, and `crossorigin` does not change their cookies. A caller `Cookie` follows the same limit. `Authorization` still follows only the hostname. Each redirect rebuilds `Cookie` for that hop.
- [Fixed] Fetch an image submit button, an audio or video preload, a document preload, and a worker or worklet preload, and save those files. A document preload is a page, so links inside it are followed. A worker preload is a classic script. A paint or audio worklet, including `addModule`, is a module and does not use the page import map. A quoted file in CSS `image()` is fetched the same way as `image-set()`. `apple-touch-icon-precomposed` and `apple-touch-startup-image` follow the image switch. A text input, a colour, a `data:` image, `fetch()`, and `import.meta.resolve()` stay unfetched. A preload with `as=fetch` is still saved as an unparsed file when any asset channel is on, and links inside it are not followed.
- [Fixed] Read a title or description that contains markup without hiding the next address. A relative feed address uses xml:base. A feed that declares Latin-1, Windows-1252, or UTF-16 is still read. An Atom content src and an RSS permalink guid are pages. An enclosure or Media RSS file is fetched when image assets are collected. An RSS 1.0 document is a feed, including type application/rdf+xml.
- [Fixed] Read a stylesheet only when the response is CSS, and a script only when the response is JavaScript. Plain text, CSV, and markdown stay text, including in the offline copy. An HTML or plain-text response served for a stylesheet or script does not add its links. CSS or JavaScript opened from an ordinary link is still read as that type. An RSS or Atom feed, and a sitemap or feed linked from a page, contributes its pages the same way a robots sitemap does. That file does not use a page slot. Canonical links, language alternates, dns-prefetch, and preconnect stay unfetched.
- [Fixed] Save the source map named by a script, a stylesheet, or a SourceMap header, and save the original files that map names. The header wins over the note. The map is resolved from the file that arrived, and only an inline script's sourceURL moves that base. A data map is not a request, and a saved one still contains a hash from the map. A saved map drops sourceRoot once a source path is offline, so that path is not prefixed again. An empty sourceRoot does not move a source. A classic script reads the note with that script's rules.
- [Fixed] Follow prefetch, prerender, next, prev, manifest, preload fetch and track, and speculation rules, and save those files. A disabled stylesheet stays as written. Nofollow still skips next and prev, not these subresources.
- [Fixed] Follow import maps, `new URL(..., import.meta.url)`, workers, and `importScripts`, and save those same files. A later map can add a name but cannot replace one. Classic scripts fetch `import()` only. Workers do not use the page import map.
- [Fixed] Send cookies with SameSite and partition rules for the page that caused the request. The default is Lax. SameSite=None is stored only when the cookie is Secure and the response is https. A document navigation to another site sends Lax and not Strict. A script, image, stylesheet, font, frame, object, or embed on another site does not. A partitioned cookie follows that page's registrable domain. Longer paths are sent first, and replacing a cookie keeps its earlier place.
- [Fixed] Crawl pages named by a robots sitemap, including prefixed XML, text lists, RSS and Atom feeds, and language versions. Image and video files are fetched when image assets are collected. A sitemap index keeps going while page budget remains, without counting a finished page twice or reserving a disallowed or repeated URL. A failed sitemap is retried, and a UTF-16 sitemap is read.
- [Fixed] Refuse a redirect when the next URL is disallowed by that URL's robots.txt, including a page, script, stylesheet, image, or sitemap file. Do not download a sitemap file whose own address is disallowed. A sitemap URL the crawl will not fetch, including one the URL filter or the depth limit rejects, does not take a page slot. Checking robots.txt for one URL on another host does not read the sitemaps that host lists. `respect_robots: false` still follows these redirects.
- [Fixed] Keep the browser address as the request and the stored page. One trailing DNS dot stays, so `example.com.` is a different host from `example.com`. Userinfo is encoded, and a rejected authority is not fetched. A bare percent sign, a path pipe, and the query characters backtick, brace, pipe, backslash, and caret stay literal and do not share a page with their percent-encoded forms. `%2e` is a dot only as a whole path segment.
- [Fixed] Store `__Host-` and `__Secure-` cookies only when the prefix rules pass. An http response cannot create or replace a Secure cookie. The first request keeps caller Cookie, Authorization, and custom headers on the seed origin only, and a later hop on another origin does not receive the caller cookie. A scheme URL in the User-Agent comment does not select a robots group.
- [Added] Add `:respect_robots` and `:max_body`. The crawler can honour robots.txt and nofollow, keep ordinary links on the seed site, and limit the decoded response size.
- [Fixed] Keep cookies for one crawl scope. A redirect rebuilds Cookie for the next URL. A scheme, host, or port change drops the caller's Cookie, Authorization, and other custom headers. A response after the scope is reset does not restore the jar. A robots server error disallows that origin until `:robots_failure_ttl` expires. Gzip and deflate responses are read as the decoded page. A missing content type is not treated as HTML. Status 200 and 203 are kept. JavaScript types with a charset parameter are fetched and rewritten.
- [Fixed] Stop managed queues when Store restarts and prevent old jobs on external queues from updating new crawl state. Initial URL-filter errors return unchanged without fetching or retrying, and error logs omit callback reasons.
- [Fixed] Correct URL resolution, target schemes, equivalent spellings and sanitized fragments, charset parameters and media types, and HTML/CSS/JavaScript reference boundaries. Discovery and offline rewriting share HTML asset selection and JavaScript goals, and preserve policy roles, encoded image candidates and base targets. Reduce repeated copying in HTML rewrites and CSS comments; clear snapshot test scopes during teardown.
- [Fixed] Running status follows the requested scope, and failed redirect fallbacks release pending work. Later redirects preserve completed landing snapshots. Transient HTTP failures retry; callback and programming exceptions keep their original stack. Keep staging paths separate from archived page filenames. Completed snapshot attempts release staging watchers, while caller death still removes partial files.
- [Fixed] Discovery and rewriting share decoded CSS/JavaScript links and source boundaries, including escaped URLs, function expressions, quoted bindings, and declaration boundaries. JavaScript recognizes complete module keywords and preserves property names; invalid CSS URLs remain unchanged. HTML recovers malformed attribute boundaries, uses active document bases, respects foreign-content contexts and first duplicate charset attributes, and treats HTML meta UTF-16 labels as UTF-8. Saved links preserve unrelated text and remove stale preload integrity attributes.
- [Fixed] Canonicalize browser hosts, validate authorities, and send ASCII request targets while preserving empty queries and Finch callbacks. Use `:redirect` for redirect policy and merge request headers case-insensitively. Keep offline fragments within source boundaries, dot-only hosts inside the output directory, and NFC-equivalent paths in separate archive files. Return safe structured snapshot errors, omit credentials from diagnostics, and patch affected HTTP dependencies.
- [Improved] Test waits use deadlines. Fixture cleanup waits for callback termination before releasing owned processes. The Google Search example restricts exact hosts, rejects credentials, uses a bounded wait, and releases its resources.
- [Improved] Require Elixir 1.17 or later for Unicode dependencies. Document module ownership, scoped page access, queue and timeout behavior, and contributor verification commands.
- [Fixed] A saved link opens the page that was fetched. A redirect is stored under both the requested address and the address it landed on, and a redirect the crawl would reject is not saved or followed. A blank redirect is not followed, and a redirect past the hop limit stays a too-many-redirects error. `http` and `https`, a username or password, a bare `?`, and path case, letters that case-fold to the same spelling, and a decomposed Hangul syllable no longer share one file.
- [Fixed] Addresses a browser treats as the same page are fetched once and saved as one file. The store key drops the fragment, and a saved link keeps it. `http` and `https`, userinfo, path case, an encoded slash, an empty query, and query order stay separate pages unless an allowed redirect stores the landing page under both addresses.
- [Added] A text response is decoded from its BOM, HTTP charset, HTML meta charset, XHTML XML encoding declaration, or leading CSS charset declaration and saved as UTF-8. HTML charset declarations, leading CSS declarations, and XHTML XML encoding declarations are rewritten to `utf-8`. Non-text bodies stay as received.
- [Added] Add `:retries` option
- [Improved] Replace HTTPoison/Bypass HTTP handling and tests with Req/Req.Test.
- [Fixed] Stopping a crawl shuts down the queue processes it started, without changing the caller's exit trapping, and releases that scope's URLs, counters, and in-flight slots
- [Fixed] A failed or crashed URL is fetched once per crawl and can be retried after the crawl is idle
- [Fixed] Saving a page no longer blocks other crawls, and an unfinished older save cannot replace a newer crawl of the same page
- [Fixed] Linked pages no longer inherit the parent page's redirect alias or response headers
- [Fixed] Passing a stopped queue no longer pins that scope's counters
- [Fixed] Stopping a crawl removes a page file that was still being written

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

- [Improved] `Crawler.Store.DB` now stores the `opts` meta data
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

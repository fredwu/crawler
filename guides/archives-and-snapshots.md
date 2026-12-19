# Archives and Snapshots

## Managed archives

Set `:save_to` to save a complete offline copy of a crawl. Links between saved files are rewritten to local relative paths. References to unsaved targets keep their resolved online URLs without userinfo.

When a CSS custom property contains a relative URL that resolves to different images across stylesheets, the referenced images are saved, the property keeps its online URL, and its entry in `manifest.json` has no local target.

```elixir
{:ok, opts} = Crawler.crawl("https://elixir-lang.org", save_to: "/Users/me/archives/elixir-2026-12-01")
```

### Path policy

- The destination path must not exist; choose a fresh destination for each archive. Existing paths and symlinks are refused.
- The parent directory must already exist, be owned by your user, and not be group- or other-writable.
- Every ancestor must be a real directory owned by your user or `root`. Shared writable ancestors require the sticky bit, and symlinked ancestors are refused.
- On macOS, `/tmp` and `/var` are symlinks. Pass the physical path instead, for example from `System.cmd("pwd", ["-P"], cd: System.tmp_dir!())`.

### Permissions, filenames, and atomicity

- Staged and published archive directories are created with mode `0700` so only your user can list or enter them; files follow your umask. Adjust permissions after publication if others need read access.
- File names use opaque IDs and extensions derived from the response content type, not URLs, so host names, queries, and userinfo do not appear in file paths. Raw response bodies and query strings inside saved documents can still contain secrets; Crawler does not sanitize content.
- Publication is atomic against process and BEAM VM failure: the published archive is either absent or complete. Files are not `fsync`ed, so atomicity does not cover sudden power loss.

### Export status and publication rules

Inspect archive progress and final status with `Crawler.export_status(opts)`. It returns:

- `{:ok, nil}` for a run without `:save_to`
- `{:ok, status}` for a managed archive run
- `{:error, :stale}` for options belonging to a stopped or replaced run

`status` contains `:state`, `:reason`, `:ready?`, `:running?`, `:paused?`, `:reported_limit`, and bounded manifest counts. `:state` is one of `:admitting`, `:paused`, `:finalizing`, `:ready`, `:failed`, `:limited`, or `:cancelled`.

Read archive files only when `status.state == :ready`. `Crawler.running?(opts) == false` does not mean the archive is ready.

Publication rules:

- Crawler publishes the archive only when no limit or deadline stopped part of the crawl. Otherwise the crawl finishes with `state: :limited` and `:reason` set to the first such limit or deadline.
- Four exceptions do **not** block publishing an archive that has at least one stored page:
  1. `:max_pages`
  2. `:max_body`
  3. The `:attempt` deadline of a single page
  4. A non-document asset (script, stylesheet, or image) that is too large to analyze
- Pages refused by the origin server (such as `404`) or by the URL filter may be missing without blocking publication, so an archive can be empty if no error occurred.
- If zero pages were stored and at least one page failed (from a server or internal error), `export_status/1` reports `state: :failed` with reason `{:snapshot, :no_page}`.
- If post-publication cleanup fails, `export_status/1` reports `state: :failed` with reason `{:snapshot, :cleanup_failed}` while preserving the complete published archive.

## Standalone snapshots

`Crawler.Snapper.snap/2` writes a single file under an existing destination root that satisfies the same [path policy](#path-policy).

Supply an opaque `:public_id` of 24 to 64 lowercase ASCII letters or digits. Generate a fresh random ID for each response or interpretation variant; never derive it from credentials.

```elixir
{:ok, artifact} =
  Crawler.Snapper.snap(decoded_html, %{
    url: "https://example.test/page",
    content_type: "text/html",
    save_to: existing_root,
    public_id: "0123456789abcdef01234567"
  })

# artifact == %{
#   public_id: "0123456789abcdef01234567",
#   path: "resources/0123456789abcdef01234567.html"
# }
File.read!(Path.join(existing_root, artifact.path))
```

Snapshot rules:

- Text input must already be decoded UTF-8. Decode raw response bytes first with `Crawler.Charset.decode/2`. Binary bodies keep their exact bytes.
- The response `content_type` selects the file extension (for example `.html`, `.css`, `.docx`, or `.bin` for an unknown type). HTML files are written with one UTF-8 byte-order mark (BOM); XHTML files are not.
- References keep their resolved online URLs, stripped of userinfo.
- Reusing the same `:public_id` and content type replaces the existing file. Concurrent writers targeting the same file can receive `:destination_owned`.
- Filesystem errors return `{:error, {:snapshot, operation, reason}}`. Analysis errors pass through unchanged. Calling `snap/2` with managed-crawl options returns `{:error, {:snapshot, :managed_export_required}}` (use `:save_to` on `Crawler.crawl/2` instead).

## URL resolution and analysis pipeline

- Resolve a relative URL against a base URL without saving by calling `Crawler.Linker.url/2`.
- To rewrite document references directly, pass the occurrence collection returned by `Crawler.Analysis.occurrences_result/2` through `Crawler.Analysis.bind/2` and `Crawler.Analysis.render/4`.

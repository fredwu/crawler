# Archives and Snapshots

## Managed archives

Set `:save_to` to save a complete offline copy of a crawl. Links between saved files are rewritten to local relative paths. References to unsaved targets keep their resolved online URLs without userinfo.

When a CSS custom property contains a relative URL that resolves to different images across stylesheets, the referenced images are saved, the property keeps its online URL, and its entry in `manifest.json` has no local target.

The [README](../README.md#save-an-offline-managed-archive) has a complete example that waits until the archive is ready.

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

- Crawler publishes the archive only when no limit or deadline stopped part of the crawl. Otherwise the crawl finishes with `state: :limited` and `:reason` set to the first such limit or deadline. This includes the limits of the archive's own files, for example `{:limit, :max_files}` or `{:limit, :max_fs_entries}`.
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
- Reusing the same `:public_id` and content type replaces the existing file.
- Snapshots of different files can run at the same time below one root. Another writer of the same file gets `:destination_owned`, and so does a snapshot below a path that an archive uses.
- A snapshot that fails leaves the files beside it unchanged. It can leave an empty `resources` directory, which all snapshots share.
- Filesystem errors return `{:error, {:snapshot, operation, reason}}`. Analysis errors pass through unchanged. Calling `snap/2` with managed-crawl options returns `{:error, {:snapshot, :managed_export_required}}` (use `:save_to` on `Crawler.crawl/2` instead).

## Recovery

While Crawler saves an archive or a snapshot, it holds a claim on the path in the private `.crawler-fs-claims` directory beside the archive (for a snapshot, in the root). The claim also holds the files that are not published yet. Crawler removes both when the save ends, also when it fails. A published archive keeps its claim, so nothing overwrites it.

When the whole VM is killed during a save, the claim stays, and later saves to this path fail with `:destination_owned`. Free the path with `Crawler.recover_archive/2`:

```elixir
# An archive: the :save_to of the crawl.
Crawler.recover_archive("/Users/me/archives/elixir-2026-12-01", owners_stopped: true)

# One snapshot: the :save_to of the snapshot, and the path of its file.
Crawler.recover_archive(existing_root,
  snapshot: "resources/0123456789abcdef01234567.html",
  owners_stopped: true
)
```

Before you set `owners_stopped: true`, make sure that no other VM, container or host still saves to this path. Crawler finds a live owner only in the same VM. If you confirm wrongly, the other save fails and loses its unpublished files. A published archive or file is never changed or deleted.

| Result | Meaning |
| --- | --- |
| `{:ok, :recovered}` | The path is free. The unpublished files are gone. |
| `{:ok, :published}` | The save was complete before the VM stopped. The archive or file is there, and an archive keeps its claim. |
| `{:error, :not_confirmed}` | `owners_stopped: true` is missing. Nothing changed. |
| `{:error, :not_found}` | No claim holds this path. |
| `{:error, :live_owner}` | A save or another recovery in this VM uses the path. |
| `{:error, {:refused, reason}}` | The claim does not match its own record, or a file operation failed. What does not match stays. |

You can call it again after a refusal or after a recovery that was cut off.

**A published archive that you deleted:** the claim still holds the path. Call `Crawler.recover_archive/2` with the same options to use the path again. Without the call, a new crawl to this path fails with `:destination_owned`.

**Manual work** is necessary when the call keeps returning `:refused`:

- `:unsupported_record`: Crawler 1.6.0 made the claim.
- `:incomplete_record`, `:invalid_record` or `:invalid_journal`: the claim is damaged.
- `:ownership_changed`: a file or directory was replaced, or the volume has another device number since a restart or a new mount.
- `:promotion_uncertain`: the VM stopped while it published, and the published archive or file is not in its place now.

Then stop all crawls and snapshots that use the parent directory, and delete the claim yourself:

- For an archive, delete `.crawler-fs-claims/<archive name>` beside it.
- For a snapshot, delete its directory in `.crawler-fs-claims/resources/.crawler-fs-shared/`. A `\` in that name stands for each `/` of the file path. For a claim of Crawler 1.6.0, delete `.crawler-fs-claims/resources`.
- Crawler 1.6.0 kept unpublished files in `.crawler-fs-*` directories beside the archive. Delete them too, but keep `.crawler-fs-claims`.

A VM that stops at the start or the end of a save can also leave a directory with a name `.crawler-fs-*` in `.crawler-fs-claims` or beside it. It holds no path. You can delete it when no crawl or snapshot runs there. Keep the file `.crawler-fs-owner`.

## URL resolution and analysis pipeline

- Resolve a relative URL against a base URL without saving by calling `Crawler.Linker.url/2`.
- To rewrite document references directly, pass the occurrence collection returned by `Crawler.Analysis.occurrences_result/2` through `Crawler.Analysis.bind/2` and `Crawler.Analysis.render/4`.

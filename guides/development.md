# Development

## Toolchain and setup

Use the Erlang/OTP and Elixir versions pinned in [`.tool-versions`](https://github.com/fredwu/crawler/blob/master/.tool-versions) (OTP 26.1.1 and Elixir 1.17.3). Crawler requires Elixir 1.17 or later.

If your shell defaults to another runtime, prefix commands with `mise exec --`. Install dependencies with:

```shell
mix deps.get
```

## Verification commands

Run the same checks as CI. The ten seeded suites run only on manual dispatch:

```shell
mix format --check-formatted
mix run --no-start .github/recode.exs
mix compile --force --warnings-as-errors
MIX_ENV=test mix compile --force --warnings-as-errors
mix xref graph --no-compile --format cycles --fail-above 0
mix xref graph --no-compile --label compile-connected --fail-above 0
mix docs --warnings-as-errors
mix dialyzer
MIX_ENV=test mix test --warnings-as-errors
for seed in {1..10}; do
  MIX_ENV=test mix test --warnings-as-errors --seed "$seed" || exit 1
done
```

## CI workflow

GitHub Actions defines these jobs:

- **`static`**: compiles `dev` with `--warnings-as-errors`, checks `mix format --check-formatted`, runs Recode via `mix run --no-start .github/recode.exs`, verifies zero `mix xref` cycles and zero `compile-connected` edges, and builds docs with `mix docs --warnings-as-errors`.
- **`dialyzer`**: runs `mix dialyzer` with cached PLTs.
- **`test-1`, `test-2`, `test-3`**: runs the test suite across three parallel partitions with `--warnings-as-errors`.
- **`quality`**: required gate on every push and pull request; passes only when `static`, `dialyzer` and all three test partitions succeed.
- **`long`**: runs ten fresh seeded test suites (`seed` 1 through 10) on manual `workflow_dispatch`. If a seeded run fails, reproduce with that seed, fix the root cause, and re-run all ten seeds.

## Testing conventions

Tests run offline using [Req.Test](https://hexdocs.pm/req/Req.Test.html) through `Crawler.ReqTestSite` rather than live external websites:

- Use `Crawler.TestCase` for HTTP fixtures and clean lifecycle helpers.
- Start crawls with `start_crawl/2` so queues and resources are cleaned up automatically when the test exits.
- Wait for completion with `await_idle/1` before asserting final crawl state. For an archive, wait for the state of `Crawler.export_status/1`.
- Isolate concurrent tests with `unique_scope/1` and distinct temporary destination paths for saved files.

## License

Released under the [MIT License](../LICENSE.md).

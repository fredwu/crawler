import Config

# ExUnit capture_log stores logs and prints them when a test fails.
# A console handler prints a fetch that finishes after that window, and
# OTP reports a crash of that handler as removed_failing_handler.
config :logger,
  backends: [],
  default_handler: false,
  compile_time_purge_matching: [[level_lower_than: :debug]]

# Fetch retries keep their policy with millisecond backoff in tests.
# Localhost test fixtures and custom Req.Test adapters opt in to private hosts
# and unpinned transports by default; SSRF tests override these to `false`.
config :crawler,
  retry_base_delay: 10,
  allow_private_hosts: true,
  allow_unpinned_transport: true

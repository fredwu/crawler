defmodule Crawler.HTTP.SSRFPolicyTest do
  use ExUnit.Case, async: false

  alias Crawler.Diagnostics
  alias Crawler.Fetcher.Requester
  alias Crawler.HTTP.FinchAdapter
  alias Crawler.HTTP.NetworkPolicy
  alias Crawler.Store
  alias Crawler.StoreCookieHelpers

  defmodule AllowEverythingFilter do
    @behaviour Crawler.Fetcher.UrlFilter.Spec

    @impl true
    def filter(_url, _opts), do: {:ok, true}
  end

  test "public_ip?/1 allows globally routable addresses and rejects all non-global ranges" do
    assert NetworkPolicy.public_ip?({93, 184, 216, 34})
    assert NetworkPolicy.public_ip?({1, 1, 1, 1})
    assert NetworkPolicy.public_ip?({192, 88, 98, 1})
    assert NetworkPolicy.public_ip?({0x2606, 0x2800, 0x0220, 1, 0x0248, 0x1893, 0x25C8, 0x1946})
    # The neighbours of the blocked blocks
    assert NetworkPolicy.public_ip?({0x2001, 0x0200, 0, 0, 0, 0, 0, 1})
    assert NetworkPolicy.public_ip?({0x2003, 0, 0, 0, 0, 0, 0, 1})
    assert NetworkPolicy.public_ip?({0x3FFF, 0x1000, 0, 0, 0, 0, 0, 1})
    assert NetworkPolicy.public_ip?({0x0064, 0xFF9B, 0, 0, 0, 0, 0x5DB8, 0xD822})

    blocked = [
      # Unspecified, loopback, RFC 1918, CGNAT, link-local/metadata, test-net, multicast, reserved
      {0, 0, 0, 0},
      {10, 0, 0, 1},
      {100, 64, 0, 1},
      {100, 127, 255, 254},
      {127, 0, 0, 1},
      {169, 254, 169, 254},
      {172, 16, 0, 1},
      {192, 0, 0, 1},
      {192, 0, 2, 1},
      {192, 88, 99, 1},
      {192, 168, 1, 1},
      {198, 18, 0, 1},
      {198, 51, 100, 1},
      {203, 0, 113, 1},
      {224, 0, 0, 1},
      {240, 0, 0, 1},
      {255, 255, 255, 255},
      # IPv6 unspecified, loopback, ULA (incl. IMDSv2), link-local, multicast, docs, mapped, NAT64
      {0, 0, 0, 0, 0, 0, 0, 0},
      {0, 0, 0, 0, 0, 0, 0, 1},
      {0xFD00, 0x0EC2, 0, 0, 0, 0, 0, 0x0254},
      {0xFC00, 0, 0, 0, 0, 0, 0, 1},
      {0xFE80, 0, 0, 0, 0, 0, 0, 1},
      {0xFF02, 0, 0, 0, 0, 0, 0, 1},
      {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
      {0x3FFF, 0x0FFF, 0, 0, 0, 0, 0, 1},
      # IETF protocol assignments: Teredo, benchmarking, ORCHIDv2
      {0x2001, 0, 0x4136, 0xE378, 0x8000, 0x63BF, 0x3FFF, 0xFDD2},
      {0x2001, 0x0002, 0, 0, 0, 0, 0, 1},
      {0x2001, 0x0020, 0, 0, 0, 0, 0, 1},
      # 6to4 with 10.0.0.1 and with a public address inside
      {0x2002, 0x0A00, 0x0001, 0, 0, 0, 0, 1},
      {0x2002, 0x5DB8, 0xD822, 0, 0, 0, 0, 1},
      {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
      {0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE},
      {0x0064, 0xFF9B, 0, 0, 0, 0, 0x7F00, 0x0001}
    ]

    for ip <- blocked do
      refute NetworkPolicy.public_ip?(ip), "expected #{inspect(ip)} to be blocked"
    end
  end

  test "default-deny SSRF blocks custom url_filter on initial request and redirect" do
    plug =
      Crawler.StubPlug.new(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://169.254.169.254/latest/meta-data/")
        |> Plug.Conn.resp(302, "")
      end)

    for url <- [
          "http://127.0.0.1/secret",
          "http://0.0.0.0/secret",
          "http://100.64.0.1/secret",
          "http://169.254.169.254/latest/meta-data/",
          "http://[::1]/secret",
          "http://[fd00:ec2::254]/latest/meta-data/",
          "http://localhost/secret",
          "http://sub.localhost/secret"
        ] do
      assert {:error, {:ssrf_blocked, _}} =
               Requester.prepare(%{
                 url: url,
                 url_filter: AllowEverythingFilter,
                 allow_private_hosts: false,
                 allow_unpinned_transport: false,
                 req_options: [plug: plug]
               })
    end

    # Public host redirects to private metadata IP -> blocked even with AllowEverythingFilter
    assert {:ok, prepared} =
             Requester.prepare(%{
               url: "http://93.184.216.34/start",
               url_filter: AllowEverythingFilter,
               allow_private_hosts: false,
               allow_unpinned_transport: false,
               req_options: [plug: plug]
             })

    assert {:error, {:ssrf_blocked, "169.254.169.254"}} = Requester.send(prepared)
  end

  test "non-canonical IPv4 literals are blocked even when allow_unpinned_transport is true" do
    custom_adapter = fn req -> {req, Req.Response.new(status: 200, body: "ok")} end

    for host <- [
          "127.1",
          "0177.0.0.1",
          "0x7f000001",
          "2130706433",
          "0251.0376.0251.0376",
          "2852039166",
          "0xa9fea9fe"
        ] do
      url = "http://#{host}/secret"

      assert {:error, {:ssrf_blocked, ^host}} = NetworkPolicy.check_url(url, false)

      assert {:error, {:ssrf_blocked, _blocked}} =
               Requester.prepare(%{
                 url: url,
                 url_filter: AllowEverythingFilter,
                 allow_private_hosts: false,
                 allow_unpinned_transport: true,
                 req_options: [adapter: custom_adapter]
               })
    end
  end

  test "caller-owned transports require allow_unpinned_transport and enforce literal-IP SSRF" do
    custom_adapter = fn req -> {req, Req.Response.new(status: 200, body: "ok")} end

    finch_req = fn req, _finch, _name, _opts ->
      {req, Req.Response.new(status: 200, body: "ok")}
    end

    cases = [
      {:unix_socket, [unix_socket: "/tmp/test.sock"]},
      {:unix_socket, [finch: [unix_socket: "/tmp/test.sock"]]},
      {:proxy, [connect_options: [proxy: {:http, "proxy.example", 8080, []}]]},
      {:proxy, [finch: [conn_opts: [proxy: {:http, "proxy.example", 8080, []}]]]},
      {:proxy, [finch: [connect_options: [proxy: {:http, "proxy.example", 8080, []}]]]},
      {:proxy, [finch: [proxy: {:http, "proxy.example", 8080, []}]]},
      {:finch_request, [finch_request: finch_req]},
      {:finch, [finch: Req.Finch]},
      {:finch, [finch: [name: Req.Finch]]},
      {:adapter, [adapter: custom_adapter]}
    ]

    for {expected_reason, req_options} <- cases do
      assert {:error, {:unpinned_transport, ^expected_reason}} =
               Requester.prepare(%{
                 url: "https://example.com/",
                 allow_private_hosts: false,
                 allow_unpinned_transport: false,
                 req_options: req_options
               })

      # With allow_unpinned_transport: true, public URLs prepare while private IPs stay blocked
      assert {:ok, _prepared} =
               Requester.prepare(%{
                 url: "https://example.com/",
                 allow_private_hosts: false,
                 allow_unpinned_transport: true,
                 req_options: req_options
               })

      assert {:error, {:ssrf_blocked, "127.0.0.1"}} =
               Requester.prepare(%{
                 url: "http://127.0.0.1/",
                 allow_private_hosts: false,
                 allow_unpinned_transport: true,
                 req_options: req_options
               })
    end
  end

  test "FinchAdapter rejects nested unix_socket and proxy when unpinned transport is false" do
    for {expected, req_options} <- [
          {:unix_socket, [finch: [unix_socket: "/tmp/test.sock"]]},
          {:proxy, [finch: [conn_opts: [proxy: {:http, "proxy.example", 8080, []}]]]}
        ] do
      req =
        [url: "https://example.com/"]
        |> Keyword.merge(req_options)
        |> Req.new()
        |> Req.Request.register_options(Crawler.HTTP.options())
        |> Req.Request.merge_options(
          crawler_allow_private_hosts: false,
          crawler_allow_unpinned_transport: false,
          crawler_dns_resolver: fn _ -> [{93, 184, 216, 34}] end
        )

      assert {_returned, %Crawler.HTTP.Failure{reason: {:unpinned_transport, ^expected}}} =
               FinchAdapter.run(req)
    end
  end

  test "resolve_and_pin rejects DNS rebinding and pins public IPs with binary TLS SNI" do
    req =
      Req.Request.register_options(
        Req.new(url: "https://example.com:8443/path"),
        Crawler.HTTP.options()
      )

    # Rebinding to loopback or mixed public + private IPs is rejected
    rebind_req = Req.Request.put_option(req, :crawler_dns_resolver, fn _ -> [{127, 0, 0, 1}] end)
    assert {:error, {:ssrf_blocked, "example.com"}} = NetworkPolicy.resolve_and_pin(rebind_req)

    mixed_req =
      Req.Request.put_option(req, :crawler_dns_resolver, fn _ ->
        [{93, 184, 216, 34}, {10, 0, 0, 1}]
      end)

    assert {:error, {:ssrf_blocked, "example.com"}} = NetworkPolicy.resolve_and_pin(mixed_req)

    # Valid public IP pins socket host, Host header (with non-default port), and TLS hostname
    ok_req = Req.Request.put_option(req, :crawler_dns_resolver, fn _ -> [{93, 184, 216, 34}] end)
    assert {:ok, pinned} = NetworkPolicy.resolve_and_pin(ok_req)
    assert pinned.url.host == "93.184.216.34"
    assert Req.Request.get_header(pinned, "host") == ["example.com:8443"]
    assert pinned.options[:connect_options][:hostname] == "example.com"
    assert Mint.Core.Util.uri_host(pinned.options[:connect_options][:hostname]) == "example.com"

    ipv6_req =
      Req.Request.register_options(
        Req.new(url: "https://[2606:2800:220:1:248:1893:25c8:1946]/"),
        Crawler.HTTP.options()
      )

    assert {:ok, pinned_v6} = NetworkPolicy.resolve_and_pin(ipv6_req)

    assert pinned_v6.options[:connect_options][:hostname] ==
             "2606:2800:220:1:248:1893:25c8:1946"

    assert Mint.Core.Util.uri_host(pinned_v6.options[:connect_options][:hostname]) ==
             "[2606:2800:220:1:248:1893:25c8:1946]"
  end

  test "FinchAdapter.run/1 restores logical URL, headers, and options on bodyless 302" do
    owner = self()

    stub_stream = fn req, finch_req, name, _opts ->
      {_pid, _pool_name, _mod, _count, pool_config} = pool_supervisor(name, finch_req)
      send(owner, {:wire, req, finch_req, pool_config})

      {req, Req.Response.new(status: 302, body: "", headers: [{"location", "/next"}])}
    end

    req =
      Req.new(url: "https://example.com:8443/start", finch_request: stub_stream)
      |> Req.Request.register_options(Crawler.HTTP.options())
      |> Req.Request.merge_options(
        crawler_allow_private_hosts: false,
        crawler_allow_unpinned_transport: false,
        crawler_dns_resolver: fn "example.com" -> [{93, 184, 216, 34}] end
      )

    assert {returned, %Req.Response{status: 302}} = FinchAdapter.run(req)
    assert_received {:wire, stream_req, finch_req, pool_config}

    assert finch_req.host == "93.184.216.34"
    assert List.keyfind(finch_req.headers, "host", 0) == {"host", "example.com:8443"}
    assert pool_config.conn_opts[:hostname] == "example.com"

    assert URI.to_string(stream_req.url) == "https://example.com:8443/start"
    assert Req.Request.get_header(stream_req, "host") == []
    refute Map.has_key?(stream_req.options, :connect_options)

    assert URI.to_string(returned.url) == "https://example.com:8443/start"
    assert Req.Request.get_header(returned, "host") == []
    refute Map.has_key?(returned.options, :connect_options)
    refute Map.has_key?(returned.options, :inet6)
    refute Map.has_key?(returned.options, :finch)
  end

  test "pinned HTTPS bodyless 302 redirect preserves logical URL, headers, and cookie domain" do
    owner = self()
    scope = "ssrf-pin-redirect-#{System.unique_integer([:positive])}"
    generation = Store.generation(scope)

    stub_stream = fn req, finch_req, _name, _opts ->
      send(
        owner,
        {:hop, URI.to_string(req.url), Req.Request.get_header(req, "host"), finch_req.host,
         List.keyfind(finch_req.headers, "host", 0), List.keyfind(finch_req.headers, "cookie", 0)}
      )

      case finch_req.path do
        "/start" ->
          {req,
           Req.Response.new(
             status: 302,
             body: "",
             headers: [
               {"location", "/next"},
               {"set-cookie", "sid=abc; Path=/; Secure"}
             ]
           )}

        "/next" ->
          {req,
           Req.Response.new(
             status: 302,
             body: "",
             headers: [{"location", "https://other.example/final"}]
           )}

        "/final" ->
          {req, Req.Response.new(status: 200, body: "done")}
      end
    end

    resolver = fn
      "example.com" -> [{93, 184, 216, 34}]
      "other.example" -> [{93, 184, 216, 35}]
    end

    assert {:ok, prepared} =
             Requester.prepare(%{
               url: "https://example.com/start",
               scope: scope,
               generation: generation,
               url_filter: AllowEverythingFilter,
               allow_private_hosts: false,
               allow_unpinned_transport: false,
               dns_resolver: resolver
             })

    prepared = %{
      prepared
      | request: Req.Request.put_option(prepared.request, :finch_request, stub_stream)
    }

    assert {:ok, %Req.Response{status: 200, body: "done"} = response} =
             Requester.send(prepared, %{scope: scope, generation: generation})

    assert_received {:hop, "https://example.com/start", [], "93.184.216.34",
                     {"host", "example.com"}, nil}

    assert_received {:hop, "https://example.com/next", [], "93.184.216.34",
                     {"host", "example.com"}, {"cookie", "sid=abc"}}

    assert_received {:hop, "https://other.example/final", [], "93.184.216.35",
                     {"host", "other.example"}, nil}

    assert Req.Response.get_private(response, :crawler_url) == "https://other.example/final"

    assert StoreCookieHelpers.cookie_header(scope, "https://example.com/next", generation) ==
             "sid=abc"

    assert StoreCookieHelpers.cookie_header(scope, "https://93.184.216.34/next", generation) ==
             nil
  end

  test "HTTPS pinning merges TLS hostname cleanly with relaxed pool and unnamed Finch options" do
    owner = self()

    stub_stream = fn req, finch_req, name, _opts ->
      {_pid, _pool_name, _mod, _count, pool_config} = pool_supervisor(name, finch_req)
      send(owner, {:pinned_pool, finch_req.host, pool_config})
      {req, Req.Response.new(status: 200, body: "ok")}
    end

    # Relaxed target (/a|b) with IPv6 DNS resolution
    ipv6_resolver = fn "example.com" ->
      [{0x2606, 0x2800, 0x0220, 1, 0x0248, 0x1893, 0x25C8, 0x1946}]
    end

    assert {:ok, relaxed_prepared} =
             Requester.prepare(%{
               url: "https://example.com/a|b",
               url_filter: AllowEverythingFilter,
               allow_private_hosts: false,
               allow_unpinned_transport: false,
               dns_resolver: ipv6_resolver
             })

    relaxed_prepared = %{
      relaxed_prepared
      | request: Req.Request.put_option(relaxed_prepared.request, :finch_request, stub_stream)
    }

    assert {:ok, %Req.Response{status: 200}} = Requester.send(relaxed_prepared)
    assert_received {:pinned_pool, "2606:2800:220:1:248:1893:25c8:1946", relaxed_config}
    assert relaxed_config.conn_opts[:hostname] == "example.com"
    assert relaxed_config.conn_opts[:skip_target_validation] == true
    assert relaxed_config.conn_opts[:transport_opts][:inet6] == true

    # Unnamed Finch pool options on HTTPS
    assert {:ok, unnamed_prepared} =
             Requester.prepare(%{
               url: "https://example.com/plain",
               url_filter: AllowEverythingFilter,
               allow_private_hosts: false,
               allow_unpinned_transport: false,
               dns_resolver: fn "example.com" -> [{93, 184, 216, 34}] end,
               req_options: [finch: [conn_max_idle_time: 10_000]]
             })

    unnamed_prepared = %{
      unnamed_prepared
      | request: Req.Request.put_option(unnamed_prepared.request, :finch_request, stub_stream)
    }

    assert {:ok, %Req.Response{status: 200}} = Requester.send(unnamed_prepared)
    assert_received {:pinned_pool, "93.184.216.34", unnamed_config}
    assert unnamed_config.conn_opts[:hostname] == "example.com"

    assert unnamed_config.conn_max_idle_time ==
             System.convert_time_unit(10_000, :millisecond, :native)
  end

  test "dynamic pool cap reuses existing pools and never evicts active in-flight pools" do
    original_cap = Application.fetch_env(:crawler, :max_dynamic_pools)
    Application.put_env(:crawler, :max_dynamic_pools, 2)
    on_exit(fn -> restore_env(:max_dynamic_pools, original_cap) end)

    # Fill cap with pools A and B
    assert {_req, %Req.Response{body: {name_a, pool_a, pid_a}}} =
             run_dynamic_pool(20_001, &capture_dynamic_pool/4)

    assert {_req, %Req.Response{body: {name_b, pool_b, pid_b}}} =
             run_dynamic_pool(20_002, &capture_dynamic_pool/4)

    # Reusing existing pool A must not evict pool B
    assert {_req, %Req.Response{body: {^name_a, ^pool_a, ^pid_a}}} =
             run_dynamic_pool(20_001, &capture_dynamic_pool/4)

    assert {^pid_b, _, _, _, _} = Finch.Pool.Manager.get_pool_supervisor(name_b, pool_b)

    # Starting pool C evicts LRU idle pool B, keeping MRU pool A intact
    assert {_req, %Req.Response{body: {name_c, pool_c, pid_c}}} =
             run_dynamic_pool(20_003, &capture_dynamic_pool/4)

    assert {^pid_a, _, _, _, _} = Finch.Pool.Manager.get_pool_supervisor(name_a, pool_a)
    refute Process.alive?(pid_b)

    refute Map.has_key?(
             :sys.get_state(Crawler.HTTP.Finch.DynamicManager).pools,
             Finch.Pool.to_name(pool_b)
           )

    assert {^pid_c, _, _, _, _} = Finch.Pool.Manager.get_pool_supervisor(name_c, pool_c)

    assert DynamicSupervisor.count_children(Finch.Pool.Manager.supervisor_name(name_c)).active <=
             2

    # Active in-flight pools must never be evicted mid-request
    owner = self()
    task_x = Task.async(fn -> run_dynamic_pool(20_004, blocking_stream(owner, :x)) end)
    task_y = Task.async(fn -> run_dynamic_pool(20_005, blocking_stream(owner, :y)) end)

    assert_receive {:in_flight, :x, pid_x}, 5_000
    assert_receive {:in_flight, :y, pid_y}, 5_000

    # Cap is full with 2 active pools -> 3rd distinct pool fails cleanly without killing X or Y
    assert {_req, %Req.TransportError{reason: :pool_exhausted}} =
             run_dynamic_pool(20_006, &capture_dynamic_pool/4)

    send(pid_x, :release)
    send(pid_y, :release)

    assert {_req, %Req.Response{status: 200, body: :x}} = Task.await(task_x, 5_000)
    assert {_req, %Req.Response{status: 200, body: :y}} = Task.await(task_y, 5_000)

    # Once active leases are released, a new pool succeeds immediately
    assert {_req, %Req.Response{status: 200}} =
             run_dynamic_pool(20_006, &capture_dynamic_pool/4)

    # A crashed caller releases its lease automatically via monitor :DOWN
    crash_pid = spawn(fn -> run_dynamic_pool(20_007, blocking_stream(owner, :crash)) end)

    assert_receive {:in_flight, :crash, ^crash_pid}, 5_000
    ref = Process.monitor(crash_pid)
    Process.exit(crash_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^crash_pid, :killed}, 5_000
    wait_for_zero_leases(100)

    # Both slots are now idle/evictable -> two new distinct pools succeed
    assert {_req, %Req.Response{status: 200}} =
             run_dynamic_pool(20_008, &capture_dynamic_pool/4)

    assert {_req, %Req.Response{status: 200}} =
             run_dynamic_pool(20_009, &capture_dynamic_pool/4)
  end

  test "DynamicManager restart resets dynamic Finch pools cleanly without leaking capacity" do
    original_cap = Application.fetch_env(:crawler, :max_dynamic_pools)
    Application.put_env(:crawler, :max_dynamic_pools, 2)
    on_exit(fn -> restore_env(:max_dynamic_pools, original_cap) end)

    # Create one idle pool and one active in-flight pool
    assert {_req, %Req.Response{body: {name_idle, _pool_idle, pid_idle}}} =
             run_dynamic_pool(21_001, &capture_dynamic_pool/4)

    owner = self()
    task = Task.async(fn -> run_dynamic_pool(21_002, blocking_stream(owner, :active)) end)
    assert_receive {:in_flight, :active, active_caller}, 5_000

    manager_pid = Process.whereis(Crawler.HTTP.Finch.DynamicManager)
    finch_pid = Process.whereis(name_idle)
    ref_manager = Process.monitor(manager_pid)
    ref_finch = Process.monitor(finch_pid)
    ref_idle = Process.monitor(pid_idle)

    Process.exit(manager_pid, :kill)
    assert_receive {:DOWN, ^ref_manager, :process, ^manager_pid, :killed}, 5_000
    assert_receive {:DOWN, ^ref_finch, :process, ^finch_pid, _reason}, 5_000
    assert_receive {:DOWN, ^ref_idle, :process, ^pid_idle, _reason}, 5_000

    send(active_caller, :release)
    assert {_req, %Req.Response{status: 200, body: :active}} = Task.await(task, 5_000)

    wait_for_manager_restart(manager_pid, 100)

    # Full capacity is available again after the coordinated restart
    assert {_req, %Req.Response{status: 200}} = run_dynamic_pool(21_003, &capture_dynamic_pool/4)
    assert {_req, %Req.Response{status: 200}} = run_dynamic_pool(21_004, &capture_dynamic_pool/4)
    assert {_req, %Req.Response{status: 200}} = run_dynamic_pool(21_005, &capture_dynamic_pool/4)
  end

  test "DynamicManager owns pool_max_idle_time and preserves pinned hostname on recreate" do
    owner = self()

    stub_stream = fn req, finch_req, name, _opts ->
      pool = request_pool(finch_req)

      {pid, _pool_name, _mod, _count, pool_config} =
        Finch.Pool.Manager.get_pool_supervisor(name, pool)

      send(owner, {:managed_pool, name, pool, pid, pool_config})
      {req, Req.Response.new(status: 200, body: "ok")}
    end

    prepare = fn ->
      assert {:ok, prepared} =
               Requester.prepare(%{
                 url: "https://example.com/idle-test",
                 url_filter: AllowEverythingFilter,
                 allow_private_hosts: false,
                 allow_unpinned_transport: false,
                 dns_resolver: fn "example.com" -> [{93, 184, 216, 34}] end,
                 req_options: [finch: [pool_max_idle_time: 30]]
               })

      %{prepared | request: Req.Request.put_option(prepared.request, :finch_request, stub_stream)}
    end

    assert {:ok, %Req.Response{status: 200}} = Requester.send(prepare.())
    assert_receive {:managed_pool, name, pool, pid1, config1}
    assert config1.conn_opts[:hostname] == "example.com"
    assert config1.pool_max_idle_time == :infinity

    ref = Process.monitor(pid1)
    assert_receive {:DOWN, ^ref, :process, ^pid1, _reason}, 5_000
    refute Process.alive?(pid1)

    refute Map.has_key?(
             :sys.get_state(Crawler.HTTP.Finch.DynamicManager).pools,
             Finch.Pool.to_name(pool)
           )

    # Re-acquiring creates a fresh pool with the exact pinned hostname rather than default config
    assert {:ok, %Req.Response{status: 200}} = Requester.send(prepare.())
    assert_receive {:managed_pool, ^name, ^pool, pid2, config2}
    assert pid2 != pid1
    assert config2.conn_opts[:hostname] == "example.com"
    assert config2.pool_max_idle_time == :infinity
  end

  test "IPv6 and relaxed HTTP requests use fixed pools rather than DynamicManager" do
    owner = self()

    stub_stream = fn req, _finch_req, name, _opts ->
      send(owner, {:pool_name, name})
      {req, Req.Response.new(status: 200, body: "ok")}
    end

    cases = [
      {"http://[::1]:8080/plain", Crawler.HTTP.Finch.Inet6},
      {"http://127.0.0.1:8080/a|b", Crawler.HTTP.Finch.Relaxed},
      {"http://[::1]:8080/a|b", Crawler.HTTP.Finch.RelaxedInet6}
    ]

    for {url, expected_pool} <- cases do
      assert {:ok, prepared} =
               Requester.prepare(%{
                 url: url,
                 url_filter: AllowEverythingFilter,
                 allow_private_hosts: true,
                 allow_unpinned_transport: true
               })

      prepared = %{
        prepared
        | request: Req.Request.put_option(prepared.request, :finch_request, stub_stream)
      }

      assert {:ok, %Req.Response{status: 200}} = Requester.send(prepared)
      assert_received {:pool_name, ^expected_pool}
      {:ok, %{default_pool_config: default_cfg}} = Registry.meta(expected_pool, :config)
      assert default_cfg.pool_max_idle_time == 60_000
    end
  end

  test "DynamicManager owns pool_max_idle_time: 0 and expires immediately after lease release" do
    owner = self()

    stub_stream = fn req, finch_req, name, _opts ->
      pool = request_pool(finch_req)

      {pid, _pool_name, _mod, _count, pool_config} =
        Finch.Pool.Manager.get_pool_supervisor(name, pool)

      send(owner, {:zero_idle_pool, name, pool, pid, pool_config})
      {req, Req.Response.new(status: 200, body: "ok")}
    end

    prepare = fn ->
      assert {:ok, prepared} =
               Requester.prepare(%{
                 url: "https://example.com/zero-idle",
                 url_filter: AllowEverythingFilter,
                 allow_private_hosts: false,
                 allow_unpinned_transport: false,
                 dns_resolver: fn "example.com" -> [{93, 184, 216, 34}] end,
                 req_options: [finch: [pool_max_idle_time: 0]]
               })

      %{prepared | request: Req.Request.put_option(prepared.request, :finch_request, stub_stream)}
    end

    assert {:ok, %Req.Response{status: 200}} = Requester.send(prepare.())
    assert_receive {:zero_idle_pool, name, pool, pid1, config1}
    assert config1.conn_opts[:hostname] == "example.com"
    assert config1.pool_max_idle_time == :infinity

    ref = Process.monitor(pid1)
    assert_receive {:DOWN, ^ref, :process, ^pid1, _reason}, 5_000
    refute Process.alive?(pid1)

    assert {:ok, %Req.Response{status: 200}} = Requester.send(prepare.())
    assert_receive {:zero_idle_pool, ^name, ^pool, pid2, config2}
    assert pid2 != pid1
    assert config2.conn_opts[:hostname] == "example.com"
    assert config2.pool_max_idle_time == :infinity
  end

  test "Stream does not auto-create an untracked default pool on Dynamic Finch after restart" do
    # Ensure the dynamic stack is running and clear any leftover pools via restart.
    assert {_req, %Req.Response{status: 200}} =
             run_dynamic_pool(22_001, &capture_dynamic_pool/4)

    manager_pid = Process.whereis(Crawler.HTTP.Finch.DynamicManager)
    ref = Process.monitor(manager_pid)
    Process.exit(manager_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^manager_pid, :killed}, 5_000
    wait_for_manager_restart(manager_pid, 100)

    req =
      Req.new(url: "https://93.184.216.34/after-restart")
      |> Req.Request.register_options(Crawler.HTTP.options())

    finch_req =
      Finch.build(:get, "https://93.184.216.34/after-restart", [], nil,
        pool_tag: :crypto.hash(:sha256, "missing-after-restart")
      )

    assert {_returned, %Req.TransportError{reason: :pool_not_available}} =
             Crawler.HTTP.Stream.stream(req, finch_req, Crawler.HTTP.Finch.Dynamic, [])

    sup = Finch.Pool.Manager.supervisor_name(Crawler.HTTP.Finch.Dynamic)
    assert DynamicSupervisor.count_children(sup).active == 0

    # Also cover the restart interval where the Dynamic Finch Registry itself is absent.
    if dyn_sup = Process.whereis(Crawler.HTTP.Finch.DynamicSupervisor) do
      dyn_ref = Process.monitor(dyn_sup)
      :ok = DynamicSupervisor.terminate_child(Req.FinchSupervisor, dyn_sup)
      assert_receive {:DOWN, ^dyn_ref, :process, ^dyn_sup, _reason}, 5_000
    end

    assert Process.whereis(Crawler.HTTP.Finch.Dynamic) == nil

    assert {_returned, %Req.TransportError{reason: :pool_not_available}} =
             Crawler.HTTP.Stream.stream(req, finch_req, Crawler.HTTP.Finch.Dynamic, [])

    # Even if Dynamic Finch restarts during exception telemetry before rescue runs,
    # the missing-Registry ArgumentError is still identified from the exception/stacktrace.
    handler_id = {:ssrf_policy_test_registry_restart, make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        [:finch, :request, :exception],
        fn _event, _measurements, %{name: Crawler.HTTP.Finch.Dynamic}, _config ->
          _ = run_dynamic_pool(22_002, &capture_dynamic_pool/4)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert Process.whereis(Crawler.HTTP.Finch.Dynamic) == nil

    assert {_returned, %Req.TransportError{reason: :pool_not_available}} =
             Crawler.HTTP.Stream.stream(req, finch_req, Crawler.HTTP.Finch.Dynamic, [])

    assert Process.whereis(Crawler.HTTP.Finch.Dynamic) != nil
  end

  test "concurrent cold-start dynamic pool acquires never exit with :noproc" do
    if sup = Process.whereis(Crawler.HTTP.Finch.DynamicSupervisor) do
      ref = Process.monitor(sup)
      :ok = DynamicSupervisor.terminate_child(Req.FinchSupervisor, sup)
      assert_receive {:DOWN, ^ref, :process, ^sup, _reason}, 5_000
    end

    parent = self()

    tasks =
      for index <- 1..12 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> :ok
          end

          run_dynamic_pool(23_000 + index, &capture_dynamic_pool/4)
        end)
      end

    for _ <- 1..12, do: assert_receive({:ready, _pid}, 5_000)
    for task <- tasks, do: send(task.pid, :go)

    results = Enum.map(tasks, &Task.await(&1, 5_000))
    assert Enum.all?(results, &match?({_req, %Req.Response{status: 200}}, &1))
  end

  test "IPv6 Host header preserves non-default ports and omits default ports" do
    assert NetworkPolicy.format_host_header("::1", "http", 80) == "[::1]"
    assert NetworkPolicy.format_host_header("::1", "https", 443) == "[::1]"
    assert NetworkPolicy.format_host_header("::1", "http", 8080) == "[::1]:8080"
    assert NetworkPolicy.format_host_header("::1", "https", 8443) == "[::1]:8443"
  end

  test "FinchAdapter does not create dynamic atoms across distinct connect_options" do
    noop_stream = fn req, finch_req, _name, _opts ->
      host_header = List.keyfind(finch_req.headers, "host", 0)
      {req, Req.Response.new(status: 200, body: host_header)}
    end

    # Warm up fixed Finch instance once
    warm =
      Req.new(
        url: "http://[::1]:8080/",
        connect_options: [timeout: 1_000],
        finch_request: noop_stream
      )
      |> Req.Request.register_options(Crawler.HTTP.options())
      |> Req.Request.merge_options(
        crawler_allow_private_hosts: true,
        crawler_allow_unpinned_transport: true
      )

    assert {_req, %Req.Response{status: 200}} = FinchAdapter.run(warm)

    atoms_before = :erlang.system_info(:atom_count)

    for timeout <- 1_001..1_020 do
      req =
        Req.new(
          url: "http://[::1]:8080/",
          connect_options: [timeout: timeout],
          finch_request: noop_stream
        )
        |> Req.Request.register_options(Crawler.HTTP.options())
        |> Req.Request.merge_options(
          crawler_allow_private_hosts: true,
          crawler_allow_unpinned_transport: true
        )

      {returned, %Req.Response{status: 200, body: wire_host}} = FinchAdapter.run(req)
      assert wire_host == {"host", "[::1]:8080"}
      assert Req.Request.get_header(returned, "host") == []
    end

    assert :erlang.system_info(:atom_count) == atoms_before
  end

  test "Diagnostics.url/1 redacts both userinfo and query strings" do
    assert Diagnostics.url("https://user:pass@example.com/path?token=secret&api_key=123#frag") ==
             "https://example.com/path"
  end

  defp pool_supervisor(name, finch_req) do
    Finch.Pool.Manager.get_pool_supervisor(name, request_pool(finch_req))
  end

  defp request_pool(finch_req) do
    Finch.Pool.from_name({finch_req.scheme, finch_req.host, finch_req.port, finch_req.pool_tag})
  end

  defp run_dynamic_pool(timeout, callback) do
    Req.new(
      url: "http://127.0.0.1:8080/",
      connect_options: [timeout: timeout],
      finch_request: callback
    )
    |> Req.Request.register_options(Crawler.HTTP.options())
    |> Req.Request.merge_options(
      crawler_allow_private_hosts: true,
      crawler_allow_unpinned_transport: true
    )
    |> FinchAdapter.run()
  end

  defp capture_dynamic_pool(req, finch_req, name, _opts) do
    pool = request_pool(finch_req)
    {pid, _, _, _, _} = Finch.Pool.Manager.get_pool_supervisor(name, pool)
    {req, Req.Response.new(status: 200, body: {name, pool, pid})}
  end

  defp blocking_stream(owner, label) do
    fn req, _finch_req, _name, _opts ->
      send(owner, {:in_flight, label, self()})

      receive do
        :release -> {req, Req.Response.new(status: 200, body: label)}
      after
        5_000 -> {req, Req.Response.new(status: 500, body: :timeout)}
      end
    end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:crawler, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:crawler, key)

  defp wait_for_zero_leases(0), do: flunk("expected dynamic pool leases to drain")

  defp wait_for_zero_leases(attempts) do
    if map_size(:sys.get_state(Crawler.HTTP.Finch.DynamicManager).leases) == 0 do
      :ok
    else
      Process.sleep(1)
      wait_for_zero_leases(attempts - 1)
    end
  end

  defp wait_for_manager_restart(_old_pid, 0), do: flunk("expected DynamicManager to restart")

  defp wait_for_manager_restart(old_pid, attempts) do
    case Process.whereis(Crawler.HTTP.Finch.DynamicManager) do
      pid when is_pid(pid) and pid != old_pid ->
        :ok

      _other ->
        Process.sleep(1)
        wait_for_manager_restart(old_pid, attempts - 1)
    end
  end
end

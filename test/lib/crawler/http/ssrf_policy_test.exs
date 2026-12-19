defmodule Crawler.HTTP.SSRFPolicyTest do
  use ExUnit.Case, async: false

  alias Crawler.Diagnostics
  alias Crawler.Fetcher.Requester
  alias Crawler.HTTP.FinchAdapter
  alias Crawler.HTTP.NetworkPolicy

  defmodule AllowEverythingFilter do
    @behaviour Crawler.Fetcher.UrlFilter.Spec

    @impl true
    def filter(_url, _opts), do: {:ok, true}
  end

  test "public_ip?/1 allows globally routable addresses and rejects all non-global ranges" do
    assert NetworkPolicy.public_ip?({93, 184, 216, 34})
    assert NetworkPolicy.public_ip?({1, 1, 1, 1})
    assert NetworkPolicy.public_ip?({0x2606, 0x2800, 0x0220, 1, 0x0248, 0x1893, 0x25C8, 0x1946})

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
      {192, 168, 1, 1},
      {198, 18, 0, 1},
      {198, 51, 100, 1},
      {203, 0, 113, 1},
      {224, 0, 0, 1},
      {240, 0, 0, 1},
      {255, 255, 255, 255},
      # IPv6 unspecified, loopback, ULA (including AWS IMDSv2 IPv6), link-local, multicast, docs, IPv4-mapped, NAT64
      {0, 0, 0, 0, 0, 0, 0, 0},
      {0, 0, 0, 0, 0, 0, 0, 1},
      {0xFD00, 0x0EC2, 0, 0, 0, 0, 0, 0x0254},
      {0xFC00, 0, 0, 0, 0, 0, 0, 1},
      {0xFE80, 0, 0, 0, 0, 0, 0, 1},
      {0xFF02, 0, 0, 0, 0, 0, 0, 1},
      {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
      {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
      {0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE},
      {0x0064, 0xFF9B, 0, 0, 0, 0, 0x7F00, 0x0001}
    ]

    for ip <- blocked do
      refute NetworkPolicy.public_ip?(ip), "expected #{inspect(ip)} to be blocked"
    end
  end

  test "default-deny SSRF cannot be bypassed by a custom url_filter on initial request or redirect" do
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

  test "caller-owned transports require allow_unpinned_transport and still enforce literal-IP SSRF" do
    custom_adapter = fn req -> {req, Req.Response.new(status: 200, body: "ok")} end

    finch_req = fn req, _finch, _name, _opts ->
      {req, Req.Response.new(status: 200, body: "ok")}
    end

    cases = [
      {:unix_socket, [unix_socket: "/tmp/test.sock"]},
      {:proxy, [connect_options: [proxy: {:http, "proxy.example", 8080, []}]]},
      {:finch_request, [finch_request: finch_req]},
      {:finch, [finch: Req.Finch]},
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

      # With allow_unpinned_transport: true, public URL prepares, but private literal IP stays blocked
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

  test "resolve_and_pin rejects DNS rebinding to private IPs and pins validated public IPs with SNI" do
    req =
      Req.new(url: "https://example.com:8443/path")
      |> Req.Request.register_options(Crawler.HTTP.options())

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
    assert pinned.options[:connect_options][:hostname] == ~c"example.com"
  end

  test "IPv6 Host header preserves non-default ports and omits default ports" do
    assert NetworkPolicy.format_host_header("::1", "http", 80) == "[::1]"
    assert NetworkPolicy.format_host_header("::1", "https", 443) == "[::1]"
    assert NetworkPolicy.format_host_header("::1", "http", 8080) == "[::1]:8080"
    assert NetworkPolicy.format_host_header("::1", "https", 8443) == "[::1]:8443"
  end

  test "FinchAdapter does not create dynamic atoms across distinct connect_options" do
    noop_stream = fn req, finch_req, _name, _opts ->
      {req, Req.Response.new(status: 200, body: "#{finch_req.host}:#{finch_req.port}")}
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

      {returned, %Req.Response{status: 200}} = FinchAdapter.run(req)
      assert Req.Request.get_header(returned, "host") == ["[::1]:8080"]
    end

    assert :erlang.system_info(:atom_count) == atoms_before
  end

  test "Diagnostics.url/1 redacts both userinfo and query strings" do
    assert Diagnostics.url("https://user:pass@example.com/path?token=secret&api_key=123#frag") ==
             "https://example.com/path"
  end
end

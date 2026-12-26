defmodule Crawler.CookiesTest do
  use ExUnit.Case, async: true

  import Crawler.CookieHelpers

  alias Crawler.Cookies
  alias Crawler.Cookies.Jar
  alias Crawler.Cookies.PublicSuffix

  test "host-only cookies follow the request path and stay on that host" do
    jar =
      store_cookies([], "http://example.com/page", [
        "session=abc; Path=/",
        "admin=1; Path=/admin"
      ])

    assert pairs(cookie_header(jar, "http://example.com/page")) == %{"session" => "abc"}

    assert pairs(cookie_header(jar, "http://example.com/admin/users")) == %{
             "session" => "abc",
             "admin" => "1"
           }

    assert cookie_header(jar, "http://www.example.com/page") == nil
    assert cookie_header(jar, "http://other.test/page") == nil
  end

  test "a missing path uses the request directory" do
    jar = store_cookies([], "http://example.com/foo/bar", ["id=1"])

    assert cookie_header(jar, "http://example.com/foo") == "id=1"
    assert cookie_header(jar, "http://example.com/foo/other") == "id=1"
    assert cookie_header(jar, "http://example.com/foobar") == nil
    assert cookie_header(jar, "http://example.com/") == nil
  end

  test "a domain cookie is stored only when it covers the response host" do
    jar = store_cookies([], "http://example.com/a", ["id=1; Domain=example.com"])

    assert cookie_header(jar, "http://www.example.com/a") == "id=1"
    assert cookie_header(jar, "http://example.com/a") == "id=1"
    assert cookie_header(jar, "http://notexample.com/a") == nil

    assert cookie_entries(store_cookies([], "http://example.com/a", ["id=1; Domain=evil.com"])) ==
             []

    assert cookie_header(store_cookies([], "http://127.0.0.1/a", ["id=1"]), "http://127.0.0.1/b") ==
             "id=1"
  end

  test "secure cookies stay on https and expiry removes a cookie" do
    secure = store_cookies([], "https://example.com/a", ["id=1; Secure; HttpOnly"])
    assert cookie_header(secure, "https://example.com/b") == "id=1"
    assert cookie_header(secure, "http://example.com/b") == nil

    expired =
      store_cookies([], "http://example.com/a", ["id=1; Expires=Tue, 01 Jan 1980 00:00:00 GMT"])

    assert cookie_entries(expired) == []

    kept =
      store_cookies([], "http://example.com/a", [
        "id=1; Max-Age=60; Expires=Tue, 01 Jan 1980 00:00:00 GMT"
      ])

    assert cookie_header(kept, "http://example.com/b") == "id=1"

    deleted = store_cookies(kept, "http://example.com/a", ["id=1; Max-Age=0"])
    assert cookie_header(deleted, "http://example.com/b") == nil

    invalid_age =
      store_cookies([], "http://example.com/a", [
        "id=1; Max-Age=nope; Expires=Tue, 01 Jan 1980 00:00:00 GMT"
      ])

    assert cookie_entries(invalid_age) == []

    invalid_date = store_cookies([], "http://example.com/a", ["id=1; Expires=not-a-date"])
    assert cookie_header(invalid_date, "http://example.com/b") == "id=1"
  end

  test "a dashed expires date deletes a cookie and max-age is checked again later" do
    dashed =
      store_cookies([], "http://example.com/a", ["id=1; Expires=Thu, 01-Jan-1970 00:00:01 GMT"])

    assert cookie_entries(dashed) == []

    rfc850 =
      store_cookies([], "http://example.com/a", [
        "id=1; Expires=Thursday, 01-Jan-1970 00:00:01 GMT"
      ])

    assert cookie_entries(rfc850) == []

    future =
      store_cookies([], "http://example.com/a", ["id=1; Expires=Thu, 01-Jan-2099 00:00:00 GMT"])

    assert cookie_header(future, "http://example.com/b") == "id=1"

    url = "http://example.com/a"

    jar =
      store_cookies([], url, [
        "id=1; Max-Age=1; Expires=Thu, 01-Jan-2099 00:00:00 GMT; Path=/"
      ])

    assert [%{expires_at: deadline}] = cookie_entries(jar)

    if DateTime.compare(deadline, DateTime.utc_now()) == :gt do
      assert cookie_header(jar, url) == "id=1"
    end

    {jar, 1} = Jar.prune(jar, DateTime.add(deadline, 1, :second))
    assert cookie_header(jar, url) == nil
  end

  test "a public suffix cannot be a cookie domain" do
    assert cookie_entries(store_cookies([], "http://a.com/a", ["stolen=1; Domain=com"])) ==
             []

    assert cookie_entries(
             store_cookies([], "http://shop.example.co.uk/a", ["id=1; Domain=co.uk"])
           ) == []

    assert cookie_entries(store_cookies([], "http://a.com.au/a", ["id=1; Domain=com.au"])) ==
             []

    assert cookie_entries(store_cookies([], "http://a.github.io/a", ["id=1; Domain=github.io"])) ==
             []

    assert cookie_entries(
             store_cookies([], "http://bucket.s3.amazonaws.com/a", [
               "id=1; Domain=s3.amazonaws.com"
             ])
           ) == []

    assert cookie_entries(store_cookies([], "http://www.ck/a", ["id=1; Domain=ck"])) == []

    assert cookie_entries(store_cookies([], "http://www.foo.ck/a", ["id=1; Domain=foo.ck"])) ==
             []

    shared = store_cookies([], "http://www.example.com/a", ["id=1; Domain=example.com"])
    assert cookie_header(shared, "http://shop.example.com/a") == "id=1"
    assert cookie_header(shared, "http://example.org/a") == nil

    uk = store_cookies([], "http://www.example.co.uk/a", ["id=1; Domain=example.co.uk"])
    assert cookie_header(uk, "http://shop.example.co.uk/a") == "id=1"
    assert cookie_header(uk, "http://other.co.uk/a") == nil

    pages = store_cookies([], "http://foo.a.github.io/a", ["id=1; Domain=a.github.io"])
    assert cookie_header(pages, "http://bar.a.github.io/a") == "id=1"
    assert cookie_header(pages, "http://b.github.io/a") == nil

    host_only = store_cookies([], "http://a.github.io/a", ["id=1"])
    assert cookie_header(host_only, "http://a.github.io/b") == "id=1"
    assert cookie_header(host_only, "http://b.github.io/b") == nil

    exception = store_cookies([], "http://www.ck/a", ["id=1; Domain=www.ck"])
    assert cookie_header(exception, "http://www.ck/b") == "id=1"
    assert cookie_header(exception, "http://other.ck/b") == nil

    bucket =
      store_cookies([], "http://x.bucket.s3.amazonaws.com/a", [
        "id=1; Domain=bucket.s3.amazonaws.com"
      ])

    assert cookie_header(bucket, "http://y.bucket.s3.amazonaws.com/a") == "id=1"

    nested =
      store_cookies([], "http://bar.foo.ck/a", ["id=1; Domain=bar.foo.ck"])

    assert cookie_header(nested, "http://shop.bar.foo.ck/a") == "id=1"
    assert cookie_header(nested, "http://other.foo.ck/a") == nil
  end

  test "a trailing dot and a unicode domain match in ascii form" do
    dotted = store_cookies([], "http://www.example.com/a", ["id=1; Domain=example.com."])

    assert [%{domain: "example.com", host_only?: false}] = cookie_entries(dotted)
    assert cookie_header(dotted, "http://shop.example.com/a") == "id=1"

    unicode =
      store_cookies([], "http://www.xn--exmple-cua.com/a", ["id=1; Domain=EXÄMPLE.COM."])

    assert [%{domain: "exämple.com", host_only?: false}] = cookie_entries(unicode)
    assert cookie_header(unicode, "http://shop.xn--exmple-cua.com/a") == "id=1"
    assert cookie_header(unicode, "http://example.org/a") == nil
  end

  test "a year below 1601 makes the expires date invalid" do
    early =
      store_cookies([], "http://example.com/a", ["id=1; Expires=01 Jan 1500 00:00:00 GMT 2099"])

    assert [%{expires_at: nil}] = cookie_entries(early)
    assert cookie_header(early, "http://example.com/b") == "id=1"

    sixteen =
      store_cookies([], "http://example.com/a", ["id=1; Expires=01 Jan 1600 00:00:00 GMT"])

    assert [%{expires_at: nil}] = cookie_entries(sixteen)
    assert cookie_header(sixteen, "http://example.com/b") == "id=1"

    assert cookie_entries(
             store_cookies([], "http://example.com/a", ["id=1; Expires=01 Jan 1601 00:00:00 GMT"])
           ) == []
  end

  test "a huge max-age is capped instead of walking the calendar" do
    {:reductions, before} = Process.info(self(), :reductions)

    jar =
      store_cookies([], "http://example.com/a", ["id=1; Max-Age=100000000000000000000"])

    {:reductions, later} = Process.info(self(), :reductions)
    assert later - before < 100_000
    assert [%{expires_at: %DateTime{year: 9999}}] = cookie_entries(jar)
    assert cookie_header(jar, "http://example.com/b") == "id=1"
  end

  test "a domain attribute that names the address of the host keeps the cookie on that host" do
    for {host, domain} <- [
          {"127.0.0.1", "127.0.0.1"},
          {"127.0.0.1..", "127.0.0.1"},
          {"127.0.0.1..", "127.0.0.1."},
          {"[::1]", "[::1]"},
          {"[::1]", "::1"}
        ] do
      jar = store_cookies([], "http://#{host}/a", ["id=1; Domain=#{domain}"])

      assert [%{host_only?: true}] = cookie_entries(jar)
      assert cookie_header(jar, "http://#{host}/b") == "id=1"
      assert cookie_header(jar, "http://evil.127.0.0.1/a") == nil
    end

    for {host, domain} <- [
          {"evil.127.0.0.1", "127.0.0.1"},
          {"127.0.0.1", "127.0.0.2"},
          {"127.0.0.1", "0.0.1"},
          {"127.0.0.1", "example.com"}
        ] do
      assert cookie_entries(store_cookies([], "http://#{host}/a", ["id=1; Domain=#{domain}"])) ==
               []
    end
  end

  test "an empty domain attribute is ignored" do
    for attribute <- ["Domain=", "Domain= ", "Domain", "Domain=."] do
      jar = store_cookies([], "http://example.com/a", ["id=1; #{attribute}"])

      assert [%{domain: "example.com", host_only?: true}] = cookie_entries(jar)
      assert cookie_header(jar, "http://example.com/b") == "id=1"
      assert cookie_header(jar, "http://www.example.com/b") == nil
    end

    shared = store_cookies([], "http://example.com/a", ["id=1; Domain=example.com; Domain="])
    assert cookie_header(shared, "http://www.example.com/b") == "id=1"
  end

  test "a domain attribute that names the public suffix of the host keeps the cookie on that host" do
    for host <- ["github.io", "com", "s3.amazonaws.com"], domain <- [host, "." <> host] do
      jar = store_cookies([], "http://#{host}/a", ["id=1; Domain=#{domain}"])

      assert [%{domain: ^host, host_only?: true}] = cookie_entries(jar)
      assert cookie_header(jar, "http://#{host}/b") == "id=1"
      assert cookie_header(jar, "http://a.#{host}/b") == nil
    end
  end

  test "a trailing-dot host-only cookie is replaced on the bare host" do
    jar = store_cookies([], "http://example.com../a", ["id=1"])

    assert [%{domain: "example.com", host_only?: true}] = cookie_entries(jar)
    assert cookie_header(jar, "http://example.com/b") == "id=1"
    assert cookie_header(jar, "http://www.example.com/b") == nil

    replaced = store_cookies(jar, "http://example.com./a", ["id=2"])
    assert [%{domain: "example.com", value: "2"}] = cookie_entries(replaced)
    assert cookie_header(replaced, "http://example.com../b") == "id=2"

    assert cookie_entries(store_cookies(jar, "http://example.com/a", ["id=1; Max-Age=0"])) ==
             []
  end

  test "a domain attribute that is not utf-8 is ignored" do
    header = "id=1; Domain=ex" <> <<255>> <> "ample.com"

    assert [%{name: "ok", value: "1", host_only?: true}] =
             cookie_entries(store_cookies([], "http://example.com/a", [header, "ok=1"]))
  end

  test "another idna spelling of the same domain replaces the cookie" do
    planted = store_cookies([], "http://www.example.com/a", ["id=1; Domain=example。com"])
    assert [%{domain: "example。com", host_only?: false}] = cookie_entries(planted)
    assert cookie_header(planted, "http://shop.example.com/a") == "id=1"

    assert cookie_entries(
             store_cookies(planted, "http://www.example.com/a", [
               "id=1; Domain=example.com; Max-Age=0"
             ])
           ) == []

    unicode =
      store_cookies([], "http://www.xn--exmple-cua.com/a", ["id=1; Domain=exämple.com"])

    assert [%{domain: "exämple.com"}] = cookie_entries(unicode)

    assert cookie_entries(
             store_cookies(unicode, "http://www.xn--exmple-cua.com/a", [
               "id=1; Domain=xn--exmple-cua.com; Max-Age=0"
             ])
           ) == []
  end

  test "a domain attribute that is an address only after idna is rejected" do
    assert cookie_entries(
             store_cookies([], "http://evil.127.0.0.1/a", ["id=1; Domain=１２７.０.０.１"])
           ) == []

    assert cookie_entries(
             store_cookies([], "http://evil.127.0.0.1/a", ["id=1; Domain=127.0.0.1。"])
           ) == []
  end

  test "a trailing unicode full stop is removed after idna" do
    jar = store_cookies([], "http://www.example.com/a", ["id=1; Domain=example.com。"])

    assert [%{domain: "example.com。", host_only?: false}] = cookie_entries(jar)
    assert cookie_header(jar, "http://shop.example.com/a") == "id=1"
    assert cookie_header(jar, "http://example.org/a") == nil

    assert cookie_entries(
             store_cookies(jar, "http://www.example.com/a", [
               "id=1; Domain=example.com; Max-Age=0"
             ])
           ) == []

    assert cookie_entries(store_cookies([], "http://a.com/a", ["id=1; Domain=com．"])) == []
  end

  test "an empty label cannot hide a public suffix" do
    assert cookie_entries(
             store_cookies([], "http://shop.brand.co..uk/a", ["id=1; Domain=co..uk"])
           ) == []

    assert cookie_entries(store_cookies([], "http://a..com/a", ["id=1; Domain=。com"])) == []

    jar = store_cookies([], "http://www.example.com/a", ["id=1; Domain=。example.com"])
    assert [%{domain: "。example.com", host_only?: false}] = cookie_entries(jar)
    assert cookie_header(jar, "http://shop.example.com/a") == "id=1"
    assert cookie_header(jar, "http://example.org/a") == nil

    host_only = store_cookies([], "http://example..com/a", ["id=1"])
    assert cookie_header(host_only, "http://example..com/b") == "id=1"
    assert cookie_header(host_only, "http://example.com/b") == nil
  end

  test "the jar value replaces the same cookie name from the user header" do
    assert pairs(Cookies.merge_header("session=old; extra=1", "session=new")) == %{
             "session" => "new",
             "extra" => "1"
           }

    assert Cookies.merge_header("session=old", nil) == "session=old"
    assert Cookies.merge_header(nil, nil) == nil
  end

  test "a host-prefix cookie stays on the exact host that set it" do
    nested = "https://www.example.com/account/x"

    assert cookie_entries(
             store_cookies([], nested, ["__Host-session=1; Domain=example.com; Path=/; Secure"])
           ) == []

    assert cookie_entries(store_cookies([], nested, ["__Host-session=1; Path=/admin; Secure"])) ==
             []

    assert cookie_entries(store_cookies([], nested, ["__Host-session=1; Secure"])) == []

    assert cookie_entries(
             store_cookies([], "http://www.example.com/", ["__Host-session=1; Path=/; Secure"])
           ) == []

    explicit =
      store_cookies([], nested, ["__Host-session=1; Path=/; Secure"])

    assert [%{host_only?: true, secure?: true, path: "/", domain: "www.example.com"}] =
             cookie_entries(explicit)

    assert cookie_header(explicit, "https://www.example.com/admin/y") == "__Host-session=1"
    assert cookie_header(explicit, "https://example.com/") == nil
    assert cookie_header(explicit, "https://shop.example.com/") == nil
    assert cookie_header(explicit, "http://www.example.com/") == nil

    rooted = store_cookies([], "https://example.com/", ["__Host-id=1; Secure"])
    assert [%{host_only?: true, path: "/", domain: "example.com"}] = cookie_entries(rooted)
    assert cookie_header(rooted, "https://example.com/account") == "__Host-id=1"
    assert cookie_header(rooted, "https://www.example.com/") == nil
  end

  test "a secure-prefix cookie is stored only with the secure flag and sent only over https" do
    assert cookie_entries(store_cookies([], "https://example.com/", ["__Secure-id=1"])) == []

    assert cookie_entries(store_cookies([], "http://example.com/", ["__Secure-ok=1; Secure"])) ==
             []

    jar =
      store_cookies([], "https://www.example.com/account", [
        "__Secure-ok=1; Domain=example.com; Path=/; Secure"
      ])

    assert [%{name: "__Secure-ok", secure?: true, host_only?: false}] = cookie_entries(jar)
    assert cookie_header(jar, "https://shop.example.com/account") == "__Secure-ok=1"
    assert cookie_header(jar, "http://shop.example.com/account") == nil
    assert cookie_header(jar, "http://www.example.com/") == nil
  end

  test "an http response cannot plant or replace a secure cookie" do
    jar = store_cookies([], "https://example.com/", ["id=good; Secure; Path=/"])
    assert cookie_header(jar, "https://example.com/account") == "id=good"
    assert cookie_header(jar, "http://example.com/account") == nil

    assert cookie_entries(
             store_cookies([], "http://example.com/", ["id=planted; Secure; Path=/"])
           ) == []

    replaced = store_cookies(jar, "http://example.com/", ["id=evil; Path=/"])
    assert [%{name: "id", value: "good", secure?: true}] = cookie_entries(replaced)

    domain_shaped =
      store_cookies(replaced, "http://example.com/", ["id=evil; Domain=example.com; Path=/"])

    assert [%{name: "id", value: "good", host_only?: true}] = cookie_entries(domain_shaped)

    deleted = store_cookies(domain_shaped, "http://example.com/", ["id=good; Max-Age=0; Path=/"])
    assert cookie_header(deleted, "https://example.com/") == "id=good"

    kept =
      store_cookies(deleted, "http://example.com/admin", ["side=1; Path=/admin"])

    assert pairs(cookie_header(kept, "http://example.com/admin")) == %{"side" => "1"}
    assert cookie_header(kept, "https://example.com/") == "id=good"

    updated = store_cookies(kept, "https://example.com/", ["id=better; Secure; Path=/"])
    assert cookie_header(updated, "https://example.com/") == "id=better"
    assert pairs(cookie_header(updated, "http://example.com/admin")) == %{"side" => "1"}
  end

  test "a lowercase host or secure prefix is an ordinary cookie" do
    jar =
      store_cookies([], "https://www.example.com/", [
        "__host-id=1; Domain=example.com; Path=/; Secure"
      ])

    assert [%{name: "__host-id", host_only?: false, secure?: true}] = cookie_entries(jar)
    assert cookie_header(jar, "https://shop.example.com/") == "__host-id=1"
    assert cookie_header(jar, "http://shop.example.com/") == nil

    plain = store_cookies([], "https://example.com/", ["__secure-id=1; Path=/"])
    assert [%{name: "__secure-id", secure?: false, host_only?: true}] = cookie_entries(plain)
    assert cookie_header(plain, "http://example.com/account") == "__secure-id=1"
    assert cookie_header(plain, "http://www.example.com/") == nil
  end

  test "the registrable domain is the public suffix plus one label" do
    assert PublicSuffix.registrable_domain("example.com") == "example.com"
    assert PublicSuffix.registrable_domain("www.example.com") == "example.com"
    assert PublicSuffix.registrable_domain("WWW.Example.CO.UK.") == "example.co.uk"
    assert PublicSuffix.registrable_domain("foo.a.github.io") == "a.github.io"
    assert PublicSuffix.registrable_domain("b.github.io") == "b.github.io"
    assert PublicSuffix.registrable_domain("github.io") == "github.io"
    assert PublicSuffix.registrable_domain("www.ck") == "www.ck"
    assert PublicSuffix.registrable_domain("other.ck") == "other.ck"
    assert PublicSuffix.registrable_domain("shop.bar.foo.ck") == "bar.foo.ck"
    assert PublicSuffix.registrable_domain("127.0.0.1") == "127.0.0.1"
    assert PublicSuffix.registrable_domain("2001:db8::1") == "2001:db8::1"
    assert PublicSuffix.registrable_domain("") == ""
    assert PublicSuffix.registrable_domain(nil) == ""
    assert PublicSuffix.registrable_domain("foo..com") == ""
  end

  test "no samesite or an unknown samesite is lax and is withheld from a cross-site subresource" do
    jar =
      store_cookies([], "https://cdn.test/app.js", [
        "plain=1; Path=/",
        "odd=1; Path=/; SameSite=Invalid"
      ])

    cross = %{site: "http://example.com/start", navigation: false}
    assert cookie_header(jar, "https://cdn.test/next.js", cross) == nil

    same = %{site: "https://www.cdn.test/page", navigation: false}
    assert cookie_header(jar, "https://cdn.test/next.js", same) == "plain=1; odd=1"

    opened = %{site: "http://example.com/start", navigation: true}
    assert cookie_header(jar, "https://cdn.test/next.js", opened) == "plain=1; odd=1"
  end

  test "samesite none is stored only with secure on https and is sent across sites" do
    jar =
      store_cookies([], "https://cdn.test/app.js", ["cdn=1; Path=/; Secure; SameSite=NONE"])

    cross = %{site: "http://example.com/start", navigation: false}
    assert cookie_header(jar, "https://cdn.test/next.js", cross) == "cdn=1"
    assert cookie_header(jar, "http://cdn.test/next.js", cross) == nil

    assert cookie_entries(
             store_cookies([], "https://cdn.test/app.js", ["cdn=1; Path=/; SameSite=None"])
           ) == []

    assert cookie_entries(
             store_cookies([], "http://cdn.test/app.js", ["cdn=1; Path=/; Secure; SameSite=None"])
           ) == []
  end

  test "strict stays on the same site and lax can cross on a document navigation" do
    jar =
      store_cookies([], "https://other.test/", [
        "strict=1; SameSite=Strict; Path=/",
        "lax=1; Path=/"
      ])

    navigation = %{site: "https://example.com/start", navigation: true}
    assert cookie_header(jar, "https://other.test/land", navigation) == "lax=1"

    script = %{site: "https://example.com/start", navigation: false}
    assert cookie_header(jar, "https://other.test/app.js", script) == nil

    same = %{site: "https://www.other.test/page", navigation: false}
    assert cookie_header(jar, "https://other.test/app.js", same) == "strict=1; lax=1"
  end

  test "a partitioned cookie belongs to the page site and does not replace an unpartitioned cookie" do
    page = %{site: "https://example.com/start", navigation: false}
    other = %{site: "https://other.test/page", navigation: false}
    url = "https://cdn.test/app.js"

    jar =
      store_cookies(nil, url, ["part=1; Path=/; Secure; SameSite=None; Partitioned"], page)

    jar = store_cookies(jar, url, ["part=2; Path=/; Secure; SameSite=None"], page)

    jar =
      store_cookies(jar, url, ["part=3; Path=/; Secure; SameSite=None; Partitioned"], page)

    assert cookie_header(jar, "https://cdn.test/next.js", page) == "part=3; part=2"

    assert cookie_header(jar, "https://cdn.test/next.js", %{
             site: "http://www.example.com:8443/side",
             navigation: false
           }) == "part=3; part=2"

    assert cookie_header(jar, "https://cdn.test/next.js", other) == "part=2"
    assert cookie_header(jar, "https://www.example.com/next.js", page) == nil

    plain = store_cookies([], url, ["cdn=1; Path=/; Secure; SameSite=None"], page)
    assert cookie_header(plain, "https://cdn.test/next.js", other) == "cdn=1"
  end

  test "matching cookies are sent longest path first and an update keeps its place" do
    url = "https://example.com/account/x"

    jar =
      store_cookies([], url, [
        "id=1; Path=/",
        "id=2; Path=/account",
        "session=old; Path=/",
        "theme=1; Path=/"
      ])

    assert cookie_header(jar, url) == "id=2; id=1; session=old; theme=1"

    updated = store_cookies(jar, url, ["session=new; Path=/"])
    assert cookie_header(updated, url) == "id=2; id=1; session=new; theme=1"
  end

  test "lax cookies use the registrable domain and ignore scheme and port" do
    jar =
      store_cookies([], "http://example.com/start", [
        "shared=1; Domain=example.com; Path=/",
        "local=1; Path=/"
      ])

    page = %{site: "http://example.com/start", navigation: false}
    assert cookie_header(jar, "https://cdn.example.com/app.js", page) == "shared=1"
    assert cookie_header(jar, "https://cdn.test/app.js", page) == nil
    assert cookie_header(jar, "https://example.com/secure.js", page) == "shared=1; local=1"
    assert cookie_header(jar, "http://example.com:8443/port.js", page) == "shared=1; local=1"

    linked = %{site: "http://example.com/start", navigation: true}
    assert cookie_header(jar, "https://www.example.com/page", linked) == "shared=1"

    pages = store_cookies([], "https://a.github.io/", ["id=1; Domain=a.github.io; Path=/"])

    assert cookie_header(pages, "https://a.github.io/next.js", %{
             site: "https://b.github.io/home",
             navigation: false
           }) == nil

    assert cookie_header(pages, "https://foo.a.github.io/next.js", %{
             site: "https://a.github.io/home",
             navigation: false
           }) == "id=1"

    assert cookie_header(pages, "https://b.github.io/", %{
             site: "https://a.github.io/",
             navigation: true
           }) == nil

    suffix = store_cookies([], "https://other.ck/", ["id=1; Path=/"])

    assert cookie_header(suffix, "https://other.ck/a", %{
             site: "https://www.ck/",
             navigation: false
           }) == nil

    assert cookie_header(suffix, "https://other.ck/a", %{
             site: "https://other.ck:8443/",
             navigation: false
           }) == "id=1"

    nested =
      store_cookies([], "https://bar.foo.ck/", ["id=1; Domain=bar.foo.ck; Path=/"])

    assert cookie_header(nested, "https://shop.bar.foo.ck/a", %{
             site: "https://bar.foo.ck/",
             navigation: false
           }) == "id=1"

    assert cookie_header(nested, "https://shop.bar.foo.ck/a", %{
             site: "https://other.foo.ck/",
             navigation: false
           }) == nil
  end

  test "request credentials narrow cookies to the document origin or site" do
    jar =
      store_cookies([], "https://www.example.com/start", [
        "session=1; Domain=example.com; Path=/; SameSite=Lax",
        "open=1; Domain=example.com; Path=/; Secure; SameSite=None"
      ])

    page = "https://www.example.com/start"
    origin = %{site: page, navigation: false, credentials: :same_origin}

    assert cookie_header(jar, "https://www.example.com/app.js", origin) == "session=1; open=1"

    assert cookie_header(jar, "https://www.example.com:443/app.js", origin) ==
             "session=1; open=1"

    assert cookie_header(jar, "https://WWW.example.com/app.js", origin) == "session=1; open=1"
    assert cookie_header(jar, "https://cdn.example.com/app.js", origin) == nil
    assert cookie_header(jar, "https://www.example.com:8443/app.js", origin) == nil
    assert cookie_header(jar, "http://www.example.com/app.js", origin) == nil
    assert cookie_header(jar, "https://other.test/app.js", origin) == nil

    site = %{site: page, navigation: false, credentials: :same_site}
    assert cookie_header(jar, "https://cdn.example.com/app.js", site) == "session=1; open=1"
    assert cookie_header(jar, "https://other.test/app.js", site) == nil
    assert cookie_header(jar, "http://cdn.example.com/app.js", site) == "session=1"

    assert cookie_header(jar, "https://other.test/app.js", %{site: page, navigation: true}) ==
             nil

    assert cookie_header(jar, "https://other.test/app.js", %{site: page, navigation: false}) ==
             nil

    forced = %{site: page, navigation: true, credentials: :same_site}
    assert cookie_header(jar, "https://other.test/app.js", forced) == nil
    assert cookie_header(jar, "https://cdn.example.com/app.js", forced) == "session=1; open=1"

    foreign =
      store_cookies([], "https://other.test/", [
        "session=1; Path=/; SameSite=Lax",
        "open=1; Path=/; Secure; SameSite=None"
      ])

    opened = %{site: page, navigation: true}
    assert cookie_header(foreign, "https://other.test/app.js", opened) == "session=1; open=1"
    closed = %{site: page, navigation: false}
    assert cookie_header(foreign, "https://other.test/app.js", closed) == "open=1"
    assert cookie_header(foreign, "https://other.test/app.js", origin) == nil
    assert cookie_header(foreign, "https://other.test/app.js", site) == nil
    assert cookie_header(foreign, "https://other.test/app.js", forced) == nil

    omit = %{site: page, navigation: false, credentials: :omit}
    assert cookie_header(jar, "https://www.example.com/app.js", omit) == nil
    assert cookie_header(jar, "https://cdn.example.com/app.js", omit) == nil
    refute Cookies.caller_cookie?("https://www.example.com/app.js", omit)
    refute Cookies.caller_cookie?("https://cdn.example.com/app.js", omit)

    assert cookie_header(jar, "https://cdn.example.com/app.js", %{site: page, navigation: false}) ==
             "session=1; open=1"

    assert Cookies.caller_cookie?("https://www.example.com/app.js", origin)
    refute Cookies.caller_cookie?("https://www.example.com:8443/app.js", origin)
    refute Cookies.caller_cookie?("http://www.example.com/app.js", origin)
    assert Cookies.caller_cookie?("https://cdn.example.com/app.js", site)
    refute Cookies.caller_cookie?("https://other.test/app.js", site)
    assert Cookies.caller_cookie?("https://other.test/next", %{site: page, navigation: true})
    assert Crawler.Site.same_origin?("https://WWW.example.com/a", "https://www.example.com:443/b")
    assert Crawler.Site.same_origin?("http://www.example.com/a", "http://www.example.com:80/b")
    refute Crawler.Site.same_origin?("https://www.example.com/a", "http://www.example.com/a")

    refute Crawler.Site.same_origin?(
             "https://www.example.com/a",
             "https://www.example.com:8443/a"
           )

    assert Cookies.request_navigation?(%{html_tag: "a", reference_tag: "a"})
    refute Cookies.request_navigation?(%{html_tag: "a", reference_tag: "a", page_open: false})
  end

  test "set-cookie accepts a name with any visible character" do
    url = "https://example.com/"

    for name <- [
          "cart[0]",
          "a b",
          "a:b",
          "a/b",
          "a(b)",
          ~s(a"b),
          "a@b",
          "a,b",
          "{a}?<b>\\"
        ] do
      assert cookie_header(store_cookies([], url, ["#{name}=1"]), url) == "#{name}=1"
    end
  end

  test "a cookie with bytes that HTTP/1 cannot carry replaces others but is not sent" do
    url = "https://example.com/"

    for value <- ["Zürich", <<0x80>>, <<"a", 0xFF, "b">>] do
      jar = store_cookies([], url, ["city=Rome", "id=1", "city=#{value}"])
      assert cookie_header(jar, url) == "id=1"
      jar = store_cookies(jar, url, ["city=Bern"])
      assert cookie_header(jar, url) == "city=Bern; id=1"
      jar = store_cookies(jar, url, ["city=#{value}; Max-Age=0"])
      assert cookie_header(jar, url) == "id=1"
      assert cookie_header(store_cookies([], url, ["city=#{value}"]), url) == nil
    end
  end

  test "set-cookie rejects control bytes and a name that a request cannot carry" do
    url = "https://example.com/"

    invalid_headers = [
      "id\r\n=1",
      "\nid=1",
      "id\x00=1",
      "id\x1f=1",
      "id\x7f=1",
      "id\t=1",
      "=1",
      "café=1",
      <<0xFF, "=1">>,
      "id=1\r\nX-Injected: 1",
      "id=1\n",
      "id=1\r",
      "id=1\x00x",
      "id=1\t2",
      "id=1\x1f",
      "id=1\x7f"
    ]

    for header <- invalid_headers do
      assert cookie_entries(store_cookies([], url, [header])) == [],
             "expected header #{inspect(header)} to be rejected"
    end

    valid =
      store_cookies([], url, [
        " a!#$%&'*+-.^_`|~09AZaz = val ue ; Path=/",
        "empty=; Path=/"
      ])

    assert cookie_header(valid, url) == "a!#$%&'*+-.^_`|~09AZaz=val ue; empty="
  end

  test "internal jar cache fields do not consume the max_cookie_jar_bytes quota" do
    url = "https://sub.example.com/account/settings"
    header = "session=" <> String.duplicate("x", 64) <> "; Path=/account"

    jar = store_cookies(nil, url, [header])
    [stored] = cookie_entries(jar)
    cache_fields = [:seq, :normalized_domain, :site, :pair_bytes, :path_length]
    expected_bytes = :erlang.external_size(Map.drop(stored, cache_fields))

    assert jar.bytes == expected_bytes
    assert Jar.cookie_size(stored) == expected_bytes
    assert Jar.retained_cost(jar) > jar.bytes

    {exact, exact_outcome} =
      Cookies.store_result(nil, url, [header], %{max_cookie_jar_bytes: expected_bytes})

    assert exact_outcome.status == :ok
    assert exact_outcome.evicted == 0
    assert exact.bytes == expected_bytes
    assert cookie_header(exact, url) == "session=" <> String.duplicate("x", 64)

    {evicted, evicted_outcome} =
      Cookies.store_result(nil, url, [header], %{max_cookie_jar_bytes: expected_bytes - 1})

    assert evicted_outcome.status == :limited
    assert evicted_outcome.limits == [:max_cookie_jar_bytes]
    assert evicted_outcome.evicted == 1
    assert cookie_header(evicted, url) == nil
  end

  test "partitioned cookies require secure, https, and a non-empty registrable partition key" do
    page = %{site: "https://example.com/start", navigation: false}

    assert cookie_entries(
             store_cookies([], "https://cdn.test/a", ["part=1; Path=/; Partitioned"], page)
           ) == []

    assert cookie_entries(
             store_cookies([], "http://cdn.test/a", ["part=1; Path=/; Secure; Partitioned"], page)
           ) == []

    assert cookie_entries(
             store_cookies([], "http://cdn.test/a", ["part=1; Path=/; Partitioned"], page)
           ) == []

    for bad_context <- [
          %{site: "not-a-url", navigation: false},
          %{site: "https://foo..com/start", navigation: false}
        ] do
      assert cookie_entries(
               store_cookies(
                 [],
                 "https://cdn.test/a",
                 ["part=1; Path=/; Secure; SameSite=None; Partitioned"],
                 bad_context
               )
             ) == []
    end

    assert cookie_entries(
             store_cookies([], "https://foo..com/a", ["part=1; Path=/; Secure; Partitioned"])
           ) == []

    valid =
      store_cookies(
        [],
        "https://cdn.test/a",
        ["part=1; Path=/; Secure; SameSite=None; Partitioned"],
        page
      )

    assert [%{name: "part", secure?: true, partition: "example.com"}] = cookie_entries(valid)
  end

  test "public suffix exceptions outrank the wildcard rule that they match" do
    assert PublicSuffix.registrable_domain("city.kawasaki.jp") == "city.kawasaki.jp"
    assert PublicSuffix.registrable_domain("www.city.kawasaki.jp") == "city.kawasaki.jp"
    assert PublicSuffix.registrable_domain("a.www.city.kawasaki.jp") == "city.kawasaki.jp"
    assert PublicSuffix.registrable_domain("a.www.town.kawasaki.jp") == "www.town.kawasaki.jp"
    refute PublicSuffix.public_suffix?("city.kawasaki.jp")
    assert PublicSuffix.public_suffix?("town.kawasaki.jp")
  end

  defp pairs(nil), do: %{}

  defp pairs(header) do
    Map.new(String.split(header, ";"), fn piece ->
      [name, value] = piece |> String.trim() |> String.split("=", parts: 2)
      {name, value}
    end)
  end
end

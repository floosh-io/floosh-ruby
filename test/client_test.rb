# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "socket"
require "floosh"

class StandInServer
  attr_reader :seen, :url

  def initialize(&handler)
    @handler = handler
    @seen = []
    @server = TCPServer.new("127.0.0.1", 0)
    @url = "http://127.0.0.1:#{@server.addr[1]}"
    @thread = Thread.new { loop { serve(@server.accept) } rescue IOError }
  end

  def close
    @server.close
    @thread.join
  end

  private

  def serve(sock)
    method, path = sock.gets.split(" ")
    headers = {}
    while (line = sock.gets) && line != "\r\n"
      k, v = line.split(":", 2)
      headers[k.downcase] = v.strip
    end
    n = headers["content-length"].to_i
    body = n.positive? ? JSON.parse(sock.read(n)) : nil
    @seen << { method: method, path: path, headers: headers, body: body }
    status, out, extra = @handler.call(@seen.length)
    raw = JSON.generate(out)
    head = ["HTTP/1.1 #{status} X", "Content-Type: application/json", "Content-Length: #{raw.bytesize}", "Connection: close"]
    (extra || {}).each { |k, v| head << "#{k}: #{v}" }
    sock.write(head.join("\r\n") + "\r\n\r\n" + raw)
  ensure
    sock.close
  end
end

class ClientTest < Minitest::Test
  def client(srv, **kw)
    Floosh::Client.new(api_key: "ar_live_test", base_url: srv.url, sleep: ->(_) {}, **kw)
  end

  def test_write_retries_with_the_same_key
    srv = StandInServer.new { |n| n == 1 ? [503, { code: "unavailable" }, { "Retry-After" => "0" }] : [200, { status: "done", object_id: "1" }, nil] }
    out = client(srv, profile: "prof_1").meta.campaigns.create("act_1", name: "Spring", objective: "OUTCOME_TRAFFIC")
    assert_equal "1", out["object_id"]
    assert_equal 2, srv.seen.length
    first, second = srv.seen
    assert_equal ["POST", "/v1/meta/ad-accounts/act_1/campaigns"], [first[:method], first[:path]]
    assert_equal "Bearer ar_live_test", first[:headers]["authorization"]
    assert_equal "prof_1", first[:headers]["floosh-profile"]
    assert first[:headers]["idempotency-key"].start_with?("sdk-")
    assert_equal first[:headers]["idempotency-key"], second[:headers]["idempotency-key"]
    assert_equal({ "name" => "Spring", "objective" => "OUTCOME_TRAFFIC" }, first[:body])
  ensure
    srv&.close
  end

  def test_unkeyed_write_is_not_retried
    srv = StandInServer.new { [503, { code: "unavailable", detail: "busy", fix: "Try again later." }, { "Retry-After" => "0" }] }
    err = assert_raises(Floosh::FlooshError) do
      client(srv).webhooks.create(url: "https://example.com/hook", events: ["job.done"])
    end
    assert_equal [503, "Try again later."], [err.status, err.fix]
    assert_equal 1, srv.seen.length
  ensure
    srv&.close
  end

  def test_errors_and_429
    srv = StandInServer.new do |n|
      if n == 1
        [429, { code: "rate_limited" }, { "Retry-After" => "0" }]
      else
        [404, { code: "not_found", detail: "No change x.", fix: "List changes with GET /v1/changes." }, nil]
      end
    end
    err = assert_raises(Floosh::FlooshError) { client(srv).changes.get("x") }
    assert_equal "not_found", err.code
    assert_equal "No change x.", err.message
    assert_equal 2, srv.seen.length
    assert_equal "/v1/changes/x", srv.seen[0][:path]
    refute srv.seen[0][:headers].key?("idempotency-key")
  ensure
    srv&.close
  end

  def test_keyword_named_field
    srv = StandInServer.new { [200, { data: [], next_cursor: nil }, nil] }
    c = client(srv)
    c.profiles.list(external_id: "cust 1")
    c.webhooks.archive("wh_1")
    assert_equal "/v1/profiles?external_id=cust+1", srv.seen[0][:path]
    assert_equal "/v1/webhooks/wh_1/archive", srv.seen[1][:path]
    c.connections.disconnect("meta:100")
    assert_equal "/v1/connections/meta%3A100/disconnect", srv.seen[2][:path]
    c.connect_links.list(profile: "prf_1", status: "open")
    assert_equal "/v1/connect-links?profile=prf_1&status=open", srv.seen[3][:path]
    c.connect_links.cancel("cl_1")
    assert_equal "POST", srv.seen[4][:method]
    assert_equal "/v1/connect-links/cl_1/cancel", srv.seen[4][:path]
    c.profiles.update("prf_1", name: "Acme EU")
    assert_equal ["PATCH", "/v1/profiles/prf_1", { "name" => "Acme EU" }], [srv.seen[5][:method], srv.seen[5][:path], srv.seen[5][:body]]
  ensure
    srv&.close
  end

  def test_dry_run_wait_and_queries
    srv = StandInServer.new { [200, { data: [] }, nil] }
    c = client(srv)
    c.meta.ad_sets.update("23", dry_run: true, wait: 30, name: "B", daily_budget: nil)
    assert_equal ["PATCH", "/v1/meta/ad-sets/23?dry_run=true&wait=30", { "name" => "B" }], [srv.seen[0][:method], srv.seen[0][:path], srv.seen[0][:body]]
    c.insights.get(level: "campaign", since: "2026-12-01", until: "2026-12-07", ad_account_id: "act_1")
    assert_equal "/v1/insights?level=campaign&since=2026-12-01&until=2026-12-07&ad_account_id=act_1", srv.seen[1][:path]
    c.meta.raw("act_1/campaigns", { fields: "id,name" })
    assert_equal "/v1/meta/raw/act_1/campaigns?fields=id%2Cname", srv.seen[2][:path]
    c.tiktok.raw_post("campaign/update/", { advertiser_id: "7" }, idempotency_key: "k1")
    assert_equal ["POST", "/v1/tiktok/raw/campaign/update/", "k1"], [srv.seen[3][:method], srv.seen[3][:path], srv.seen[3][:headers]["idempotency-key"]]
    c.profiles.list(archived: false)
    assert_equal "/v1/profiles?archived=false", srv.seen[4][:path]
  ensure
    srv&.close
  end

  def test_network_error_on_read_is_retried_then_raised
    port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
    slept = []
    c = Floosh::Client.new(api_key: "ar_live_test", base_url: "http://127.0.0.1:#{port}", sleep: ->(s) { slept << s })
    assert_raises(Errno::ECONNREFUSED) { c.jobs.get("job_1") }
    assert_equal [0.5, 1.0], slept
  end

  def test_missing_key
    old = ENV.delete("FLOOSH_KEY")
    assert_raises(ArgumentError) { Floosh::Client.new }
  ensure
    ENV["FLOOSH_KEY"] = old if old
  end
end

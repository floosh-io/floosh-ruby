# frozen_string_literal: true

require "json"
require "net/http"
require "securerandom"
require "uri"
require_relative "floosh/version"

module Floosh
  DEFAULT_BASE_URL = "https://floosh.io"
  RETRY_STATUSES = [429, 503].freeze
  NETWORK_ERRORS = [
    Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, Timeout::Error,
    Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EHOSTUNREACH,
    Errno::ENETUNREACH, Errno::EPIPE, Errno::ETIMEDOUT, EOFError, IOError, SocketError
  ].freeze

  # Raised for every answer outside 2xx: status, code, detail (the message), fix, problem and retry_after.
  class FlooshError < StandardError
    attr_reader :status, :code, :detail, :fix, :problem, :retry_after

    def initialize(status, problem, retry_after = nil)
      @status = status
      @code = problem["code"] || "http_#{status}"
      @detail = problem["detail"] || problem["title"] || "HTTP #{status}"
      @fix = problem["fix"] || ""
      @problem = problem
      @retry_after = retry_after
      super(@detail)
    end
  end

  def self.new(**opts)
    Client.new(**opts)
  end

  def self.escape(id)
    id.to_s.b.gsub(/[^A-Za-z0-9_.\-~]/) { |c| format("%%%02X", c.ord) }
  end

  def self.with_query(path, query)
    q = (query || {}).reject { |_, v| v.nil? }.map { |k, v| [k.to_s, v.to_s] }
    q.empty? ? path : "#{path}?#{URI.encode_www_form(q)}"
  end

  def self.idempotency_key(given)
    given || "sdk-#{SecureRandom.uuid}"
  end

  class Group
    def initialize(client)
      @client = client
    end

    private

    def q(id)
      Floosh.escape(id)
    end

    def raw_get(base, path, query)
      segs = path.to_s.sub(%r{\A/+}, "").split("/", -1).map { |s| Floosh.escape(s) }.join("/")
      @client.request("GET", Floosh.with_query(base + segs, query))
    end

    def raw_write(base, path, body, query, idempotency_key)
      segs = path.to_s.sub(%r{\A/+}, "").split("/", -1).map { |s| Floosh.escape(s) }.join("/")
      headers = { "Idempotency-Key" => Floosh.idempotency_key(idempotency_key) }
      @client.request("POST", Floosh.with_query(base + segs, query), body || {}, headers: headers, retry_safe: true)
    end
  end

  class Resource < Group
    private

    def get_path(path, query = nil)
      @client.request("GET", Floosh.with_query(path, query))
    end

    def write(method, path, body, dry_run, wait, idempotency_key)
      headers = { "Idempotency-Key" => Floosh.idempotency_key(idempotency_key) }
      path = Floosh.with_query(path, { "dry_run" => dry_run ? true : nil, "wait" => wait })
      clean = (body || {}).reject { |_, v| v.nil? }
      @client.request(method, path, clean, headers: headers, retry_safe: true)
    end

    def meta_account(ad_account_id)
      "/v1/meta/ad-accounts/#{q(ad_account_id)}"
    end
  end

  class Meta < Group
    attr_reader :campaigns, :ad_sets, :ads, :pages, :pixels, :targeting

    def initialize(client)
      super
      @campaigns = MetaObjects.new(client, "/campaigns", "/v1/meta/campaigns/")
      @ad_sets = MetaObjects.new(client, "/ad-sets", "/v1/meta/ad-sets/")
      @ads = MetaAds.new(client, "/ads", "/v1/meta/ads/")
      @pages = MetaLookup.new(client, "/pages")
      @pixels = MetaLookup.new(client, "/pixels")
      @targeting = MetaTargeting.new(client)
    end

    # Pass-through read: GET /v1/meta/raw/{path}, such as raw("act_123/campaigns", { fields: "id,name" }). Needs the raw scope.
    def raw(path, query = nil)
      raw_get("/v1/meta/raw/", path, query)
    end

    # Pass-through write: POST /v1/meta/raw/{path} with body as JSON. Raw is the platform as it is: the write guard doesn't check these calls. Needs the raw scope.
    def raw_post(path, body = nil, query = nil, idempotency_key: nil)
      raw_write("/v1/meta/raw/", path, body, query, idempotency_key)
    end
  end

  class TikTok < Group
    attr_reader :campaigns, :ad_groups, :ads, :identities, :pixels, :instant_forms, :targeting

    def initialize(client)
      super
      @campaigns = TikTokObjects.new(client, "/campaigns", "/v1/tiktok/campaigns/")
      @ad_groups = TikTokObjects.new(client, "/ad-groups", "/v1/tiktok/ad-groups/")
      @ads = TikTokAds.new(client, "/ads", "/v1/tiktok/ads/")
      @identities = TikTokLookup.new(client, "/identities")
      @pixels = TikTokLookup.new(client, "/pixels")
      @instant_forms = TikTokLookup.new(client, "/instant-forms")
      @targeting = TikTokTargeting.new(client)
    end

    # Pass-through read: GET /v1/tiktok/raw/{path}, such as raw("campaign/get/", { advertiser_id: "123" }). Needs the raw scope.
    def raw(path, query = nil)
      raw_get("/v1/tiktok/raw/", path, query)
    end

    # Pass-through write: POST /v1/tiktok/raw/{path} with body as JSON. Raw is the platform as it is: the write guard doesn't check these calls. Needs the raw scope.
    def raw_post(path, body = nil, query = nil, idempotency_key: nil)
      raw_write("/v1/tiktok/raw/", path, body, query, idempotency_key)
    end
  end

  class Profiles < Group
    def list(external_id: nil, archived: nil)
      @client.request("GET", Floosh.with_query("/v1/profiles", { "external_id" => external_id, "archived" => archived }))
    end

    def create(name:, external_id: nil)
      @client.request("POST", "/v1/profiles", { "name" => name, "external_id" => external_id }.compact)
    end

    def get(id)
      @client.request("GET", "/v1/profiles/#{q(id)}")
    end

    def update(id, name: nil, status: nil, ad_accounts: nil)
      body = { "name" => name, "status" => status, "ad_accounts" => ad_accounts }.compact
      @client.request("PATCH", "/v1/profiles/#{q(id)}", body)
    end
  end

  class ConnectLinks < Group
    def list(profile: nil, status: nil)
      @client.request("GET", Floosh.with_query("/v1/connect-links", { "profile" => profile, "status" => status }))
    end

    def create(platform:, return_url:, profile: nil)
      body = { "platform" => platform, "return_url" => return_url, "profile" => profile }.compact
      @client.request("POST", "/v1/connect-links", body)
    end

    def cancel(id)
      @client.request("POST", "/v1/connect-links/#{q(id)}/cancel", {})
    end
  end

  class Connections < Group
    def list(**query)
      @client.request("GET", Floosh.with_query("/v1/connections", query))
    end

    def disconnect(id)
      @client.request("POST", "/v1/connections/#{q(id)}/disconnect", {})
    end
  end

  class AdAccounts < Resource
    def list(**query)
      get_path("/v1/ad-accounts", query)
    end

    def get(platform, id)
      get_path("/v1/ad-accounts/#{q(platform)}/#{q(id)}")
    end

    def update(platform, id, mirror: nil, spend_cap: nil, daily_spend_cap: nil, ask_me_above: nil,
               approval_limit_per_day: nil, approval_limit_pct: nil, dry_run: false, wait: nil, idempotency_key: nil)
      body = { "mirror" => mirror, "spend_cap" => spend_cap, "daily_spend_cap" => daily_spend_cap, "ask_me_above" => ask_me_above,
               "approval_limit_per_day" => approval_limit_per_day, "approval_limit_pct" => approval_limit_pct }
      write("PATCH", "/v1/ad-accounts/#{q(platform)}/#{q(id)}", body, dry_run, wait, idempotency_key)
    end
  end

  class Workspace < Resource
    def get
      get_path("/v1/workspace")
    end

    def update(spend_cap: nil, daily_spend_cap_major: nil, ask_me_above: nil, approval_limit_per_day_major: nil,
               approval_limit_pct: nil, dry_run: false, idempotency_key: nil)
      body = { "spend_cap" => spend_cap, "daily_spend_cap_major" => daily_spend_cap_major, "ask_me_above" => ask_me_above,
               "approval_limit_per_day_major" => approval_limit_per_day_major, "approval_limit_pct" => approval_limit_pct }
      write("PATCH", "/v1/workspace", body, dry_run, nil, idempotency_key)
    end
  end

  class Insights < Resource
    def get(level:, since:, until:, **query)
      get_path("/v1/insights", { level: level, since: since, until: binding.local_variable_get(:until), **query })
    end
  end

  class Changes < Resource
    def list(**query)
      get_path("/v1/changes", query)
    end

    def get(id)
      get_path("/v1/changes/#{q(id)}")
    end

    def undo(id, wait: nil, idempotency_key: nil)
      write("POST", "/v1/changes/#{q(id)}/undo", {}, false, wait, idempotency_key)
    end
  end

  class Jobs < Resource
    def get(id)
      get_path("/v1/jobs/#{q(id)}")
    end
  end

  class Assets < Resource
    def create(url:, name: nil, push_to: nil, idempotency_key: nil)
      write("POST", "/v1/assets", { "url" => url, "name" => name, "push_to" => push_to }, false, nil, idempotency_key)
    end

    def get(id)
      get_path("/v1/assets/#{q(id)}")
    end

    def create_upload(name:, content_type:, size: nil, push_to: nil, idempotency_key: nil)
      body = { "name" => name, "content_type" => content_type, "size" => size, "push_to" => push_to }
      write("POST", "/v1/assets/uploads", body, false, nil, idempotency_key)
    end

    def complete(id, idempotency_key: nil)
      write("POST", "/v1/assets/#{q(id)}/complete", {}, false, nil, idempotency_key)
    end
  end

  class AssetSources < Resource
    def list(**query)
      get_path("/v1/asset-sources", query)
    end

    def files(id, **query)
      get_path("/v1/asset-sources/#{q(id)}/files", query)
    end
  end

  class Presets < Resource
    def list(platform:, ad_account_id:, **query)
      get_path("/v1/presets", { platform: platform, ad_account_id: ad_account_id, **query })
    end

    def create(platform:, ad_account_id:, name:, values: nil, from_ad: nil, idempotency_key: nil)
      body = { "platform" => platform, "ad_account_id" => ad_account_id, "name" => name, "values" => values, "from_ad" => from_ad }
      write("POST", "/v1/presets", body, false, nil, idempotency_key)
    end

    def get(id)
      get_path("/v1/presets/#{q(id)}")
    end

    def update(id, name: nil, values: nil, clear: nil, status: nil, idempotency_key: nil)
      body = { "name" => name, "values" => values, "clear" => clear, "status" => status }
      write("PATCH", "/v1/presets/#{q(id)}", body, false, nil, idempotency_key)
    end

    def copy(id, ad_account_ids:, idempotency_key: nil)
      write("POST", "/v1/presets/#{q(id)}/copy", { "ad_account_ids" => ad_account_ids }, false, nil, idempotency_key)
    end
  end

  class Locks < Resource
    def list(platform:, ad_account_id:, **query)
      get_path("/v1/locks", { platform: platform, ad_account_id: ad_account_id, **query })
    end

    def create(platform:, ad_account_id:, field:, value:, idempotency_key: nil)
      body = { "platform" => platform, "ad_account_id" => ad_account_id, "field" => field, "value" => value }
      write("POST", "/v1/locks", body, false, nil, idempotency_key)
    end

    def update(id, value: nil, status: nil, idempotency_key: nil)
      write("PATCH", "/v1/locks/#{q(id)}", { "value" => value, "status" => status }, false, nil, idempotency_key)
    end
  end

  class TikTokLookup < Resource
    def initialize(client, suffix, base = "")
      super(client)
      @suffix = suffix
      @base = base
    end

    def list(ad_account_id, **query)
      get_path("/v1/tiktok/ad-accounts/#{q(ad_account_id)}#{@suffix}", query)
    end
  end

  # TikTok campaigns, ad groups or ads: list and create under the advertiser, get and update by id. Money in minor units; everything created starts paused.
  class TikTokObjects < TikTokLookup
    def create(ad_account_id, dry_run: false, wait: nil, idempotency_key: nil, **body)
      write("POST", "/v1/tiktok/ad-accounts/#{q(ad_account_id)}#{@suffix}", body, dry_run, wait, idempotency_key)
    end

    def get(id, **query)
      get_path(@base + q(id), query)
    end

    # Changes name, status (paused or active), budget or bid_price (minor units), auto_enhancements (ads).
    def update(id, dry_run: false, wait: nil, idempotency_key: nil, **body)
      write("PATCH", @base + q(id), body, dry_run, wait, idempotency_key)
    end
  end

  class TikTokAds < TikTokObjects
    # Up to 500 ads in the background, answered with a job.
    def batch(ad_account_id, idempotency_key: nil, **body)
      write("POST", "/v1/tiktok/ad-accounts/#{q(ad_account_id)}/ads/batch", body, false, nil, idempotency_key)
    end
  end

  class TikTokTargeting < Resource
    def search(ad_account_id:, type:, q:, **query)
      get_path("/v1/tiktok/targeting", { ad_account_id: ad_account_id, type: type, q: q, **query })
    end
  end

  # Meta campaigns, ad sets or ads: list and create under an ad account (act_...), read and change by id. Money in minor units; everything created starts paused.
  class MetaObjects < Resource
    def initialize(client, suffix, base)
      super(client)
      @suffix = suffix
      @base = base
    end

    def list(ad_account_id, **query)
      get_path(meta_account(ad_account_id) + @suffix, query)
    end

    def create(ad_account_id, dry_run: false, wait: nil, idempotency_key: nil, **body)
      write("POST", meta_account(ad_account_id) + @suffix, body, dry_run, wait, idempotency_key)
    end

    def get(id, **query)
      get_path(@base + q(id), query)
    end

    # Only the fields given change; status: "archived" archives.
    def update(id, dry_run: false, wait: nil, idempotency_key: nil, **body)
      write("PATCH", @base + q(id), body, dry_run, wait, idempotency_key)
    end

    # A paused copy.
    def duplicate(id, dry_run: false, wait: nil, idempotency_key: nil, **body)
      write("POST", "#{@base}#{q(id)}/duplicate", body, dry_run, wait, idempotency_key)
    end
  end

  class MetaAds < MetaObjects
    # Up to 500 ads in the background, every one paused; answers a job.
    def batch(ad_account_id, dry_run: false, idempotency_key: nil, **body)
      write("POST", "#{meta_account(ad_account_id)}/ads/batch", body, dry_run, nil, idempotency_key)
    end
  end

  class MetaLookup < Resource
    def initialize(client, suffix)
      super(client)
      @suffix = suffix
    end

    def list(ad_account_id, **query)
      get_path(meta_account(ad_account_id) + @suffix, query)
    end
  end

  class MetaTargeting < Resource
    def search(type:, **query)
      get_path("/v1/meta/targeting", { type: type, **query })
    end
  end

  class Webhooks < Group
    def list
      @client.request("GET", "/v1/webhooks")
    end

    def create(url:, events: nil)
      @client.request("POST", "/v1/webhooks", { "url" => url, "events" => events }.compact)
    end

    def archive(id)
      @client.request("POST", "/v1/webhooks/#{q(id)}/archive", {})
    end
  end

  class SupportConversations < Group
    def create(subject:, message:, allow_look: nil, ad_accounts: nil)
      body = { "subject" => subject, "message" => message, "allow_look" => allow_look, "ad_accounts" => ad_accounts }.compact
      @client.request("POST", "/v1/support-conversations", body)
    end

    def get(id)
      @client.request("GET", "/v1/support-conversations/#{q(id)}")
    end

    def add_message(id, message:, allow_look: nil, ad_accounts: nil)
      body = { "message" => message, "allow_look" => allow_look, "ad_accounts" => ad_accounts }.compact
      @client.request("POST", "/v1/support-conversations/#{q(id)}/messages", body)
    end
  end

  class Client
    attr_reader :api_key, :base_url, :profile, :timeout, :max_retries,
                :meta, :tiktok, :profiles, :connect_links, :connections, :webhooks, :support_conversations,
                :ad_accounts, :workspace, :insights, :changes, :jobs, :assets, :asset_sources, :presets, :locks

    # Reads FLOOSH_KEY and FLOOSH_BASE_URL when api_key and base_url are not given.
    def initialize(api_key: nil, base_url: nil, profile: nil, timeout: 60.0, max_retries: 2, sleep: ->(s) { Kernel.sleep(s) })
      @api_key = api_key || ENV["FLOOSH_KEY"]
      if @api_key.nil? || @api_key.empty?
        raise ArgumentError, "No API key: pass api_key or set FLOOSH_KEY. Create a key on the API keys page."
      end

      @base_url = (base_url || ENV["FLOOSH_BASE_URL"] || DEFAULT_BASE_URL).sub(%r{/+\z}, "")
      @profile = profile
      @timeout = timeout
      @max_retries = max_retries
      @sleep = sleep
      @meta = Meta.new(self)
      @tiktok = TikTok.new(self)
      @profiles = Profiles.new(self)
      @connect_links = ConnectLinks.new(self)
      @connections = Connections.new(self)
      @webhooks = Webhooks.new(self)
      @support_conversations = SupportConversations.new(self)
      @ad_accounts = AdAccounts.new(self)
      @workspace = Workspace.new(self)
      @insights = Insights.new(self)
      @changes = Changes.new(self)
      @jobs = Jobs.new(self)
      @assets = Assets.new(self)
      @asset_sources = AssetSources.new(self)
      @presets = Presets.new(self)
      @locks = Locks.new(self)
    end

    # Sends one request and returns the JSON answer as a Hash. Retries reads and keyed writes on network errors and 503, and every call on 429.
    def request(method, path, body = nil, headers: nil, retry_safe: nil)
      h = {
        "Authorization" => "Bearer #{@api_key}",
        "Accept" => "application/json",
        "User-Agent" => "floosh-ruby/#{VERSION}"
      }
      h["Floosh-Profile"] = @profile if @profile && !@profile.empty?
      h.merge!(headers || {})
      data = nil
      unless body.nil?
        h["Content-Type"] = "application/json"
        data = JSON.generate(body)
      end
      retry_safe = method == "GET" if retry_safe.nil?
      uri = URI(@base_url + path)
      attempt = 0
      loop do
        begin
          resp = send_once(uri, method, h, data)
        rescue *NETWORK_ERRORS
          raise unless retry_safe && attempt < @max_retries

          @sleep.call(backoff(attempt))
          attempt += 1
          next
        end
        code = resp.code.to_i
        return decode(resp.body) if code >= 200 && code < 300

        after = resp["Retry-After"]
        err = FlooshError.new(code, decode(resp.body), after && !after.empty? ? Float(after, exception: false) : nil)
        if RETRY_STATUSES.include?(code) && attempt < @max_retries && (code == 429 || retry_safe)
          @sleep.call(err.retry_after.nil? ? backoff(attempt) : [err.retry_after, 60.0].min)
          attempt += 1
          next
        end
        raise err
      end
    end

    private

    def send_once(uri, method, headers, data)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = @timeout
      http.read_timeout = @timeout
      http.write_timeout = @timeout
      http.max_retries = 0
      req = Net::HTTPGenericRequest.new(method, !data.nil?, true, uri.request_uri, headers)
      req.body = data unless data.nil?
      http.start { |conn| conn.request(req) }
    end

    def backoff(attempt)
      0.5 * (2**attempt)
    end

    def decode(raw)
      return {} if raw.nil? || raw.empty?

      out = begin
        JSON.parse(raw)
      rescue JSON::ParserError
        return { "detail" => raw.dup.force_encoding(Encoding::UTF_8).scrub }
      end
      out.is_a?(Hash) ? out : { "data" => out }
    end
  end
end

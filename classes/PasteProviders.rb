# frozen_string_literal: true

# Paste provider layer: dispatch table, not a hardcoded chain.
#
# Core sees one interface; provider shapes stay in adapters.
# Registry populated by declaration — casu, dpaste, ix. Each
# adapter: create(content, title:, language:, expiry_days:)
# -> Result(url, provider) or raises PasteError with a reason.
#
# Every adapter: 5s timeouts, https only, returned url
# validated against the provider's host allowlist and stripped
# of whitespace/crlf before it can reach irc. Unknown provider
# name in config fails loud (ConfigError), never silently
# falls through. Attempts are logged with provider + outcome,
# never content, never the casu token.
#
# Config: order from PASTE_PROVIDERS env, else the tcpbot
# config collection key `paste_providers`, else the default
# `dpaste,ix` — casu joins the order at promotion, when its
# create-only token is issued (CASU_PASTE_TOKEN, env only,
# never source, never config db). Title is prepended into the
# body only for providers with no title field: casu takes a
# title field; dpaste.org's documented api (content, lexer,
# expires, format, filename) and ix.io have nowhere to put
# one, so both keep the body prepend.

require 'net/http'
require 'uri'
require 'timeout'

module PasteProviders
  class PasteError < StandardError; end
  # Config errors are loud by design: a typo'd provider name
  # must never silently degrade to the next provider.
  class ConfigError < PasteError; end

  Result = Struct.new(:url, :provider, keyword_init: true) do
    # Fallback-only labeling: casu-served links stay bare
    # (the host already names it); any other provider says so.
    def labeled
      provider.to_s == 'casu' ? url : "#{url} (via #{provider})"
    end
  end

  TIMEOUT = 5 # seconds, open/read/write, every adapter
  DEFAULT_ORDER = %w[dpaste ix].freeze

  # Default http transport: form POST, https only (localhost
  # http allowed for local dev of the casu service), 5s
  # timeouts. Injectable in tests as
  # ->(uri, form, headers) { [status, body] }.
  module HttpTransport
    module_function

    def call(uri, form, headers = {})
      unless uri.scheme == 'https' ||
             (uri.scheme == 'http' &&
              %w[localhost 127.0.0.1].include?(uri.host))
        raise PasteError, "refusing non-https paste endpoint #{uri.scheme}://#{uri.host}"
      end
      req = Net::HTTP::Post.new(uri.request_uri)
      req.set_form_data(form)
      headers.each { |k, v| req[k] = v }
      res = Net::HTTP.start(uri.host, uri.port,
                            use_ssl: uri.scheme == 'https',
                            open_timeout: TIMEOUT,
                            read_timeout: TIMEOUT,
                            write_timeout: TIMEOUT) do |http|
        http.request(req)
      end
      [res.code.to_i, res.body.to_s]
    rescue PasteError
      raise
    rescue Timeout::Error, Net::OpenTimeout, Net::ReadTimeout => e
      raise PasteError, "timeout after #{TIMEOUT}s (#{e.class})"
    rescue StandardError => e
      raise PasteError, "#{e.class}: #{e.message}"
    end
  end

  # Shared adapter plumbing: post form, require 2xx, extract
  # and validate the returned url.
  class Base
    def initialize(http: HttpTransport)
      @http = http
    end

    private

    def post(uri, form, headers = {})
      status, body = @http.call(uri, form, headers)
      unless (200..299).cover?(status)
        raise PasteError, "http #{status}: #{body.to_s.strip[0, 120]}"
      end
      body
    rescue PasteError
      raise
    rescue Timeout::Error, Net::OpenTimeout, Net::ReadTimeout => e
      raise PasteError, "timeout after #{TIMEOUT}s (#{e.class})"
    rescue StandardError => e
      raise PasteError, "#{e.class}: #{e.message}"
    end

    # First whitespace-free token, quotes stripped: a crlf
    # injection in the response body can never reach irc.
    # Then scheme/host/port/userinfo checked against the
    # provider allowlist.
    def validate_url(raw, allowed_hosts)
      token = raw.to_s.strip.tr('"', '').split(/\s+/).first.to_s
      uri = begin
        URI.parse(token)
      rescue URI::InvalidURIError
        raise PasteError, "unparseable url in response"
      end
      unless uri.scheme == 'https' && allowed_hosts.include?(uri.host) &&
             uri.userinfo.nil? && (uri.port.nil? || uri.port == 443)
        raise PasteError,
              "url host not allowlisted: #{uri.scheme}://#{uri.host}"
      end
      token
    end

    def with_title(content, title)
      t = title.to_s.strip
      t.empty? ? content : "#{t}\n\n#{content}"
    end
  end

  # casu paste: dpaste dialect + title extension, bearer
  # create-only token from env only.
  class Casu < Base
    def create(content, title: nil, language: nil, expiry_days: 7)
      token = ENV['CASU_PASTE_TOKEN'].to_s.strip
      if token.empty?
        raise PasteError, 'casu token missing (CASU_PASTE_TOKEN env)'
      end
      base = ENV['CASU_PASTE_URL'].to_s.strip
      base = 'https://paste.casuconsulto.click' if base.empty?
      uri = URI.parse("#{base.chomp('/')}/api/")
      form = { 'content' => content, 'format' => 'url' }
      form['title'] = title.to_s unless title.to_s.empty?
      form['lexer'] = language.to_s unless language.to_s.empty?
      form['expiry_days'] = expiry_days.to_s if expiry_days
      body = post(uri, form, 'Authorization' => "Bearer #{token}")
      Result.new(url: validate_url(body, [uri.host]), provider: 'casu')
    end
  end

  # dpaste.org documented api: content, lexer, expires
  # (seconds), format, filename. No title field — prepend.
  # 7 days is expires=604800, not the dpaste.com v2
  # title/expiry_days fields the old code sent.
  class Dpaste < Base
    def create(content, title: nil, language: nil, expiry_days: 7)
      form = { 'content' => with_title(content, title) }
      form['lexer'] = language.to_s unless language.to_s.empty?
      form['expires'] = (expiry_days.to_i * 86_400).to_s if expiry_days
      body = post(URI.parse('https://dpaste.org/api/'), form)
      Result.new(url: validate_url(body, ['dpaste.org']),
                 provider: 'dpaste')
    end
  end

  # ix.io: f:1 field, no title/language/expiry. https
  # endpoint verified answering 2026-12-28 (old code used
  # plain http).
  class Ix < Base
    def create(content, title: nil, language: nil, expiry_days: 7)
      body = post(URI.parse('https://ix.io/'),
                  { 'f:1' => with_title(content, title) })
      Result.new(url: validate_url(body, ['ix.io']), provider: 'ix')
    end
  end

  # Registry populated by declaration. Adding a provider is
  # one adapter + one line here + one config word.
  REGISTRY = {
    'casu' => Casu,
    'dpaste' => Dpaste,
    'ix' => Ix,
  }.freeze

  module_function

  def known
    REGISTRY.keys
  end

  # Parse + validate an order spec ("casu,dpaste,ix" or
  # array). Unknown names raise ConfigError naming them.
  def validate_order!(spec)
    names = Array(spec).flat_map { |s| s.to_s.split(',') }
                       .map { |s| s.strip.downcase }
                       .reject(&:empty?)
    raise ConfigError, 'paste_providers config is empty' if names.empty?
    unknown = names - known
    unless unknown.empty?
      raise ConfigError,
            "unknown paste provider(s): #{unknown.join(', ')} " \
            "(known: #{known.join(', ')})"
    end
    names.uniq
  end

  # Order resolution: explicit > PASTE_PROVIDERS env > tcpbot
  # config value (passed in by PasteMaker) > default.
  def configured_order(explicit = nil, config_value: nil, env: ENV)
    spec = explicit
    spec = env['PASTE_PROVIDERS'] if spec.nil? || spec.to_s.strip.empty?
    spec = config_value if spec.nil? || spec.to_s.strip.empty?
    spec = DEFAULT_ORDER if spec.nil? || spec.to_s.strip.empty?
    validate_order!(spec)
  end

  # Walk the configured order, first success wins. Raises
  # PasteError with every provider's reason when all fail;
  # ConfigError on unknown provider before any attempt.
  # adapters: {name => adapter} injection for tests.
  def create(content, title: nil, language: nil, expiry_days: 7,
             order: nil, config_value: nil, adapters: nil,
             logger: nil)
    names = configured_order(order, config_value: config_value)
    log = logger || ->(msg) { puts msg }
    failures = []
    names.each do |name|
      adapter = (adapters && adapters[name]) || REGISTRY[name].new
      begin
        result = adapter.create(content, title: title,
                                language: language,
                                expiry_days: expiry_days)
        log.call("[PasteMaker] #{name} ok")
        return result
      rescue PasteError => e
        failures << "#{name}: #{e.message}"
        log.call("[PasteMaker] #{name} failed: #{e.message}")
      end
    end
    raise PasteError, "all paste providers failed (#{failures.join('; ')})"
  end
end

# PasteMaker keeps its historical signature so no caller
# changes; the work is the dispatch table above. Returns the
# labeled url string — casu bare, fallback "(via dpaste)" /
# "(via ix)" — or nil when every provider failed. Unknown
# provider in config raises PasteProviders::ConfigError:
# loud, never a silent fallthrough.
module Util
  module PasteMaker
    def paste(post, title = nil, language = nil,
              order: nil, adapters: nil, logger: nil)
      result = PasteProviders.create(
        post, title: title, language: language, expiry_days: 7,
        order: order, config_value: paste_providers_config,
        adapters: adapters, logger: logger)
      result.labeled
    rescue PasteProviders::ConfigError
      raise
    rescue PasteProviders::PasteError => e
      puts "[PasteMaker] #{e.message}"
      nil
    end

    private

    # tcpbot config collection key `paste_providers`
    # (e.g. "casu,dpaste,ix" at promotion). Env
    # PASTE_PROVIDERS overrides inside PasteProviders; the
    # casu token is env-only and never read from here.
    # Guarded so standalone use (tests) needs no db.
    def paste_providers_config
      return nil unless defined?(Util::Util) &&
                        Util::Util.respond_to?(:instance)
      conf = Util::Util.instance.getCollection("extendobot", "config")
      row = conf.find({ 'key' => 'paste_providers' }).first
      row && row['val']
    rescue StandardError
      nil
    end
  end
end

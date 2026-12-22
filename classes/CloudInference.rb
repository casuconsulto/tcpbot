# frozen_string_literal: true

require 'net/http'
require 'uri'
require 'json'
require 'singleton'
require_relative 'Util'

# Thin, fail-closed HTTP client for the 343-harness single inference service.
#
# All provider tables, API keys, model negotiation, Ollama-first liveness checks,
# multi-key rotation, and SQLite usage/quota ledgers live in `343-harness`.
# tcpbot speaks standard OpenAI `/v1/chat/completions` to the harness and fails
# closed with a clear error if the harness is unreachable (no stale local fallback).
#
# Configuration (ENV or `.env`):
#   HARNESS_URL       - Base URL of 343-harness (default: http://127.0.0.1:8085)
#   HARNESS_API_TOKEN - Optional Bearer token for authenticated gateway endpoints
class CloudInference
  include Singleton

  DEFAULT_HARNESS_URL = 'http://127.0.0.1:8085'

  # Minimal compatibility map; live providers & models are negotiated from the harness.
  PROVIDERS = {
    'harness' => {
      name: '343-harness (Inference Service)',
      type: :harness,
      env_key: 'HARNESS_URL',
      default_model: 'auto',
      recommended_models: [],
      docs: 'https://github.com/casuconsulto/343-harness'
    }
  }.freeze

  def initialize
    load_env
    @cache_mutex = Mutex.new
    @health_cache = nil
    @health_cache_at = 0
    @models_cache = nil
    @models_cache_at = 0
    @ollama_caps_cache = nil
    @ollama_caps_cache_at = 0
  end

  def harness_url
    url = ENV['HARNESS_URL'].to_s.strip
    url = DEFAULT_HARNESS_URL if url.empty?
    url.chomp('/')
  end

  def harness_token
    tok = ENV['HARNESS_API_TOKEN'].to_s.strip
    tok.empty? ? nil : tok
  end

  # Loads key-value pairs from .env into ENV without overwriting existing environment variables.
  def load_env(file_path = nil)
    file_path ||= File.expand_path(File.join(__dir__, '..', '.env'))
    return false unless File.exist?(file_path)

    loaded_count = 0
    File.readlines(file_path).each do |line|
      line = line.strip
      next if line.empty? || line.start_with?('#')
      parts = line.split('=', 2)
      next unless parts.length == 2
      key = parts[0].strip
      val = parts[1].strip
      val = val[1..-2] if (val.start_with?('"') && val.end_with?('"')) || (val.start_with?("'") && val.end_with?("'"))
      ENV[key] ||= val
      loaded_count += 1
    end
    loaded_count > 0
  end

  # Probes GET /health on 343-harness.
  def health
    uri = URI("#{harness_url}/health")
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = 2.0
    http.read_timeout = 3.0

    req = Net::HTTP::Get.new(uri.request_uri)
    res = http.request(req)
    return nil unless res.is_a?(Net::HTTPSuccess)

    JSON.parse(res.body)
  rescue => _e
    nil
  end

  # Fetches the live negotiated model list from GET /v1/models on 343-harness.
  def list_models
    uri = URI("#{harness_url}/v1/models")
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = 3.0
    http.read_timeout = 10.0

    req = Net::HTTP::Get.new(uri.request_uri)
    req['Authorization'] = "Bearer #{harness_token}" if harness_token
    res = http.request(req)
    return [] unless res.is_a?(Net::HTTPSuccess)

    data = JSON.parse(res.body)
    data['data'] || []
  rescue => _e
    []
  end

  # Provider IDs are the `owned_by` values on the live /v1/models list.
  # /health is a bare ok/status probe and names no providers, so deriving
  # the registry from it reported the harness not-ready while hundreds of
  # negotiated models were live. Returns { owner_id => model_count } in
  # first-seen order.
  def model_owners
    counts = {}
    cached_list_models.each do |m|
      owner = m['owned_by'].to_s.strip.downcase
      next if owner.empty?
      counts[owner] = (counts[owner] || 0) + 1
    end
    counts
  end

  def ready?(provider = 'harness')
    return false if cached_health.nil?

    prov = normalize_provider(provider)
    return false if prov.nil?
    return model_owners.values.sum.positive? if prov == 'harness'

    model_owners.key?(prov)
  end

  # Returns the live list of provider IDs from 343-harness /v1/models
  # owners (same registry as :ai.providers), plus 'harness' for
  # automatic routing.
  def live_provider_names
    names = model_owners.keys
    names << 'harness' unless names.include?('harness')
    names
  end

  # Resolves a user-supplied provider name against the live 343-harness registry.
  # Accepts 'ollama' as an alias for the live ollama protocol provider (e.g. 'local-ollama').
  # Returns nil if the provider is not in the live registry.
  def normalize_provider(prov)
    p = prov.to_s.strip.downcase
    return nil if p.empty?

    names = live_provider_names
    return p if names.include?(p)

    # Alias 'ollama' -> live ollama owner (e.g. 'local-ollama')
    if p == 'ollama'
      match = names.find { |n| n.include?('ollama') }
      return match if match
    end

    nil
  end

  # Returns the live provider metadata hash (from provider_statuses) for a given provider ID.
  def provider_info(prov)
    norm = normalize_provider(prov) || prov.to_s.strip.downcase
    return { id: 'harness', name: "343-harness (#{harness_url})", ready: ready?('harness'), default_model: 'auto' } if norm == 'harness'

    provider_statuses.find { |st| st[:id].to_s.downcase == norm }
  end

  # Returns the live negotiated model IDs for a given provider from 343-harness /v1/models
  # (and /health ollama.models for local Ollama). Never uses hardcoded model lists.
  def models_for_provider(prov)
    norm = normalize_provider(prov)
    return [] unless norm

    all_models = cached_list_models
    if norm == 'harness'
      return all_models.map { |m| m['id'].to_s }.reject(&:empty?).uniq
    end

    matched = all_models.select { |m| m['owned_by'].to_s.downcase == norm }.map { |m| m['id'].to_s }.reject(&:empty?).uniq

    # For a local Ollama owner, also include live models reported in
    # /health if /v1/models omitted any.
    h = cached_health
    if matched.empty? && norm.include?('ollama') && h.is_a?(Hash)
      matched = (h.dig('ollama', 'models') || []).map(&:to_s).reject(&:empty?).uniq
    end

    matched
  end

  # Looks up which live provider owns an exact model ID in 343-harness /v1/models.
  def find_provider_for_model(model_id)
    target = model_id.to_s.strip
    return nil if target.empty?

    entry = cached_list_models.find { |m| m['id'].to_s == target }
    return entry['owned_by'].to_s.downcase if entry && entry['owned_by']

    h = cached_health
    if h.is_a?(Hash) && (h.dig('ollama', 'models') || []).include?(target)
      return normalize_provider('ollama') || 'local-ollama'
    end

    nil
  end

  # Suggests the closest matching model IDs from a candidate list for an invalid model query.
  def suggest_models(query, candidates, limit: 6)
    q = query.to_s.strip.downcase
    return candidates.take(limit) if q.empty?

    scored = candidates.map do |cand|
      c = cand.to_s.downcase
      # Also compare against the basename after '/' or before ':' for better intuitive matches
      short = c.split('/').last || c
      base = short.split(':').first || short

      score = if c == q
                0
              elsif c.start_with?(q) || short.start_with?(q) || base.start_with?(q)
                1 + (c.length - q.length).abs * 0.01
              elsif c.include?(q) || q.include?(base)
                2 + (c.length - q.length).abs * 0.01
              else
                [damerau_levenshtein(q, c), damerau_levenshtein(q, short), damerau_levenshtein(q, base)].min + 3
              end
      [score, cand]
    end

    scored.sort_by { |s, c| [s, c.length, c] }.first(limit).map(&:last)
  end

  # Optimal String Alignment (Damerau-Levenshtein) edit distance.
  def damerau_levenshtein(a, b)
    s = a.to_s
    t = b.to_s
    m = s.length
    n = t.length
    return n if m == 0
    return m if n == 0

    d = Array.new(m + 1) { Array.new(n + 1, 0) }
    (0..m).each { |i| d[i][0] = i }
    (0..n).each { |j| d[0][j] = j }

    (1..m).each do |i|
      (1..n).each do |j|
        cost = s[i - 1] == t[j - 1] ? 0 : 1
        d[i][j] = [
          d[i - 1][j] + 1,
          d[i][j - 1] + 1,
          d[i - 1][j - 1] + cost
        ].min
        if i > 1 && j > 1 && s[i - 1] == t[j - 2] && s[i - 2] == t[j - 1]
          d[i][j] = [d[i][j], d[i - 2][j - 2] + cost].min
        end
      end
    end
    d[m][n]
  end

  # Resolves the concrete model name that will be used for a given provider/model pair.
  # When model is nil/"auto", inspects 343-harness /health to predict the active route
  # (e.g., first local Ollama model when ollama_first is active).
  def resolve_target_model(provider, model)
    m = model.to_s.strip
    return m unless m.empty? || m.casecmp('auto').zero?

    h = cached_health
    return nil unless h.is_a?(Hash)

    prov = provider.to_s.strip.downcase
    if (prov.empty? || prov == 'harness' || prov == 'ollama' || prov == 'local-ollama') &&
       h['ollama_first'] && h.dig('ollama', 'up')
      ollama_models = h.dig('ollama', 'models')
      return ollama_models.first if ollama_models.is_a?(Array) && !ollama_models.empty?
    end

    nil
  end

  # Returns true if the resolved target model supports tool/function calling.
  # Checks Ollama's live /api/tags capabilities for local models (since harness /v1/models
  # may optimistically advertise supports_tools: true for all Ollama models), then falls
  # back to 343-harness /v1/models `supports_tools`.
  def supports_tools?(provider, model)
    target_model = resolve_target_model(provider, model)
    return true if target_model.nil? || target_model.empty?

    h = cached_health
    ollama_models = h.is_a?(Hash) ? (h.dig('ollama', 'models') || []) : []
    prov = provider.to_s.strip.downcase

    if prov == 'ollama' || prov == 'local-ollama' || ollama_models.include?(target_model)
      base_url = (h.is_a?(Hash) && h.dig('ollama', 'base_url')) || ENV['OLLAMA_HOST'] || 'http://127.0.0.1:11434'
      caps_map = cached_ollama_capabilities(base_url)
      if caps_map.key?(target_model)
        caps = caps_map[target_model]
        return caps.include?('tools') if caps.is_a?(Array)
      end
    end

    models = cached_list_models
    entry = models.find { |m| m['id'].to_s == target_model }
    return !!entry['supports_tools'] if entry && entry.key?('supports_tools')

    true
  rescue => _e
    true
  end

  def cached_health(ttl = 30)
    @cache_mutex.synchronize do
      if @health_cache && (Time.now.to_i - @health_cache_at) < ttl
        return @health_cache
      end
    end
    fresh = health
    @cache_mutex.synchronize do
      @health_cache = fresh
      @health_cache_at = Time.now.to_i
    end
    fresh
  end

  def cached_list_models(ttl = 60)
    @cache_mutex.synchronize do
      if @models_cache && (Time.now.to_i - @models_cache_at) < ttl
        return @models_cache
      end
    end
    fresh = list_models
    @cache_mutex.synchronize do
      @models_cache = fresh
      @models_cache_at = Time.now.to_i
    end
    fresh
  end

  def cached_ollama_capabilities(base_url, ttl = 60)
    @cache_mutex.synchronize do
      if @ollama_caps_cache && (Time.now.to_i - @ollama_caps_cache_at) < ttl
        return @ollama_caps_cache
      end
    end

    caps = fetch_ollama_capabilities(base_url)
    @cache_mutex.synchronize do
      @ollama_caps_cache = caps
      @ollama_caps_cache_at = Time.now.to_i
    end
    caps
  end

  def fetch_ollama_capabilities(base_url)
    candidates = [base_url.to_s.chomp('/')]
    begin
      u = URI(candidates.first)
      hu = URI(harness_url)
      if %w[127.0.0.1 localhost].include?(u.host) && hu.host && !%w[127.0.0.1 localhost].include?(hu.host)
        candidates << "#{u.scheme}://#{hu.host}:#{u.port}"
      end
    rescue => _e
      nil
    end

    candidates.each do |cand|
      begin
        uri = URI("#{cand}/api/tags")
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = (uri.scheme == 'https')
        http.open_timeout = 1.5
        http.read_timeout = 2.5
        res = http.request(Net::HTTP::Get.new(uri.request_uri))
        next unless res.is_a?(Net::HTTPSuccess)

        data = JSON.parse(res.body)
        models = data['models']
        next unless models.is_a?(Array)

        result = {}
        models.each do |m|
          name = (m['name'] || m['model']).to_s
          next if name.empty?
          result[name] = m['capabilities'] if m['capabilities'].is_a?(Array)
        end
        return result
      rescue => _e
        next
      end
    end

    {}
  end

  # Provider registry derived from /v1/models owners: a provider is
  # ready when the harness answers /health and negotiates at least one
  # model under that owner. The 'harness' entry is automatic routing
  # across every owner.
  def provider_statuses
    owners = model_owners
    total = owners.values.sum
    harness_up = !cached_health.nil?
    statuses = [{
      id: 'harness',
      name: "343-harness (#{harness_url}, #{total} models, #{owners.length} providers)",
      ready: harness_up && total.positive?,
      masked_key: harness_token ? mask_key(harness_token) : '[NO TOKEN]',
      default_model: 'auto',
      docs: 'https://github.com/casuconsulto/343-harness'
    }]
    owners.each do |owner, count|
      statuses << {
        id: owner,
        name: "#{owner} (#{count} models)",
        ready: harness_up && count.positive?,
        masked_key: '[HARNESS]',
        default_model: 'auto',
        docs: harness_url
      }
    end
    statuses
  end

  def mask_key(key)
    return '[NOT SET]' if key.nil? || key.empty?
    return '********' if key.length < 10
    "#{key[0..4]}...#{key[-4..]}"
  end

  # Legacy key management stubs (keys are owned by 343-harness providers.toml).
  def get_key(_provider); harness_token; end
  def set_key(_provider, _key); false; end
  def delete_key(_provider); false; end
  def set_cloudflare_account_id(_account_id); false; end
  def get_cloudflare_account_id; nil; end

  # Sends a chat completion request to 343-harness (`POST /v1/chat/completions`).
  # Fails closed with a clear error if 343-harness is unreachable.
  #
  # @return [Array(Boolean, String, Hash)] [success, content_or_error, metadata]
  def chat(provider, model, messages, options = {})
    formatted_messages = messages.map do |m|
      msg = { role: (m[:role] || m['role']).to_s }
      content = m[:content] || m['content']
      msg[:content] = content.to_s unless content.nil? && (m[:tool_calls] || m['tool_calls'])

      tc = m[:tool_calls] || m['tool_calls']
      msg[:tool_calls] = tc if tc

      tcid = m[:tool_call_id] || m['tool_call_id']
      msg[:tool_call_id] = tcid.to_s if tcid

      tname = m[:name] || m['name']
      msg[:name] = tname.to_s if tname

      msg
    end

    req_model = model.to_s.strip
    req_model = nil if req_model.empty? || req_model.casecmp('auto').zero?

    # If caller explicitly named a non-default harness provider entry without a model, pass it as routing hint
    prov_str = provider.to_s.strip.downcase
    if req_model.nil? && !prov_str.empty? && prov_str != 'harness' && prov_str != 'ollama'
      req_model = prov_str
    end

    payload = {
      messages: formatted_messages,
      temperature: options[:temperature] || 0.7,
      max_tokens: options[:max_tokens] || 512,
      stream: false
    }
    payload[:model] = req_model if req_model

    if options[:tools] && !options[:tools].empty?
      payload[:tools] = options[:tools]
      payload[:tool_choice] = options[:tool_choice] || 'auto'
    end

    uri = URI("#{harness_url}/v1/chat/completions")
    begin
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == 'https')
      http.open_timeout = 5.0
      http.read_timeout = 120.0

      req = Net::HTTP::Post.new(uri.request_uri)
      req['Content-Type'] = 'application/json'
      req['User-Agent'] = '[0] tcpbot / 343-harness-client'
      req['Authorization'] = "Bearer #{harness_token}" if harness_token
      req['X-Harness-Client'] = 'tcpbot'
      # caller identity for the harness ledger: a real irc nick is
      # namespaced as irc:<nick> so it can't collide with another
      # caller's user of the same name. the 'irc' (no-user default)
      # and 'system' (internal caller) values are sent verbatim.
      harness_user = (options[:user] || 'irc').to_s
      harness_user = "irc:#{harness_user}" unless harness_user == 'irc' || harness_user == 'system' || harness_user.start_with?('irc:')
      req['X-Harness-User'] = harness_user
      req.body = JSON.generate(payload)

      res = http.request(req)

      if res.is_a?(Net::HTTPSuccess)
        data = JSON.parse(res.body)
        msg_obj = data.dig('choices', 0, 'message') || {}
        raw_content = msg_obj['content']
        raw_thought = msg_obj['reasoning_content'] || msg_obj['reasoning']
        tool_calls = msg_obj['tool_calls']
        content, thought = extract_thinking(raw_content, raw_thought)

        actual_provider = res['x-harness-provider'] || 'harness'
        actual_model = res['x-harness-model'] || data['model'] || 'auto'
        usage = data['usage'] || {}

        if !content.empty? || (thought && !thought.empty?) || (tool_calls && !tool_calls.empty?)
          meta = {
            provider: actual_provider,
            model: actual_model,
            usage: usage
          }
          meta[:thinking] = thought if thought
          meta[:tool_calls] = tool_calls if tool_calls
          return [true, content, meta]
        else
          return [false, '343-harness returned empty response content', {}]
        end
      else
        snippet = res.body.to_s.slice(0, 220)
        return [false, "343-harness error (HTTP #{res.code}): #{snippet}", { error_code: res.code.to_i }]
      end
    rescue Errno::ECONNREFUSED, SocketError, Net::OpenTimeout => e
      [false, "343-harness unreachable at #{harness_url} (#{e.message})", { unreachable: true }]
    rescue Net::ReadTimeout => e
      [false, "343-harness request timed out (#{e.message})", { timeout: true }]
    rescue => e
      [false, "343-harness client error: #{e.message}", {}]
    end
  end

  def estimate_tokens(text)
    return 0 if text.nil? || text.empty?
    (text.length / 3.8).ceil
  end

  def extract_thinking(content, reasoning = nil)
    clean_content = content ? content.dup : ''
    found_thought = reasoning ? reasoning.to_s.strip : nil

    if clean_content =~ %r{<think>(.*?)</think>}m
      found_thought ||= Regexp.last_match(1).strip
      clean_content = clean_content.gsub(%r{<think>.*?</think>}m, '').strip
    elsif clean_content =~ %r{<think>(.*)\z}m
      found_thought ||= Regexp.last_match(1).strip
      clean_content = clean_content.sub(%r{<think>.*?\z}m, '').strip
    end

    found_thought = nil if found_thought && found_thought.empty?
    [clean_content.strip, found_thought]
  end
end

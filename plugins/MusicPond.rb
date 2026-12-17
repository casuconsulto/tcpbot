# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util'
require_relative '../classes/PluginBase'
require 'net/http'
require 'json'
require 'uri'
require 'time'

# MusicPond — :music.pond retention-pond queue + :music.add fast path
# (docs/music-pond.md; oz build go dec 17 2026 00:12 cst).
#
# everything acl-gated (authname, nickserv-identified via PluginBase
# acl wrapper): reads/search acl 10, add/retry/cancel acl 50,
# tombstone override + delete/drain acl 100 (delete/drain/pause/bump
# not v1 — reply not-yet). pond http api with POND_MACHINE_TOKEN
# bearer from env / tcpbot .env, POND_API_BASE env (default pond is
# co-located with tcpbot on ec2: 127.0.0.1:8471). unset token =
# not-configured reply, :music playback unaffected. token never
# logged/echoed.
#
# pond slice may land in parallel, so parsing is defensive and
# payloads carry both contract + legacy shapes ({url,origin,
# override_tombstone} and {playlist_url}/{source,id,explicit};
# retry/cancel {id, job_id}).
class MusicPond < PluginBase
  READ_ACL = 10
  MUTATE_ACL = 50
  ADMIN_ACL = 100
  DEFAULT_BASE = 'http://127.0.0.1:8471'
  SEARCH_LIMIT = 8
  LIST_DEFAULT = 8
  LIST_CAP = 15
  SEARCH_TTL = 300 # add-by-number expiry, 5m
  RATE_LIMITS = { search: 4, add: 5, mutate: 10, read: 6 }.freeze # per min per nick
  PROVIDERS = %w[youtube soundcloud].freeze

  # survives hot-reload (constant + ||=, same pattern as Music::STATE)
  STATE = {} unless const_defined?(:STATE, false)
  STATE[:mutex] ||= Mutex.new
  STATE[:searches] ||= {} # authname => {at:, provider:, query:, results:}
  STATE[:jobs] ||= {}     # authname => {at:, list: [job_id], failed: [job_id]}
  STATE[:rates] ||= {}    # [bucket, nick] => [timestamps]

  class << self
    attr_accessor :http_client, :async_enabled, :pacing_enabled
  end
  self.async_enabled = true
  self.pacing_enabled = true

  subcmd 'music', 'pond', desc: ':music.pond - pond status (acl 10)', method: :pond_status, acl: READ_ACL
  subcmd 'music', 'pond.status', desc: ':music.pond.status - queued/running/failed, delegates (acl 10)', method: :pond_status, acl: READ_ACL
  subcmd 'music', 'pond.list', desc: ':music.pond.list [n] - next queued jobs, numbered (acl 10)', method: :pond_list, acl: READ_ACL
  subcmd 'music', 'pond.list <n>', desc: ':music.pond.list [n] - next queued jobs, numbered (acl 10)', method: :pond_list, acl: READ_ACL
  subcmd 'music', 'pond.failed', desc: ':music.pond.failed - failed jobs, numbered for retry (acl 10)', method: :pond_failed, acl: READ_ACL
  subcmd 'music', 'pond.delegates', desc: ':music.pond.delegates - delegate roster (acl 10)', method: :pond_delegates, acl: READ_ACL
  subcmd 'music', 'pond.search', desc: ':music.pond.search <q> - youtube search (acl 10)', method: :pond_search_usage, acl: READ_ACL
  subcmd 'music', 'pond.search <q>', desc: ':music.pond.search <q> - youtube search, numbered (acl 10)', method: :pond_search, acl: READ_ACL
  subcmd 'music', 'pond.search.youtube <q>', desc: ':music.pond.search.youtube <q> - youtube search (acl 10)', method: :pond_search_youtube, acl: READ_ACL
  subcmd 'music', 'pond.search.soundcloud <q>', desc: ':music.pond.search.soundcloud <q> - soundcloud search (acl 10)', method: :pond_search_soundcloud, acl: READ_ACL
  cmd(/music\.pond\.search\.([a-z0-9_-]+)(?:\s+(.+))?$/,
      name: 'music.pond.search.provider',
      desc: ':music.pond.search.<youtube|soundcloud> <q> - provider search (acl 10)',
      method: :pond_search_other, acl: READ_ACL)
  subcmd 'music', 'pond.add', desc: ':music.pond.add <url|n|query> - enqueue (acl 50)', method: :pond_add_usage, acl: MUTATE_ACL
  subcmd 'music', 'pond.add <arg>', desc: ':music.pond.add <url|n|query> - enqueue; query never guesses (acl 50)', method: :pond_add, acl: MUTATE_ACL
  subcmd 'music', 'pond.retry', desc: ':music.pond.retry <id|n> - retry failed job (acl 50)', method: :pond_retry_usage, acl: MUTATE_ACL
  subcmd 'music', 'pond.retry <id>', desc: ':music.pond.retry <id|n> - retry failed job (acl 50)', method: :pond_retry, acl: MUTATE_ACL
  subcmd 'music', 'pond.cancel', desc: ':music.pond.cancel <id|n> - cancel job (acl 50)', method: :pond_cancel_usage, acl: MUTATE_ACL
  subcmd 'music', 'pond.cancel <id>', desc: ':music.pond.cancel <id|n> - cancel job (acl 50)', method: :pond_cancel, acl: MUTATE_ACL
  subcmd 'music', 'add', desc: ':music.add <string|url> - search youtube, enqueue first result (acl 50)', method: :music_add_usage, acl: MUTATE_ACL
  subcmd 'music', 'add <arg>', desc: ':music.add <string|url> - search youtube, enqueue first result (acl 50)', method: :music_add, acl: MUTATE_ACL
  # not v1: matcher exists so invocation gets an honest not-yet
  subcmd 'music', 'pond.delete <id>', desc: ':music.pond.delete - not yet (v2, acl 100)', method: :pond_delete, acl: ADMIN_ACL
  subcmd 'music', 'pond.delete', desc: ':music.pond.delete - not yet (v2, acl 100)', method: :pond_delete, acl: ADMIN_ACL
  subcmd 'music', 'pond.drain', desc: ':music.pond.drain - not yet (v2, acl 100)', method: :pond_drain, acl: ADMIN_ACL
  subcmd 'music', 'pond.pause', desc: ':music.pond.pause - not yet (acl 50)', method: :pond_pause, acl: MUTATE_ACL
  subcmd 'music', 'pond.resume', desc: ':music.pond.resume - not yet (acl 50)', method: :pond_pause, acl: MUTATE_ACL
  subcmd 'music', 'pond.bump <id>', desc: ':music.pond.bump - not yet (acl 50)', method: :pond_bump, acl: MUTATE_ACL
  subcmd 'music', 'pond.bump', desc: ':music.pond.bump - not yet (acl 50)', method: :pond_bump, acl: MUTATE_ACL
  subcmd 'music', 'pond.clear-done', desc: ':music.pond.clear-done - not yet (acl 50)', method: :pond_bump, acl: MUTATE_ACL

  # ---------- pure helpers ----------

  def self.sanitize(text, cap = 350)
    clean = text.to_s.gsub(/[\x00-\x1f\x7f]/, ' ').gsub(/\s+/, ' ').strip
    clean.length > cap ? "#{clean[0, cap - 1]}…" : clean
  end

  def self.fmt_duration(secs)
    return nil if secs.nil? || secs.to_f <= 0
    s = secs.to_f.round
    format('%d:%02d', s / 60, s % 60)
  end

  def self.result_label(result)
    uploader = sanitize(result['uploader'] || result['channel'] || result['artist'], 80)
    title = sanitize(result['title'], 140)
    label = uploader.empty? ? title : "#{uploader} - #{title}"
    dur = fmt_duration(result['duration'])
    label += " (#{dur})" if dur
    label
  end

  # search annotation, if pond provides it (state/status/booleans)
  def self.result_state(result)
    raw = (result['state'] || result['status'] || result['annotation']).to_s.downcase
    return 'in library' if %w[in_library library present already].include?(raw) || result['in_library']
    return 'queued' if %w[queued already_queued active].include?(raw) || result['queued']
    return 'tombstoned' if %w[tombstoned deleted].include?(raw) || result['tombstoned']
    nil
  end

  def self.format_search_lines(provider, query, results)
    lines = ["♪ pond search #{provider}: '#{sanitize(query, 80)}' — #{results.length} result#{results.length == 1 ? '' : 's'}"]
    results.each_with_index do |r, i|
      line = "#{i + 1}. #{result_label(r)}"
      state = result_state(r)
      line += " [#{state}]" if state
      lines << sanitize(line, 180)
    end
    lines << 'add with :music.pond.add <n> (expires 5m)'
    lines
  end

  def self.normalize(str)
    str.to_s.downcase.gsub(/[^a-z0-9]+/, ' ').strip
  end

  def self.match_score(result, query)
    q = normalize(query)
    return 0 if q.empty?
    title = normalize(result['title'])
    uploader = normalize(result['uploader'] || result['channel'])
    return 100 if title == q || "#{uploader} #{title}" == q
    return 80 if title.start_with?(q)
    return 60 if title.include?(q)
    tokens = q.split
    hay = "#{title} #{uploader}"
    hits = tokens.count { |t| hay.include?(t) }
    return 30 if hits == tokens.length
    (20.0 * hits / tokens.length).round
  end

  # pond.add query: one clear winner or nil (never guess)
  def self.clear_winner(results, query)
    return nil if results.empty?
    return results.first if results.length == 1
    top, second = results.first(2)
    return top if match_score(top, query) >= 80
    return top if (match_score(top, query) - match_score(second, query)) >= 20
    nil
  end

  def self.url?(arg)
    arg.to_s.strip.match?(%r{\Ahttps?://\S+\z}i)
  end

  # known single-track id from url, so enqueue can use the no-lookup
  # {source,id} shape; playlist urls return nil (pond expands them)
  def self.url_identity(url)
    u = url.to_s.strip
    return nil if u.match?(/[?&]list=/i)
    if (m = u.match(%r{(?:youtube\.com/(?:watch\?[^#]*v=|shorts/|embed/)|youtu\.be/)([A-Za-z0-9_-]{6,})}i))
      return ['youtube', m[1]]
    end
    if (m = u.match(%r{suno\.com/(?:song/)?([0-9a-f]{8}-[0-9a-f-]{27,})}i))
      return ['suno', m[1]]
    end
    nil
  end

  def self.enqueue_body(url:, origin:, override:, source: nil, id: nil, title: nil)
    body = { 'url' => url, 'origin' => origin,
             'override_tombstone' => !!override, 'explicit' => !!override }
    if id && source
      body['source'] = source
      body['id'] = id
      body['title'] = title.to_s
    else
      body['playlist_url'] = url
      body['source'] = source if source
    end
    body
  end

  # distinct dedupe reply from any pond shape; label names the track
  def self.enqueue_reply(data, label)
    label = sanitize(label, 160)
    return "♪ pond: enqueue failed for #{label}" unless data.is_a?(Hash)
    status = data['status'].to_s.downcase
    job_id = data['id'] || data['job_id'] || (data['job'].is_a?(Hash) ? data['job']['job_id'] || data['job']['id'] : nil)
    position = data['position'] || data['queue_position']
    case status
    when 'queued', 'ok', 'created'
      line = "♪ pond: queued #{label}"
      line += " (job #{sanitize(job_id, 40)})" if job_id
      line += " position #{position.to_i}" if position
      line
    when 'in_library', 'already', 'present', 'skipped_present'
      "♪ pond: already in library: #{label} (not queued)"
    when 'already_queued', 'queued_already'
      line = "♪ pond: already queued: #{label}"
      line += " position #{position.to_i}" if position
      line
    when 'tombstoned', 'deleted', 'skipped_deleted'
      "♪ pond: tombstoned (deleted before, not queued): #{label} — acl 100 add overrides"
    else
      # legacy counts shape {queued:, skipped_present:, skipped_deleted:}
      if data['queued'].to_i.positive?
        line = "♪ pond: queued #{label}"
        line += " (job #{sanitize(job_id, 40)})" if job_id
        line += " position #{position.to_i}" if position
        line
      elsif data['skipped_deleted'].to_i.positive?
        "♪ pond: tombstoned (deleted before, not queued): #{label} — acl 100 add overrides"
      elsif data['skipped_present'].to_i.positive?
        "♪ pond: already in library: #{label} (not queued)"
      elsif data['error']
        "♪ pond: enqueue failed: #{sanitize(data['error'], 160)}"
      else
        "♪ pond: enqueue unclear response for #{label}"
      end
    end
  end

  def self.extract_list(data, *keys)
    return data if data.is_a?(Array)
    return [] unless data.is_a?(Hash)
    keys.each do |k|
      return data[k] if data[k].is_a?(Array)
    end
    []
  end

  def self.job_label(job)
    title = sanitize(job['title'] || job['name'], 120)
    title = '(untitled)' if title.empty?
    artist = sanitize(job['artist'] || job['uploader'] || job['supplied_artist'], 60)
    artist.empty? ? title : "#{artist} - #{title}"
  end

  def self.short_id(job_id)
    id = job_id.to_s
    id.length > 14 ? id[-12, 12] : id
  end

  def self.age_str(iso, now = Time.now)
    t = Time.parse(iso.to_s)
    secs = (now - t).to_i
    return nil if secs.negative?
    return "#{secs}s" if secs < 60
    return "#{secs / 60}m" if secs < 3600
    return "#{secs / 3600}h" if secs < 86_400
    "#{secs / 86_400}d"
  rescue StandardError
    nil
  end

  # ---------- config / http ----------

  def self.env_value(name, env = ENV)
    return env[name].to_s.strip if env.key?(name)
    env_file = File.expand_path('../.env', __dir__)
    if File.exist?(env_file)
      File.foreach(env_file) do |line|
        k, v = line.strip.split('=', 2)
        return v.strip.gsub(/\A["']|["']\z/, '') if k == name && v
      end
    end
    ''
  rescue StandardError
    ''
  end

  def self.pond_token
    env_value('POND_MACHINE_TOKEN')
  end

  def self.pond_base
    base = env_value('POND_API_BASE')
    base = DEFAULT_BASE if base.empty?
    base.sub(%r{/+\z}, '')
  end

  def self.configured?
    !pond_token.empty?
  end

  # returns [http_code, parsed_json_or_nil]; stubbed in tests
  def self.http_call(method, path, params = {}, body = nil)
    return http_client.call(method, path, params, body) if http_client
    uri = URI("#{pond_base}#{path}")
    uri.query = URI.encode_www_form(params) unless params.nil? || params.empty?
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = 5
    http.read_timeout = path == '/api/search' ? 50 : 20
    req = method == :post ? Net::HTTP::Post.new(uri.request_uri) : Net::HTTP::Get.new(uri.request_uri)
    req['Authorization'] = "Bearer #{pond_token}"
    req['User-Agent'] = '[0] tcpbot / music-pond'
    req['Accept'] = 'application/json'
    if method == :post
      req['Content-Type'] = 'application/json'
      req.body = JSON.generate(body || {})
    end
    res = http.request(req)
    parsed = begin
      JSON.parse(res.body)
    rescue StandardError
      nil
    end
    [res.code.to_i, parsed]
  rescue StandardError => e
    puts "[MusicPond] #{method} #{path} failed: #{e.class}"
    [0, nil]
  end

  # ---------- state (rate limits, searches, job numbering) ----------

  def self.reset_state!
    STATE[:mutex].synchronize do
      STATE[:searches] = {}
      STATE[:jobs] = {}
      STATE[:rates] = {}
    end
  end

  def self.rate_ok?(bucket, nick, now = Time.now.to_f)
    limit = RATE_LIMITS[bucket]
    return true if limit.nil?
    STATE[:mutex].synchronize do
      key = [bucket, nick.to_s.downcase]
      stamps = (STATE[:rates][key] ||= []).reject { |t| now - t >= 60 }
      STATE[:rates][key] = stamps
      return false if stamps.length >= limit
      stamps << now
      true
    end
  end

  def self.remember_search(authname, provider, query, results)
    STATE[:mutex].synchronize do
      STATE[:searches][authname.to_s.downcase] =
        { at: Time.now.to_f, provider: provider, query: query, results: results }
    end
  end

  # returns entry or nil; expired entries are dropped, never guessed
  def self.recall_search(authname)
    STATE[:mutex].synchronize do
      entry = STATE[:searches][authname.to_s.downcase]
      return nil if entry.nil?
      if Time.now.to_f - entry[:at] > SEARCH_TTL
        STATE[:searches].delete(authname.to_s.downcase)
        return nil
      end
      entry
    end
  end

  def self.consume_search(authname)
    STATE[:mutex].synchronize { STATE[:searches].delete(authname.to_s.downcase) }
  end

  def self.age_search!(authname, secs) # test hook
    STATE[:mutex].synchronize do
      entry = STATE[:searches][authname.to_s.downcase]
      entry[:at] -= secs if entry
    end
  end

  def self.remember_jobs(authname, kind, job_ids)
    STATE[:mutex].synchronize do
      entry = (STATE[:jobs][authname.to_s.downcase] ||= { list: [], failed: [] })
      entry[kind] = job_ids
      entry[:at] = Time.now.to_f
    end
  end

  def self.recall_jobs(authname, kind)
    STATE[:mutex].synchronize do
      entry = STATE[:jobs][authname.to_s.downcase]
      return [] if entry.nil? || Time.now.to_f - entry[:at].to_f > SEARCH_TTL
      entry[kind] || []
    end
  end

  # ---------- handlers: reads (acl 10) ----------

  def pond_status(m)
    return unless guard(m, :read)
    run(m) do
      code, data = self.class.http_call(:get, '/api/status')
      return reply(m, "♪ pond: status unreachable (http #{code})") unless data.is_a?(Hash)
      counts = data['queue'].is_a?(Hash) ? data['queue'] : (data['counts'].is_a?(Hash) ? data['counts'] : data)
      queued = counts['queued'].to_i
      running = (counts['downloading'] || counts['running'] || counts['tagging']).to_i
      failed = counts['failed'].to_i
      done = counts['done'].to_i
      delegates = self.class.extract_list(data, 'delegates')
      online = delegates.count { |d| d.is_a?(Hash) && d['online'] && !d['revoked'] }
      line = "♪ pond: queued #{queued} · running #{running} · failed #{failed} · done #{done}"
      line += " · delegates #{online}/#{delegates.length} online" unless delegates.empty?
      wall = data['youtube_wall']
      if wall.is_a?(Hash) && wall['open']
        line += ' · youtube wall open'
        line += " until #{self.class.sanitize(wall['cooldown_until'], 40)}" if wall['cooldown_until']
      end
      oldest = data['oldest_queued_at'] || data['oldest_queued_age']
      line += " · oldest queued #{self.class.sanitize(oldest, 40)}" if oldest
      reply(m, line)
    end
  end

  def pond_list(m, arg = nil)
    return unless guard(m, :read)
    n = arg.to_s.strip.to_i
    n = LIST_DEFAULT if n <= 0
    n = [n, LIST_CAP].min
    run(m) do
      jobs = fetch_jobs(m)
      next if jobs.nil?
      active = jobs.select { |j| %w[queued downloading tagging running].include?(j['status'].to_s) }
                   .sort_by { |j| j['added_at'].to_s }
      if active.empty?
        next reply(m, '♪ pond: queue empty')
      end
      shown = active.first(n)
      self.class.remember_jobs(authname(m), :list, shown.map { |j| j['job_id'] || j['id'] })
      lines = ["♪ pond queue: #{active.length} active, next #{shown.length}"]
      shown.each_with_index do |j, i|
        line = "#{i + 1}. [#{self.class.short_id(j['job_id'] || j['id'])}] #{self.class.job_label(j)}"
        line += " (#{self.class.sanitize(j['source'], 20)})" if j['source']
        line += " #{j['status']}" if j['status'].to_s != 'queued'
        age = self.class.age_str(j['added_at'] || j['created_at'])
        line += " · #{age}" if age
        origin = j['origin'] || j['requester'] || j['requested_by']
        line += " · #{self.class.sanitize(origin, 40)}" if origin
        lines << self.class.sanitize(line, 180)
      end
      lines << 'cancel with :music.pond.cancel <n>'
      reply_lines(m, lines)
    end
  end

  def pond_failed(m)
    return unless guard(m, :read)
    run(m) do
      jobs = fetch_jobs(m)
      next if jobs.nil?
      failed = jobs.select { |j| j['status'].to_s == 'failed' }
                   .sort_by { |j| j['added_at'].to_s }
      if failed.empty?
        next reply(m, '♪ pond: no failed jobs')
      end
      shown = failed.first(LIST_CAP)
      self.class.remember_jobs(authname(m), :failed, shown.map { |j| j['job_id'] || j['id'] })
      lines = ["♪ pond failed: #{failed.length}#{failed.length > shown.length ? " (showing #{shown.length})" : ''}"]
      shown.each_with_index do |j, i|
        err = j['error'].is_a?(Hash) ? (j['error']['class'] || j['error']['message']) : j['error']
        line = "#{i + 1}. [#{self.class.short_id(j['job_id'] || j['id'])}] #{self.class.job_label(j)}"
        line += " — #{self.class.sanitize(err, 80)}" if err && !err.to_s.empty?
        lines << self.class.sanitize(line, 180)
      end
      lines << 'retry with :music.pond.retry <n>'
      reply_lines(m, lines)
    end
  end

  def pond_delegates(m)
    return unless guard(m, :read)
    run(m) do
      code, data = self.class.http_call(:get, '/api/delegates')
      delegates = self.class.extract_list(data, 'delegates')
      if delegates.empty? && code != 200
        _c, status = self.class.http_call(:get, '/api/status')
        delegates = self.class.extract_list(status, 'delegates')
      end
      return reply(m, '♪ pond: no delegates reported') if delegates.empty?
      lines = ['♪ pond delegates:']
      delegates.first(LIST_CAP).each do |d|
        next unless d.is_a?(Hash)
        line = "#{self.class.sanitize(d['name'] || d['delegate_id'], 40)}: #{d['revoked'] ? 'revoked' : (d['online'] ? 'online' : 'offline')}"
        sources = d['sources'].is_a?(Array) ? d['sources'].join(',') : d['sources']
        line += " [#{self.class.sanitize(sources, 60)}]" if sources && !sources.to_s.empty?
        last = d['last_seen_at'] || d['last_heartbeat'] || d['last_seen']
        line += " · last #{self.class.sanitize(last, 40)}" if last && !d['online']
        wall = d['wall']
        if wall.is_a?(Hash)
          walled = wall.select { |_s, w| w.is_a?(Hash) && w['state'].to_s == 'walled' }.keys
          line += " · walled: #{walled.join(',')}" unless walled.empty?
        end
        lines << self.class.sanitize(line, 180)
      end
      reply_lines(m, lines)
    end
  end

  def pond_search_usage(m)
    reply(m, '♪ pond: usage :music.pond.search[.youtube|.soundcloud] <query>')
  end

  def pond_search(m, query)
    do_search(m, 'youtube', query)
  end

  def pond_search_youtube(m, query)
    do_search(m, 'youtube', query)
  end

  def pond_search_soundcloud(m, query)
    do_search(m, 'soundcloud', query)
  end

  # generic provider matcher; also fires for youtube/soundcloud when a
  # query is present — the specific handler owns those, stay silent
  def pond_search_other(m, provider, query = nil)
    provider = provider.to_s.downcase
    if PROVIDERS.include?(provider)
      return reply(m, "♪ pond: usage :music.pond.search.#{provider} <query>") if query.to_s.strip.empty?
      return
    end
    return unless guard(m, :search)
    case provider
    when 'suno'
      reply(m, '♪ pond: suno search not available (needs signed-in session) — paste a suno url with :music.pond.add <url>')
    when 'bandcamp'
      reply(m, '♪ pond: bandcamp search not supported yet (supported: youtube, soundcloud)')
    else
      reply(m, "♪ pond: unknown search provider '#{self.class.sanitize(provider, 30)}' (supported: youtube, soundcloud)")
    end
  end

  # ---------- handlers: mutations (acl 50) ----------

  def pond_add_usage(m)
    reply(m, '♪ pond: usage :music.pond.add <url|n|query>')
  end

  def pond_add(m, arg)
    return unless guard(m, :add)
    a = arg.to_s.strip
    run(m) do
      if a.match?(/\A\d+\z/)
        add_by_number(m, a.to_i)
      elsif self.class.url?(a)
        enqueue_url(m, a, a)
      else
        results = search_pond(m, 'youtube', a)
        next if results.nil?
        if results.empty?
          next reply(m, "♪ pond: no youtube results for '#{self.class.sanitize(a, 80)}'")
        end
        winner = self.class.clear_winner(results, a)
        if winner
          enqueue_result(m, 'youtube', winner)
        else
          self.class.remember_search(authname(m), 'youtube', a, results)
          reply_lines(m, self.class.format_search_lines('youtube', a, results))
        end
      end
    end
  end

  def music_add_usage(m)
    reply(m, '♪ pond: usage :music.add <string|url>')
  end

  # fast path: string = youtube search, enqueue FIRST result (oz dec
  # 17); tombstoned first result does not fall through to second
  def music_add(m, arg)
    return unless guard(m, :add)
    a = arg.to_s.strip
    run(m) do
      if self.class.url?(a)
        enqueue_url(m, a, a)
      else
        results = search_pond(m, 'youtube', a)
        next if results.nil?
        if results.empty?
          next reply(m, "♪ pond: no youtube results for '#{self.class.sanitize(a, 80)}' (nothing queued)")
        end
        enqueue_result(m, 'youtube', results.first)
      end
    end
  end

  def pond_retry_usage(m)
    reply(m, '♪ pond: usage :music.pond.retry <id|n> (n from :music.pond.failed)')
  end

  def pond_cancel_usage(m)
    reply(m, '♪ pond: usage :music.pond.cancel <id|n> (n from :music.pond.list)')
  end

  def pond_retry(m, arg)
    mutate_job(m, 'retry', arg, :failed)
  end

  def pond_cancel(m, arg)
    mutate_job(m, 'cancel', arg, :list)
  end

  # ---------- not v1 ----------

  def pond_delete(m, _arg = nil)
    reply(m, '♪ pond: delete not yet (v2 — tombstone + confirm; not in v1)')
  end

  def pond_drain(m, _arg = nil)
    reply(m, '♪ pond: drain not yet (v2; not in v1)')
  end

  def pond_pause(m, _arg = nil)
    reply(m, '♪ pond: pause/resume not yet (needs pond-side claiming flag; not in v1)')
  end

  def pond_bump(m, _arg = nil)
    reply(m, '♪ pond: bump/clear-done not yet (needs pond-side reorder; not in v1)')
  end

  private

  def authname(m)
    name = m.user.authname.to_s.strip
    name = m.user.nick.to_s.strip if name.empty?
    name
  rescue StandardError
    m.user.nick.to_s
  end

  def acl_level(m)
    result = Thread.current[:result]
    level = result.is_a?(Hash) ? (result['level'] || result[:level]) : nil
    level.nil? ? 0 : level.to_i
  end

  # configured + rate-limit gate; acl already enforced by wrapper
  def guard(m, bucket)
    unless self.class.configured?
      reply(m, '♪ pond: not configured (POND_MACHINE_TOKEN unset on tcpbot)')
      return false
    end
    unless self.class.rate_ok?(bucket, m.user.nick)
      reply(m, "♪ pond: rate limit (#{RATE_LIMITS[bucket]}/min) — wait a bit")
      return false
    end
    true
  end

  def run(m, &block)
    if self.class.async_enabled && respond_to?(:async)
      async(m, &block)
    else
      block.call
    end
  end

  def reply(m, text)
    m.reply(self.class.sanitize(text, 400))
  end

  # one privmsg per line, paced in groups like send_throttled_lines
  def reply_lines(m, lines)
    lines = lines.map { |l| self.class.sanitize(l, 400) }.reject(&:empty?)
    if self.class.pacing_enabled && lines.length > 4
      lines.each_slice(4).with_index do |slice, group|
        sleep 1.2 if group.positive?
        slice.each_with_index do |line, i|
          sleep 0.35 if i.positive?
          m.reply(line)
        end
      end
    else
      lines.each { |line| m.reply(line) }
    end
  end

  def audit(m, command, job, result)
    puts "[MusicPond] audit authname=#{self.class.sanitize(authname(m), 40)} " \
         "acl=#{acl_level(m)} cmd=#{command} job=#{self.class.sanitize(job, 60)} " \
         "result=#{self.class.sanitize(result, 80)}"
  end

  def fetch_jobs(m)
    code, data = self.class.http_call(:get, '/api/queue')
    jobs = self.class.extract_list(data, 'jobs', 'queue', 'items')
    if code != 200 && jobs.empty?
      reply(m, "♪ pond: queue unreachable (http #{code})")
      return nil
    end
    jobs.select { |j| j.is_a?(Hash) }
  end

  def search_pond(m, provider, query)
    code, data = self.class.http_call(:get, '/api/search',
                                      { 'q' => query, 'source' => provider, 'limit' => SEARCH_LIMIT })
    results = self.class.extract_list(data, 'results', 'items')
    if code != 200 && results.empty?
      err = data.is_a?(Hash) && data['error'] ? self.class.sanitize(data['error'], 120) : "http #{code}"
      reply(m, "♪ pond: #{provider} search failed: #{err}")
      return nil
    end
    results.select { |r| r.is_a?(Hash) }.first(SEARCH_LIMIT)
  end

  def do_search(m, provider, query)
    return unless guard(m, :search)
    q = query.to_s.strip
    run(m) do
      results = search_pond(m, provider, q)
      next if results.nil?
      if results.empty?
        next reply(m, "♪ pond: no #{provider} results for '#{self.class.sanitize(q, 80)}'")
      end
      self.class.remember_search(authname(m), provider, q, results)
      reply_lines(m, self.class.format_search_lines(provider, q, results))
    end
  end

  def add_by_number(m, n)
    entry = self.class.recall_search(authname(m))
    if entry.nil?
      return reply(m, '♪ pond: no live search (expired or none) — search again with :music.pond.search <q>, then :music.pond.add <n>')
    end
    result = entry[:results][n - 1]
    if result.nil?
      return reply(m, "♪ pond: pick 1-#{entry[:results].length} from your last search")
    end
    ok = enqueue_result(m, entry[:provider], result)
    self.class.consume_search(authname(m)) if ok
  end

  # returns true when pond answered (queued or dedupe), false on error
  def enqueue_result(m, provider, result)
    url = result['url'].to_s.strip
    body = self.class.enqueue_body(
      url: url, origin: "irc:#{authname(m)}",
      override: acl_level(m) >= ADMIN_ACL,
      source: provider, id: result['id'], title: result['title']
    )
    code, data = self.class.http_call(:post, '/api/enqueue', {}, body)
    label = self.class.result_label(result)
    if code != 200 || !data.is_a?(Hash)
      err = data.is_a?(Hash) && data['error'] ? self.class.sanitize(data['error'], 120) : "http #{code}"
      reply(m, "♪ pond: enqueue failed for #{label}: #{err}")
      audit(m, 'add', result['id'], "error #{err}")
      return false
    end
    line = self.class.enqueue_reply(data, label)
    reply(m, line)
    audit(m, 'add', data['id'] || data['job_id'] || result['id'], data['status'] || 'counts')
    true
  end

  def enqueue_url(m, url, label)
    identity = self.class.url_identity(url)
    body = if identity
             self.class.enqueue_body(url: url, origin: "irc:#{authname(m)}",
                                     override: acl_level(m) >= ADMIN_ACL,
                                     source: identity[0], id: identity[1])
           else
             self.class.enqueue_body(url: url, origin: "irc:#{authname(m)}",
                                     override: acl_level(m) >= ADMIN_ACL)
           end
    code, data = self.class.http_call(:post, '/api/enqueue', {}, body)
    if code != 200 || !data.is_a?(Hash)
      err = data.is_a?(Hash) && data['error'] ? self.class.sanitize(data['error'], 120) : "http #{code}"
      reply(m, "♪ pond: enqueue failed: #{err}")
      audit(m, 'add', url, "error #{err}")
      return false
    end
    reply(m, self.class.enqueue_reply(data, label))
    audit(m, 'add', data['id'] || data['job_id'] || url, data['status'] || 'counts')
    true
  end

  def mutate_job(m, verb, arg, primary_kind)
    return unless guard(m, :mutate)
    a = arg.to_s.strip
    run(m) do
      job_id = resolve_job_id(m, a, primary_kind)
      next if job_id.nil?
      code, data = self.class.http_call(:post, "/api/#{verb}", {},
                                        { 'id' => job_id, 'job_id' => job_id,
                                          'origin' => "irc:#{authname(m)}" })
      if code == 200 && data.is_a?(Hash) && data['ok'] != false
        status = data['status'].to_s
        reply(m, "♪ pond: #{verb} #{status.empty? ? 'ok' : self.class.sanitize(status, 30)} (job #{self.class.short_id(job_id)})")
        audit(m, verb, job_id, status.empty? ? 'ok' : status)
      else
        err = data.is_a?(Hash) && data['error'] ? self.class.sanitize(data['error'], 120) : "http #{code}"
        reply(m, "♪ pond: #{verb} failed for #{self.class.short_id(job_id)}: #{err}")
        audit(m, verb, job_id, "error #{err}")
      end
    end
  end

  # <n> from caller's last list/failed numbering; short-id prefix from
  # the same numbering; otherwise pass the id through to pond
  def resolve_job_id(m, arg, primary_kind)
    other_kind = primary_kind == :failed ? :list : :failed
    if arg.match?(/\A\d+\z/)
      ids = self.class.recall_jobs(authname(m), primary_kind)
      ids = self.class.recall_jobs(authname(m), other_kind) if ids.empty?
      job_id = ids[arg.to_i - 1]
      if job_id.nil?
        reply(m, "♪ pond: no live numbering for #{arg} — run :music.pond.#{primary_kind == :failed ? 'failed' : 'list'} first, or pass a job id")
        return nil
      end
      return job_id
    end
    known = self.class.recall_jobs(authname(m), :list) + self.class.recall_jobs(authname(m), :failed)
    matches = known.compact.uniq.select { |id| id.to_s.end_with?(arg) || id.to_s.start_with?(arg) }
    return matches.first if matches.length == 1
    arg
  end
end

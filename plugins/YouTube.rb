# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util'
require_relative '../classes/PluginBase'
require 'net/http'
require 'json'
require 'uri'

# YouTube — :yt youtube search + channel videos (docs/yt.md;
# oz dec 18 2026 13:52 cst "tcpbot :yt youtube search interface,
# channel videos notion. build.").
#
# read-only over the retention pond http api (same env/token/base
# as MusicPond: POND_MACHINE_TOKEN bearer, POND_API_BASE, default
# co-located 127.0.0.1:8471). acl 10 read tier for everything,
# search-bucket rate limit 4/min/nick, no mutations, no audit.
# last result list remembered per authname for 5m so :yt <n> /
# :yt.link <n> can answer with the link; expired/none is an
# honest error, never a guess. token never logged/echoed.
#
# pond endpoints: GET /api/search?q=&source=youtube&limit=15 and
# GET /api/yt/channel?channel=&limit=15 (channel endpoint landed
# in parallel; contract {channel:{name,id,url},results:[{id,
# title,uploader,duration,view_count,url,state}]}). parsing is
# defensive about both shapes.
class YouTube < PluginBase
  READ_ACL = 10
  DEFAULT_BASE = 'http://127.0.0.1:8471'
  SEARCH_LIMIT = 15
  INLINE_RESULTS = 8 # results shown inline; longer lists dpaste in full
  LIST_TTL = 300 # link-by-number expiry, 5m
  RATE_LIMITS = { search: 4 }.freeze # per min per nick, shared naming w/ MusicPond

  # survives hot-reload (constant + ||=, same pattern as MusicPond)
  STATE = {} unless const_defined?(:STATE, false)
  STATE[:mutex] ||= Mutex.new
  STATE[:lists] ||= {} # authname => {at:, kind:, label:, results:}
  STATE[:rates] ||= {} # [bucket, nick] => [timestamps]

  class << self
    attr_accessor :http_client, :paste_client, :async_enabled, :pacing_enabled
  end
  self.async_enabled = true
  self.pacing_enabled = true

  cmd 'yt', desc: ':yt <query> - youtube search, numbered; :yt <n> - link for result n (acl 10)', method: :yt_usage, acl: READ_ACL
  cmd 'yt <query>', name: 'yt', desc: ':yt <query> - youtube search, numbered; :yt <n> - link for result n from your last list, expires 5m (acl 10)', method: :yt_arg, acl: READ_ACL
  subcmd 'yt', 'channel', desc: ':yt.channel <@handle|UC-id|url|name> - channel videos, numbered (acl 10)', method: :yt_channel_usage, acl: READ_ACL
  subcmd 'yt', 'channel <arg>', desc: ':yt.channel <@handle|UC-id|url|name> - channel videos, numbered; :yt <n> for link (acl 10)', method: :yt_channel, acl: READ_ACL
  subcmd 'yt', 'link', desc: ':yt.link <n> - link for result n from your last :yt list (acl 10)', method: :yt_link_usage, acl: READ_ACL
  subcmd 'yt', 'link <n>', desc: ':yt.link <n> - link for result n from your last :yt list, expires 5m (acl 10)', method: :yt_link, acl: READ_ACL

  # ---------- pure helpers ----------

  def self.sanitize(text, cap = 350)
    clean = text.to_s.gsub(/[\x00-\x1f\x7f]/, ' ').gsub(/\s+/, ' ').strip
    clean.length > cap ? "#{clean[0, cap - 1]}…" : clean
  end

  def self.fmt_duration(secs)
    return nil if secs.nil? || secs.to_f <= 0
    s = secs.to_f.round
    return format('%d:%02d:%02d', s / 3600, (s % 3600) / 60, s % 60) if s >= 3600
    format('%d:%02d', s / 60, s % 60)
  end

  # 999 -> "999", 1234 -> "1.2K", 1200000 -> "1.2M", 3.4e9 -> "3.4B"
  def self.fmt_views(count)
    return nil if count.nil?
    n = count.to_f
    return nil if n.negative?
    return n.round.to_s if n < 1000
    units = %w[K M B T]
    value = n
    unit = nil
    units.each do |u|
      value /= 1000.0
      unit = u
      break if value < 999.95
    end
    text = format('%.1f', value).sub(/\.0\z/, '')
    "#{text}#{unit}"
  end

  def self.result_title(result)
    title = sanitize(result['title'], 140)
    title.empty? ? '(untitled)' : title
  end

  def self.result_channel(result)
    sanitize(result['uploader'] || result['channel'] ||
             result['channel_name'] || result['author'], 80)
  end

  def self.result_url(result)
    url = result['url'].to_s.strip
    return url if url.match?(%r{\Ahttps?://\S+\z}i)
    id = result['id'].to_s.strip
    return "https://www.youtube.com/watch?v=#{id}" if id.match?(/\A[A-Za-z0-9_-]{6,}\z/)
    nil
  end

  # pond annotation, if present (state/status/booleans)
  def self.result_state(result)
    raw = (result['state'] || result['status'] || result['annotation']).to_s.downcase.strip
    return 'in library' if %w[in_library library present already].include?(raw) || result['in_library']
    return 'queued' if %w[queued already_queued active].include?(raw) || result['queued']
    return 'tombstoned' if %w[tombstoned deleted].include?(raw) || result['tombstoned']
    return nil if raw.empty?
    sanitize(raw.tr('_', ' '), 30)
  end

  # "1. Title — Channel (3:07, 1.2M views) [in library]"
  def self.result_line(result, index)
    line = "#{index + 1}. #{result_title(result)}"
    channel = result_channel(result)
    line += " — #{channel}" unless channel.empty?
    meta = []
    dur = fmt_duration(result['duration'])
    meta << dur if dur
    views = fmt_views(result['view_count'] || result['views'])
    meta << "#{views} views" if views
    line += " (#{meta.join(', ')})" unless meta.empty?
    state = result_state(result)
    line += " [#{state}]" if state
    sanitize(line, 220)
  end

  def self.format_list_lines(header, results)
    lines = [sanitize(header, 220)]
    results.each_with_index { |r, i| lines << result_line(r, i) }
    lines << ':yt <n> for link (expires 5m)'
    lines
  end

  def self.extract_list(data, *keys)
    return data if data.is_a?(Array)
    return [] unless data.is_a?(Hash)
    keys.each do |k|
      return data[k] if data[k].is_a?(Array)
    end
    []
  end

  def self.error_text(code, data)
    err = data.is_a?(Hash) && data['error'] ? sanitize(data['error'], 160) : nil
    return "pond rate-limited (429)#{err ? ": #{err}" : ' — wait a bit'}" if code == 429
    return err if err
    code.to_i.zero? ? 'pond unreachable' : "http #{code}"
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
    http.read_timeout = 50 # yt-dlp-backed search/channel lookups are slow
    req = method == :post ? Net::HTTP::Post.new(uri.request_uri) : Net::HTTP::Get.new(uri.request_uri)
    req['Authorization'] = "Bearer #{pond_token}"
    req['User-Agent'] = '[0] tcpbot / yt'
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
    puts "[YouTube] #{method} #{path} failed: #{e.class}"
    [0, nil]
  end

  # ---------- state (rate limits, last list per authname) ----------

  def self.reset_state!
    STATE[:mutex].synchronize do
      STATE[:lists] = {}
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

  def self.remember_list(authname, kind, label, results)
    STATE[:mutex].synchronize do
      STATE[:lists][authname.to_s.downcase] =
        { at: Time.now.to_f, kind: kind, label: label, results: results }
    end
  end

  # returns entry or nil; expired entries are dropped, never guessed
  def self.recall_list(authname)
    STATE[:mutex].synchronize do
      entry = STATE[:lists][authname.to_s.downcase]
      return nil if entry.nil?
      if Time.now.to_f - entry[:at] > LIST_TTL
        STATE[:lists].delete(authname.to_s.downcase)
        return nil
      end
      entry
    end
  end

  def self.age_list!(authname, secs) # test hook
    STATE[:mutex].synchronize do
      entry = STATE[:lists][authname.to_s.downcase]
      entry[:at] -= secs if entry
    end
  end

  # ---------- handlers (acl 10) ----------

  def yt_usage(m)
    reply(m, '▶ yt: usage :yt <query> search · :yt <n> link from last list · ' \
             ':yt.channel <@handle|UC-id|url|name> channel videos')
  end

  def yt_channel_usage(m)
    reply(m, '▶ yt: usage :yt.channel <@handle|UC-id|url|name>')
  end

  def yt_link_usage(m)
    reply(m, '▶ yt: usage :yt.link <n> (n from your last :yt search/channel list)')
  end

  # bare number = link from caller's last list; anything else searches
  def yt_arg(m, arg)
    a = arg.to_s.strip
    return yt_usage(m) if a.empty?
    return link_by_number(m, a.to_i) if a.match?(/\A\d+\z/)
    return unless guard(m)
    run(m) do
      code, data = self.class.http_call(:get, '/api/search',
                                        { 'q' => a, 'source' => 'youtube', 'limit' => SEARCH_LIMIT })
      results = self.class.extract_list(data, 'results', 'items')
                     .select { |r| r.is_a?(Hash) }.first(SEARCH_LIMIT)
      if code != 200 && results.empty?
        next reply(m, "▶ yt: search failed: #{self.class.error_text(code, data)}")
      end
      if results.empty?
        next reply(m, "▶ yt: no youtube results for '#{self.class.sanitize(a, 80)}'")
      end
      self.class.remember_list(authname(m), :search, a, results)
      header = "▶ yt search '#{self.class.sanitize(a, 80)}' — " \
               "#{results.length} result#{results.length == 1 ? '' : 's'}"
      deliver_list(m, header, results)
    end
  end

  def yt_channel(m, arg)
    a = arg.to_s.strip
    return yt_channel_usage(m) if a.empty?
    return unless guard(m)
    run(m) do
      code, data = self.class.http_call(:get, '/api/yt/channel',
                                        { 'channel' => a, 'limit' => SEARCH_LIMIT })
      results = self.class.extract_list(data, 'results', 'items', 'videos')
                     .select { |r| r.is_a?(Hash) }.first(SEARCH_LIMIT)
      if code != 200 && results.empty?
        next reply(m, "▶ yt: channel lookup failed: #{self.class.error_text(code, data)}")
      end
      channel = data.is_a?(Hash) && data['channel'].is_a?(Hash) ? data['channel'] : {}
      name = self.class.sanitize(channel['name'] || channel['title'], 80)
      name = self.class.sanitize(a, 80) if name.empty?
      if results.empty?
        next reply(m, "▶ yt: no videos found for channel '#{name}'")
      end
      self.class.remember_list(authname(m), :channel, name, results)
      header = "▶ yt channel #{name} — #{results.length} video#{results.length == 1 ? '' : 's'}"
      url = channel['url'].to_s.strip
      header += " · #{url}" if url.match?(%r{\Ahttps?://\S+\z}i)
      deliver_list(m, header, results)
    end
  end

  def yt_link(m, arg)
    a = arg.to_s.strip
    return yt_link_usage(m) unless a.match?(/\A\d+\z/)
    link_by_number(m, a.to_i)
  end

  private

  def authname(m)
    name = m.user.authname.to_s.strip
    name = m.user.nick.to_s.strip if name.empty?
    name
  rescue StandardError
    m.user.nick.to_s
  end

  # configured + rate-limit gate; acl already enforced by wrapper.
  # link/usage are local-only and skip this entirely.
  def guard(m)
    unless self.class.configured?
      reply(m, '▶ yt: not configured (POND_MACHINE_TOKEN unset on tcpbot)')
      return false
    end
    unless self.class.rate_ok?(:search, m.user.nick)
      reply(m, "▶ yt: rate limit (#{RATE_LIMITS[:search]}/min) — wait a bit")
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

  # one privmsg per line, paced in groups like MusicPond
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

  # first INLINE_RESULTS inline; longer lists also dpaste in full
  # (PasteMaker via reply_or_paste's paste backend) and say so.
  # numbering in state covers every result either way.
  def deliver_list(m, header, results)
    lines = self.class.format_list_lines(header, results)
    if results.length <= INLINE_RESULTS
      reply_lines(m, lines)
      return
    end
    inline = lines.first(1 + INLINE_RESULTS) # header + first 8
    link = paste_text(lines.join("\n"), self.class.sanitize(header, 80))
    inline << if link
                "… #{results.length - INLINE_RESULTS} more — full list: #{link} · :yt <n> works for all #{results.length} (expires 5m)"
              else
                "… #{results.length - INLINE_RESULTS} more (paste failed) · :yt <n> works for all #{results.length} (expires 5m)"
              end
    reply_lines(m, inline)
  end

  def paste_text(text, title)
    return self.class.paste_client.call(text, title) if self.class.paste_client
    paste(text, title) # Util::PasteMaker (dpaste, ix.io fallback)
  rescue StandardError
    nil
  end

  def link_by_number(m, n)
    entry = self.class.recall_list(authname(m))
    if entry.nil?
      return reply(m, '▶ yt: no live list (expired or none) — :yt <query> or :yt.channel <channel> first, then :yt <n>')
    end
    result = entry[:results][n - 1] if n >= 1
    if result.nil?
      return reply(m, "▶ yt: pick 1-#{entry[:results].length} from your last list")
    end
    url = self.class.result_url(result)
    if url.nil?
      return reply(m, "▶ yt: no url for result #{n} (#{self.class.result_title(result)})")
    end
    channel = self.class.result_channel(result)
    line = "▶ #{self.class.result_title(result)}"
    line += " — #{channel}" unless channel.empty?
    line += " · #{url}"
    reply(m, line)
  end
end

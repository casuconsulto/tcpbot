# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util'
require_relative '../classes/PluginBase'
require 'net/http'
require 'json'
require 'uri'

# Music — :music.* la.playa control + synced lyrics (docs/music.md).
#
# Replaces NowPlaying (:np removed, oz dec 16 2026: np becomes
# :music.now / :music.np). Read-only commands are public; anything
# that moves playback or toggles lyrics is acl 50 (nickserv-identified
# + acl row; today that is oz only). No approval card (oz dec 17
# 2026 14:28 cst: "music requests no approval relay api same
# daemon"): control goes through tcpbot's own relay credential,
# which the player api tags origin=remote via=tcpbot +
# requested_by=<nick>, so the desktop daemon executes it ungated
# and the entry fields are the audit record. acl 50 is the gate;
# a per-nick rate limit (20 control/min) bounds a borrowed nick.
# See docs/music.md auth model.
#
# Key: LAPLAYA_TCPBOT_KEY from ENV or tcpbot .env (same value as
# the player api's PLAYER_TCPBOT_KEY; NOT the mcp command key,
# never oz's token). Never logged. Unset -> control commands reply
# named not-configured; read-only and lyrics keep working.
class Music < PluginBase
  API_BASE = 'https://api.casuconsulto.click/player'
  TUNES_BASE = 'https://tunes.casuconsulto.click'
  LRCLIB_URL = 'https://lrclib.net/api/get'
  PLS_URL = "#{API_BASE}/radio.pls"
  STREAM_URL = "#{API_BASE}/radio.mp3"
  CONTROL_ACL = 50
  # per-nick control rate limit: with no approval card, this plus
  # acl 50 is what bounds playback spam (oz dec 17 2026).
  CONTROL_RATE_LIMIT = 20
  CONTROL_RATE_WINDOW = 60.0
  LIBRARY_TTL = 600
  SEARCH_TTL = 600
  SEARCH_LIMIT = 25

  # State survives hot-reload (constant + ||=; reload re-evaluates this
  # file but must not orphan the lyrics thread or drop the cache).
  STATE = {} unless const_defined?(:STATE, false)
  STATE[:mutex] ||= Mutex.new
  STATE[:lyrics] ||= { enabled: false, channel: nil, bot: nil, thread: nil,
                       track_key: nil, scheduler: nil, announced_key: nil,
                       last_now: nil, last_fetch_at: 0.0 }
  STATE[:lyrics_cache] ||= {}
  STATE[:library] ||= { at: 0.0, tracks: nil }
  STATE[:searches] ||= {}
  STATE[:control_hits] ||= {}

  # :np is gone; drop its stale help entries so :help stops
  # advertising it after hot-reload (@@commands is process-global).
  begin
    cmds = Util::PluginHelper.class_variable_get(:@@commands)
    cmds.delete('np')
    cmds.delete('np.link')
  rescue StandardError
    nil
  end

  cmd 'music', desc: ':music - la.playa control + lyrics; :help music lists subcommands', method: :music_help
  subcmd 'music', 'now', desc: ':music.now - now playing with position/queue state', method: :music_now
  subcmd 'music', 'np', desc: ':music.np - now playing with listen link', method: :music_np
  subcmd 'music', 'search <query>', desc: ':music.search <q> - search library, numbered results', method: :music_search
  subcmd 'music', 'playlists', desc: ':music.playlists - list playlists with track counts', method: :music_playlists
  subcmd 'music', 'pls', desc: ':music.pls - radio pls (stream mode: follows oz)', method: :music_pls
  subcmd 'music', 'radio', desc: ':music.radio - radio pls (stream mode: follows oz)', method: :music_pls
  subcmd 'music', 'lyrics', desc: ':music.lyrics - lyrics engine status', method: :music_lyrics_status
  subcmd 'music', 'lyrics.status', desc: ':music.lyrics.status - lyrics engine status', method: :music_lyrics_status
  subcmd 'music', 'help', desc: ':music.help - list music subcommands', method: :music_help

  subcmd 'music', 'play', desc: ':music.play - resume playback (acl 50)', method: :music_play, acl: CONTROL_ACL
  subcmd 'music', 'play <n|query>', desc: ':music.play <n|query> - play one song now, direct mode (acl 50)', method: :music_play_track, acl: CONTROL_ACL
  subcmd 'music', 'pause', desc: ':music.pause - pause playback (acl 50)', method: :music_pause, acl: CONTROL_ACL
  subcmd 'music', 'toggle', desc: ':music.toggle - play/pause toggle (acl 50)', method: :music_toggle, acl: CONTROL_ACL
  subcmd 'music', 'stop', desc: ':music.stop - stop playback (acl 50)', method: :music_stop, acl: CONTROL_ACL
  subcmd 'music', 'next', desc: ':music.next - next track (acl 50)', method: :music_next, acl: CONTROL_ACL
  subcmd 'music', 'skip', desc: ':music.skip - skip track (acl 50)', method: :music_next, acl: CONTROL_ACL
  subcmd 'music', 'start <n|query>', desc: ':music.start <n|query> - start song/playlist on station (acl 50)', method: :music_start, acl: CONTROL_ACL
  subcmd 'music', 'prev', desc: ':music.prev - previous track (acl 50)', method: :music_prev, acl: CONTROL_ACL
  subcmd 'music', 'queue <n|query>', desc: ':music.queue <n|query> - append song to queue (acl 50)', method: :music_queue, acl: CONTROL_ACL
  subcmd 'music', 'queue.next <n|query>', desc: ':music.queue.next <n|query> - play song next (acl 50)', method: :music_queue_next, acl: CONTROL_ACL
  subcmd 'music', 'playlist <name>', desc: ':music.playlist <name> - start a playlist (acl 50)', method: :music_playlist, acl: CONTROL_ACL
  subcmd 'music', 'volume <0-100>', desc: ':music.volume <0-100> - set volume (acl 50)', method: :music_volume, acl: CONTROL_ACL
  subcmd 'music', 'mute', desc: ':music.mute [on|off] - mute toggle/set (acl 50)', method: :music_mute, acl: CONTROL_ACL
  subcmd 'music', 'mute <on|off>', desc: ':music.mute [on|off] - mute toggle/set (acl 50)', method: :music_mute, acl: CONTROL_ACL
  subcmd 'music', 'shuffle', desc: ':music.shuffle [on|off] - shuffle toggle/set (acl 50)', method: :music_shuffle, acl: CONTROL_ACL
  subcmd 'music', 'shuffle <on|off>', desc: ':music.shuffle [on|off] - shuffle toggle/set (acl 50)', method: :music_shuffle, acl: CONTROL_ACL
  subcmd 'music', 'repeat', desc: ':music.repeat [off|all|one] - repeat cycle/set (acl 50)', method: :music_repeat, acl: CONTROL_ACL
  subcmd 'music', 'repeat <mode>', desc: ':music.repeat [off|all|one] - repeat cycle/set (acl 50)', method: :music_repeat, acl: CONTROL_ACL
  subcmd 'music', 'seek <+30|-30|1:23>', desc: ':music.seek <+30|-30|83|1:23> - seek relative/absolute (acl 50)', method: :music_seek, acl: CONTROL_ACL
  subcmd 'music', 'lyrics.on', desc: ':music.lyrics.on - synced lyrics in this channel (acl 50)', method: :music_lyrics_on, acl: CONTROL_ACL
  subcmd 'music', 'lyrics.off', desc: ':music.lyrics.off - stop synced lyrics (acl 50)', method: :music_lyrics_off, acl: CONTROL_ACL

  # ---------- pure helpers (unit-tested in test_music.rb) ----------

  def self.fmt_time(secs)
    s = secs.to_f.round
    s = 0 if s.negative?
    format('%d:%02d', s / 60, s % 60)
  end

  # Stream mode: station = primary session (desktop-daemon). Its
  # poll_seen stays fresh while top-level heartbeat goes stale, so
  # top-level stale/is_playing must not mask a playing station
  # (oz dec 17 2026: :music.np nothing playing in stream mode).
  def self.effective_now(data)
    return data unless data.is_a?(Hash)
    sessions = data['sessions']
    return data unless sessions.is_a?(Array)
    primary = sessions.find { |s| s.is_a?(Hash) && s['session_id'] == data['primary_session_id'] }
    primary ||= sessions.find { |s| s.is_a?(Hash) && !s['stale'] }
    return data if primary.nil? || primary['stale']
    np = primary['now_playing']
    return data unless np.is_a?(Hash) && !np['track_id'].to_s.empty?
    eff = data.dup
    eff['stream'] = true
    eff['stale'] = false
    eff['is_playing'] = !!np['is_playing']
    eff['position_known'] = !data['stale']
    track = data['track']
    unless track.is_a?(Hash) && track['track_id'] == np['track_id']
      eff['track'] = { 'track_id' => np['track_id'], 'title' => np['track_id'].to_s, 'artist' => '' }
      eff['position_known'] = false
    end
    eff
  end

  # Honest now-playing line; explicit command, so paused/nothing get
  # an answer instead of old :np silence. nil only on bad shape.
  def self.format_now(raw, with_link)
    return '♪ music: player unreachable' unless raw.is_a?(Hash)
    data = effective_now(raw)
    track = data['track']
    unless track.is_a?(Hash) && !track['title'].to_s.strip.empty?
      return '♪ music: nothing playing'
    end
    title = track['title'].to_s.strip
    artist = track['artist'].to_s.strip
    return '♪ music: nothing playing (player stale)' if data['stale']

    state = data['is_playing'] ? 'playing' : 'paused'
    line = "♪ #{state}#{data['stream'] ? ' (radio)' : ''}: #{title}"
    line += " - #{artist}" unless artist.empty?
    if data['position_known'] != false && data['duration'].to_f.positive?
      line += " [#{fmt_time(data['position'])}/#{fmt_time(data['duration'])}]"
    end
    if data['queue_total'].to_i.positive?
      line += " queue #{data['queue_position'].to_i + 1}/#{data['queue_total'].to_i}"
    end
    line += ' shuffle' if data['shuffle']
    rep = data['repeat'].to_s
    line += " repeat:#{rep}" unless rep.empty? || rep == 'off'
    if with_link
      link = (track['short_url'] || track['listen_url']).to_s.strip
      unless link.empty?
        link = TUNES_BASE + link if link.start_with?('/')
        line += " | #{link}"
      end
    end
    line
  end

  def self.normalize(str)
    str.to_s.downcase.gsub(/[^a-z0-9]+/, ' ').strip
  end

  def self.search_score(track, query)
    q = normalize(query)
    return 0 if q.empty?
    title = normalize(track['title'])
    artist = normalize(track['artist'])
    album = normalize(track['album'])
    return 100 if title == q
    return 90 if "#{artist} #{title}" == q || "#{title} #{artist}" == q
    return 80 if title.start_with?(q)
    return 60 if title.include?(q)
    return 50 if artist == q
    return 40 if artist.include?(q)
    return 35 if !album.empty? && album.include?(q)
    tokens = q.split
    hay = "#{title} #{artist} #{album}"
    hits = tokens.count { |t| hay.include?(t) }
    return 30 if hits == tokens.length
    (20.0 * hits / tokens.length).round
  end

  def self.rank_search(tracks, query, limit = SEARCH_LIMIT)
    tracks.map { |t| [search_score(t, query), t] }
          .select { |score, _| score.positive? }
          .sort_by { |score, t| [-score, t['title'].to_s.downcase] }
          .first(limit)
          .map { |_, t| t }
  end

  def self.format_track(track)
    artist = track['artist'].to_s.strip
    artist.empty? ? track['title'].to_s : "#{track['title']} - #{artist}"
  end

  # volume arg: 0-100 percent or 0.0-1.0 fraction -> level 0..1, nil bad.
  def self.parse_volume(arg)
    v = Float(arg.to_s.strip)
    v /= 100.0 if v > 1.0
    return nil if v.negative? || v > 1.0
    v.round(3)
  rescue ArgumentError, TypeError
    nil
  end

  # seek arg -> {seconds:} relative or {position:} absolute, nil bad.
  def self.parse_seek(arg)
    a = arg.to_s.strip
    if a =~ /\A([+-])(\d+(?:\.\d+)?)\z/
      { 'seconds' => (Regexp.last_match(1) == '-' ? -1 : 1) * Regexp.last_match(2).to_f }
    elsif a =~ /\A(\d+):([0-5]?\d)\z/
      { 'position' => Regexp.last_match(1).to_i * 60 + Regexp.last_match(2).to_i }
    elsif a =~ /\A\d+(?:\.\d+)?\z/
      { 'position' => a.to_f }
    end
  end

  def self.parse_on_off(arg)
    case arg.to_s.strip.downcase
    when 'on', 'true', 'yes', '1' then true
    when 'off', 'false', 'no', '0' then false
    end
  end

  # Command payloads, exactly the player api arg shapes
  # (api/player/_command.js). requested_by carries the caller's
  # nick for the api's audit fields (via=tcpbot is minted api-side
  # from the credential, never claimed here).
  def self.build_payload(cmd, args = {}, requested_by: nil)
    payload = { 'cmd' => cmd }.merge(args)
    nick = requested_by.to_s.strip
    payload['requested_by'] = nick unless nick.empty?
    payload
  end

  # Per-nick control rate limit (sliding window). Records the hit
  # and returns true when allowed; false = over limit, nothing
  # recorded. Clock/store injectable for tests. Thread-safe via
  # STATE mutex (cinch handlers + hot-reload share STATE).
  def self.control_allowed?(nick, now: Time.now.to_f,
                            store: STATE[:control_hits],
                            limit: CONTROL_RATE_LIMIT,
                            window: CONTROL_RATE_WINDOW)
    key = nick.to_s.downcase
    STATE[:mutex].synchronize do
      hits = (store[key] ||= []).reject { |t| now - t >= window }
      if hits.length >= limit
        store[key] = hits
        false
      else
        hits << now
        store[key] = hits
        true
      end
    end
  end

  # Audit line per successful mutation (nick, cmd, track) — the
  # tcpbot-side half of the no-card audit trail. No key, ever.
  # Single line: nick/title flattened and capped.
  def self.audit_line(nick, cmd, args = {})
    track = args['title'] || args['name'] || args['track_id'] ||
            args['playlist_id']
    line = "[Music] control nick=#{nick.to_s.gsub(/\s+/, '_')[0, 64]} " \
           "cmd=#{cmd}"
    line += " track=#{track.to_s.gsub(/[\r\n]+/, ' ')[0, 200]}" if track
    line
  end

  def self.playlist_match(playlists, query)
    q = query.to_s.strip.downcase
    return nil if q.empty?
    exact = playlists.find { |p| p['id'].to_s.downcase == q || p['name'].to_s.downcase == q }
    return [exact] if exact
    playlists.select do |p|
      p['id'].to_s.downcase.include?(q) || p['name'].to_s.downcase.include?(q)
    end
  end

  # LRC -> [{at: Float seconds, text: String}] sorted, empties dropped.
  def self.parse_lrc(text)
    return [] if text.to_s.strip.empty?
    offset = 0.0
    lines = []
    text.each_line do |raw|
      if raw =~ /\[offset:\s*([+-]?\d+)\]/i
        offset = Regexp.last_match(1).to_f / 1000.0
        next
      end
      stamps = raw.scan(/\[(\d+):(\d+(?:\.\d+)?)\]/)
      next if stamps.empty?
      body = raw.gsub(/\[[^\]]*\]/, '').strip
      next if body.empty?
      stamps.each do |min, sec|
        lines << { at: min.to_i * 60 + sec.to_f, text: body }
      end
    end
    lines.each { |l| l[:at] = [l[:at] - offset, 0.0].max }
    lines.sort_by { |l| l[:at] }
  end

  # Pure line scheduler: feed playback position, get line to post or
  # nil. Flood-safe (min interval, latest-due-only), seek-aware,
  # dedupe by index. Clock injectable for tests.
  class LyricsScheduler
    LEAD = 0.35        # post slightly early: poll + irc latency
    MIN_INTERVAL = 1.0 # flood floor between lyric lines
    SEEK_JUMP = 2.5    # position delta vs wall clock = seek

    attr_reader :lines

    def initialize(lines, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @lines = lines
      @clock = clock
      @cursor = 0          # next line index to consider
      @last_posted_at = -Float::INFINITY
      @last_position = nil
      @last_seen_at = nil
      @last_posted_index = -1
    end

    def empty?
      @lines.empty?
    end

    # Join mid-track: skip already-sung lines without posting them.
    def prime(position)
      pos = position.to_f
      @cursor = @lines.index { |l| l[:at] > pos + LEAD } || @lines.length
      @last_posted_index = @cursor - 1
      @last_position = pos
      @last_seen_at = @clock.call
      @pending = nil
      self
    end

    # position: seconds into track; playing: bool.
    # Returns text to post now, or nil.
    def advance(position, playing)
      now = @clock.call
      pos = position.to_f
      detect_seek(pos, playing, now)
      @last_position = pos
      @last_seen_at = now
      return nil unless playing

      due = nil
      while @cursor < @lines.length && @lines[@cursor][:at] <= pos + LEAD
        due = @cursor
        @cursor += 1
      end
      return nil if due.nil? || due == @last_posted_index
      # Flood floor: hold the latest due line until interval passes.
      # It stays pending via @pending so a fast verse loses stale
      # intermediates but not the current line.
      if now - @last_posted_at < MIN_INTERVAL
        @pending = due
        return nil
      end
      post(due, now)
    end

    # Call on ticks where position may not have advanced (pause end,
    # interval expiry) to flush a held line if still current.
    def flush(position, playing)
      return nil unless playing && @pending
      now = @clock.call
      return nil if now - @last_posted_at < MIN_INTERVAL
      idx = @pending
      @pending = nil
      # Stale if a later line is already due; advance() will take it.
      nxt = @lines[idx + 1]
      return nil if nxt && nxt[:at] <= position.to_f + LEAD
      post(idx, now)
    end

    private

    def post(idx, now)
      @pending = nil
      @last_posted_index = idx
      @last_posted_at = now
      @lines[idx][:text]
    end

    def detect_seek(pos, playing, now)
      return if @last_position.nil? || @last_seen_at.nil?
      expected = @last_position + (playing ? (now - @last_seen_at) : 0.0)
      return if (pos - expected).abs <= SEEK_JUMP
      # Seek: cursor to first line after new position; skipped lines
      # are never dumped. Seeking back re-sings from there.
      @cursor = @lines.index { |l| l[:at] > pos + LEAD } || @lines.length
      @pending = nil
      @last_posted_index = @cursor - 1
    end
  end

  # LRCLIB lookup attempts, in order (pond swap fallback included).
  def self.lrclib_attempts(title, artist, duration)
    attempts = [[artist, title]]
    if title.to_s.include?(' - ')
      a, t = title.split(' - ', 2).map(&:strip)
      attempts << [a, t] unless a.empty? || t.empty?
    end
    attempts << [title, artist]
    attempts.uniq.map do |a, t|
      { 'artist_name' => a.to_s, 'track_name' => t.to_s,
        'duration' => (duration.to_f.positive? ? duration.to_f.round : nil) }
    end
  end

  # ---------- http ----------

  def self.http_json(uri, timeout: 10)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = 5
    http.read_timeout = timeout
    res = http.get(uri.request_uri, 'User-Agent' => '[0] tcpbot / music',
                                    'Accept' => 'application/json')
    return nil unless res.is_a?(Net::HTTPSuccess)
    JSON.parse(res.body)
  rescue StandardError => e
    puts "[Music] GET #{uri.host}#{uri.path} failed: #{e.class}"
    nil
  end

  def self.fetch_now
    data = http_json(URI("#{API_BASE}/now"))
    eff = effective_now(data)
    # stream track rotated past top-level metadata: resolve title
    if eff.is_a?(Hash) && eff['stream'] && eff['track'].is_a?(Hash) &&
       eff['track']['title'] == eff['track']['track_id']
      lib = library
      entry = lib&.find { |t| t['id'].to_s == eff['track']['track_id'].to_s }
      if entry
        eff = eff.dup
        eff['track'] = eff['track'].merge('title' => entry['title'].to_s,
                                          'artist' => entry['artist'].to_s,
                                          'short_url' => entry['short_url'],
                                          'listen_url' => entry['listen_url'])
      end
    end
    eff
  end

  # tcpbot's own relay credential (api env PLAYER_TCPBOT_KEY).
  # Deliberately not LAPLAYA_COMMAND_KEY: that key is the mcp
  # surface and its entries get approval-carded.
  def self.tcpbot_key(env = ENV,
                      env_file: File.expand_path('../.env', __dir__))
    key = env['LAPLAYA_TCPBOT_KEY'].to_s.strip
    return key unless key.empty?
    if File.exist?(env_file)
      File.foreach(env_file) do |line|
        k, v = line.strip.split('=', 2)
        if k == 'LAPLAYA_TCPBOT_KEY' && v
          return v.strip.gsub(/\A["']|["']\z/, '')
        end
      end
    end
    ''
  rescue StandardError
    ''
  end

  # Returns [:ok, detail] / [:unconfigured, nil] / [:error, message].
  def self.send_command(payload, key: tcpbot_key)
    return [:unconfigured, nil] if key.to_s.empty?
    uri = URI("#{API_BASE}/command")
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true
    http.open_timeout = 5
    http.read_timeout = 10
    req = Net::HTTP::Post.new(uri.request_uri)
    req['Content-Type'] = 'application/json'
    req['Authorization'] = "Bearer #{key}"
    req['User-Agent'] = '[0] tcpbot / music'
    req.body = JSON.generate(payload)
    res = http.request(req)
    body = begin
      JSON.parse(res.body)
    rescue StandardError
      {}
    end
    return [:ok, body] if res.is_a?(Net::HTTPSuccess) && body['ok'] != false
    err = body['error'].to_s
    err = "http #{res.code}" if err.empty?
    err = 'tcpbot key rejected (401)' if res.code.to_i == 401
    [:error, err]
  rescue StandardError => e
    [:error, e.class.to_s]
  end

  def self.library
    STATE[:mutex].synchronize do
      cache = STATE[:library]
      return cache[:tracks] if cache[:tracks] && (Time.now.to_f - cache[:at]) < LIBRARY_TTL
    end
    data = http_json(URI("#{API_BASE}/library"), timeout: 20)
    tracks = data.is_a?(Array) ? data : nil
    if tracks
      STATE[:mutex].synchronize { STATE[:library] = { at: Time.now.to_f, tracks: tracks } }
    end
    tracks
  end

  # Synced LRC text for a track, or nil. Cached incl. negatives.
  def self.fetch_synced_lyrics(track, duration)
    key = (track['track_id'] || track['id'] || "#{track['title']}|#{track['artist']}").to_s
    STATE[:mutex].synchronize do
      return STATE[:lyrics_cache][key] if STATE[:lyrics_cache].key?(key)
    end
    lrc = nil
    # In-library synced lyrics first if cache is warm (suno tracks).
    STATE[:mutex].synchronize do
      lib = STATE[:library][:tracks]
      if lib
        entry = lib.find { |t| t['id'].to_s == key }
        lrc = entry['synced_lyrics'] if entry && !entry['synced_lyrics'].to_s.strip.empty?
      end
    end
    if lrc.nil?
      lrclib_attempts(track['title'].to_s, track['artist'].to_s, duration).each do |params|
        uri = URI(LRCLIB_URL)
        uri.query = URI.encode_www_form(params.reject { |_, v| v.nil? })
        data = http_json(uri)
        next unless data.is_a?(Hash)
        synced = data['syncedLyrics'].to_s
        unless synced.strip.empty?
          lrc = synced
          break
        end
      end
    end
    STATE[:mutex].synchronize do
      STATE[:lyrics_cache].clear if STATE[:lyrics_cache].size > 200
      STATE[:lyrics_cache][key] = lrc
    end
    lrc
  end

  # ---------- handlers: read-only ----------

  def music_help(m)
    m.reply("#{m.user.nick}: :music.now :music.np :music.search <q> :music.playlists " \
            ':music.pls :music.lyrics | control (acl 50): play pause next prev queue ' \
            'playlist volume shuffle repeat seek lyrics.on/off | pond (acl 10+): ' \
            ':music.pond :music.pond.search <q> :music.add <string> | :help music')
  end

  def music_now(m)
    m.reply(self.class.format_now(self.class.fetch_now, false))
  end

  def music_np(m)
    m.reply(self.class.format_now(self.class.fetch_now, true))
  end

  def music_pls(m)
    m.reply("♪ radio (stream mode, follows oz): #{PLS_URL} | stream: #{STREAM_URL}")
  end

  def music_search(m, query)
    results = search_library(query.to_s)
    return m.reply('♪ music: library unreachable') if results.nil?
    return m.reply("♪ music: no matches for '#{query}'") if results.empty?
    remember_search(m, results)
    reply_results(m, results)
  end

  def music_playlists(m)
    data = self.class.http_json(URI("#{API_BASE}/playlists"))
    lists = data.is_a?(Hash) ? data['playlists'] : nil
    return m.reply('♪ music: playlists unreachable') unless lists.is_a?(Array)
    top = lists.sort_by { |p| -p['track_count'].to_i }.first(14)
    parts = top.map { |p| "#{p['name']} (#{p['track_count']})" }
    line = "♪ playlists: #{parts.join(' · ')}"
    line += " · +#{lists.length - top.length} more (play by name)" if lists.length > top.length
    m.reply(line[0, 450])
  end

  def music_lyrics_status(m)
    st = STATE[:lyrics]
    unless st[:enabled]
      return m.reply('♪ lyrics: off (:music.lyrics.on, acl 50)')
    end
    sched = st[:scheduler]
    detail = sched && !sched.empty? ? "synced, #{sched.lines.length} lines" : 'no synced lyrics for current track'
    m.reply("♪ lyrics: on in #{st[:channel]} (#{detail})")
  end

  # ---------- handlers: control (acl 50 via registration) ----------

  def music_play(m)
    control(m, 'play', 'resume')
  end

  def music_pause(m)
    control(m, 'pause')
  end

  def music_toggle(m)
    control(m, 'toggle')
  end

  def music_stop(m)
    control(m, 'stop')
  end

  def music_next(m)
    control(m, 'next')
  end

  def music_prev(m)
    control(m, 'prev')
  end

  # start = playlist by name if it matches one, else song now.
  def music_start(m, arg)
    data = self.class.http_json(URI("#{API_BASE}/playlists"))
    lists = data.is_a?(Hash) ? data['playlists'] : nil
    matches = lists.is_a?(Array) ? self.class.playlist_match(lists, arg.to_s) : nil
    return music_playlist(m, arg) if matches && matches.length == 1
    music_play_track(m, arg)
  end

  def music_play_track(m, arg)
    with_track(m, arg) do |track|
      control(m, 'play-track',
              "play #{self.class.format_track(track)}",
              'track_id' => track['id'].to_s, 'title' => track['title'].to_s)
    end
  end

  def music_queue(m, arg)
    queue_track(m, arg, false)
  end

  def music_queue_next(m, arg)
    queue_track(m, arg, true)
  end

  def music_playlist(m, arg)
    data = self.class.http_json(URI("#{API_BASE}/playlists"))
    lists = data.is_a?(Hash) ? data['playlists'] : nil
    return m.reply('♪ music: playlists unreachable') unless lists.is_a?(Array)
    matches = self.class.playlist_match(lists, arg.to_s)
    return m.reply("♪ music: no playlist matching '#{arg}' (:music.playlists)") if matches.nil? || matches.empty?
    if matches.length > 1
      names = matches.first(6).map { |p| p['name'] }.join(' · ')
      return m.reply("♪ music: '#{arg}' matches #{matches.length}: #{names} — be specific")
    end
    pl = matches.first
    return m.reply(rate_limited_msg) unless self.class.control_allowed?(m.user.nick)
    args = { 'playlist_id' => pl['id'].to_s, 'name' => pl['name'].to_s }
    status, detail = self.class.send_command(
      self.class.build_payload('playlist', args, requested_by: m.user.nick)
    )
    case status
    when :ok
      puts self.class.audit_line(m.user.nick, 'playlist', args)
      m.reply("♪ playlist sent: #{pl['name']}")
    when :unconfigured
      m.reply(unconfigured_msg)
    else
      if detail.to_s.include?('unknown command')
        m.reply('♪ music: playlist start not live on player api yet (needs cmd:playlist — docs/music.md)')
      else
        m.reply("♪ music: playlist failed: #{detail}")
      end
    end
  end

  def music_volume(m, arg)
    level = self.class.parse_volume(arg)
    return m.reply('♪ music: volume wants 0-100') if level.nil?
    control(m, 'volume', "volume #{(level * 100).round}", 'level' => level)
  end

  def music_mute(m, arg = nil)
    on_off_control(m, 'mute', 'muted', arg)
  end

  def music_shuffle(m, arg = nil)
    on_off_control(m, 'shuffle', 'on', arg)
  end

  def music_repeat(m, arg = nil)
    mode = arg.to_s.strip.downcase
    if mode.empty?
      control(m, 'repeat', 'repeat cycle')
    elsif %w[off all one].include?(mode)
      control(m, 'repeat', "repeat #{mode}", 'mode' => mode)
    else
      m.reply('♪ music: repeat wants off|all|one')
    end
  end

  def music_seek(m, arg)
    parsed = self.class.parse_seek(arg)
    return m.reply('♪ music: seek wants +30, -30, 83 or 1:23') if parsed.nil?
    control(m, 'seek', "seek #{arg.to_s.strip}", parsed)
  end

  def music_lyrics_on(m)
    return m.reply('♪ lyrics: run it in a channel') unless m.channel
    st = STATE[:lyrics]
    st[:enabled] = true
    st[:channel] = m.channel.name
    st[:bot] = m.bot
    st[:track_key] = nil
    st[:announced_key] = nil
    start_lyrics_thread
    m.reply("♪ lyrics: on in #{m.channel.name} (synced lines as sung; :music.lyrics.off stops)")
  end

  def music_lyrics_off(m)
    STATE[:lyrics][:enabled] = false
    STATE[:lyrics][:scheduler] = nil
    STATE[:lyrics][:track_key] = nil
    m.reply('♪ lyrics: off')
  end

  private

  def unconfigured_msg
    '♪ music: control not configured (LAPLAYA_TCPBOT_KEY unset on tcpbot)'
  end

  def rate_limited_msg
    "♪ music: rate limited (#{CONTROL_RATE_LIMIT} control/min per nick) — slow down"
  end

  def control(m, cmd, label = cmd, args = {})
    return m.reply(rate_limited_msg) unless self.class.control_allowed?(m.user.nick)
    status, detail = self.class.send_command(
      self.class.build_payload(cmd, args, requested_by: m.user.nick)
    )
    case status
    when :ok
      puts self.class.audit_line(m.user.nick, cmd, args)
      m.reply("♪ #{label} sent")
    when :unconfigured
      m.reply(unconfigured_msg)
    else
      m.reply("♪ music: #{label} failed: #{detail}")
    end
  end

  def on_off_control(m, cmd, arg_name, arg)
    if arg.to_s.strip.empty?
      control(m, cmd, "#{cmd} toggle")
    else
      val = self.class.parse_on_off(arg)
      return m.reply("♪ music: #{cmd} wants on|off") if val.nil?
      control(m, cmd, "#{cmd} #{val ? 'on' : 'off'}", arg_name => val)
    end
  end

  def queue_track(m, arg, nxt)
    with_track(m, arg) do |track|
      label = nxt ? "queue next: #{self.class.format_track(track)}" : "queue: #{self.class.format_track(track)}"
      args = { 'track_id' => track['id'].to_s, 'title' => track['title'].to_s }
      args['next'] = true if nxt
      control(m, 'queue', label, args)
    end
  end

  def search_library(query)
    tracks = self.class.library
    return nil if tracks.nil?
    self.class.rank_search(tracks, query)
  end

  def remember_search(m, results)
    STATE[:mutex].synchronize do
      STATE[:searches][m.user.nick.downcase] = { at: Time.now.to_f, results: results }
    end
  end

  def reply_results(m, results)
    parts = results.each_with_index.map do |t, i|
      "#{i + 1}. #{self.class.format_track(t)} [#{t['id']}]"
    end
    line = "♪ #{parts.join(' | ')}"
    if line.length > 450
      url = begin
        paste(parts.join("\n"), 'music.search')
      rescue StandardError
        nil
      end
      if url
        m.reply("♪ #{parts.first(3).join(' | ')} | +#{parts.length - 3} more: #{url} (:music.play <n> or <id>)"[0, 400])
        return
      end
    end
    m.reply(line[0, 450])
  end

  # Resolve <n|query> to one track; ambiguous query replies with the
  # numbered list and sends nothing.
  def with_track(m, arg)
    a = arg.to_s.strip
    if a =~ /\A\d+\z/
      entry = STATE[:mutex].synchronize { STATE[:searches][m.user.nick.downcase] }
      if entry.nil? || (Time.now.to_f - entry[:at]) > SEARCH_TTL
        return m.reply('♪ music: no recent search — :music.search <q> first')
      end
      track = entry[:results][a.to_i - 1]
      return m.reply("♪ music: pick 1-#{entry[:results].length}") if track.nil?
      return yield(track)
    end
    if a.include?(':')
      tracks = self.class.library
      return m.reply('♪ music: library unreachable') if tracks.nil?
      track = tracks.find { |t| t['id'].to_s == a }
      return yield(track) if track
      return m.reply("♪ music: no track id '#{a}'")
    end
    results = search_library(a)
    return m.reply('♪ music: library unreachable') if results.nil?
    return m.reply("♪ music: no matches for '#{a}'") if results.empty?
    top = results.first
    second = results[1]
    clear = second.nil? ||
            self.class.search_score(top, a) >= 80 ||
            (self.class.search_score(top, a) - self.class.search_score(second, a)) >= 20
    unless clear
      remember_search(m, results)
      reply_results(m, results)
      return m.reply('♪ music: ambiguous — reply with :music.play <n> (or queue <n>)')
    end
    yield(top)
  end

  # ---------- lyrics engine thread ----------

  def start_lyrics_thread
    st = STATE[:lyrics]
    return if st[:thread]&.alive?
    st[:thread] = Thread.new { self.class.lyrics_loop }
  end

  def self.lyrics_loop
    st = STATE[:lyrics]
    while st[:enabled]
      begin
        lyrics_tick(st)
      rescue StandardError => e
        puts "[Music] lyrics tick error: #{e.class}: #{e.message}"
      end
      sleep 0.25
    end
  end

  def self.lyrics_tick(st)
    mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if mono - st[:last_fetch_at] >= 1.0
      st[:last_fetch_at] = mono
      data = fetch_now
      st[:last_now] = data if data.is_a?(Hash)
      st[:fetched_mono] = mono
      handle_track_change(st, st[:last_now]) if st[:last_now]
    end
    data = st[:last_now]
    return unless data.is_a?(Hash) && data['track'].is_a?(Hash)
    return if data['stale']
    # stream mode without fresh position: cannot sync lyrics honestly
    return if data['position_known'] == false
    sched = st[:scheduler]
    return if sched.nil? || sched.empty?
    playing = !!data['is_playing']
    position = data['position'].to_f
    position += (mono - (st[:fetched_mono] || mono)) if playing
    line = sched.advance(position, playing) || sched.flush(position, playing)
    post_lyric(st, line) if line
  end

  def self.handle_track_change(st, data)
    track = data['track']
    return unless track.is_a?(Hash)
    key = (track['track_id'] || "#{track['title']}|#{track['artist']}").to_s
    return if key == st[:track_key]
    st[:track_key] = key
    st[:scheduler] = nil
    lrc = fetch_synced_lyrics(track, data['duration'])
    lines = parse_lrc(lrc)
    st[:scheduler] = LyricsScheduler.new(lines).prime(data['position'].to_f)
    return if st[:announced_key] == key
    st[:announced_key] = key
    label = format_track(track)
    if lines.empty?
      post_lyric(st, "no synced lyrics for #{label} — staying quiet")
    else
      post_lyric(st, "lyrics: #{label} (synced, #{lines.length} lines)")
    end
  end

  def self.post_lyric(st, text)
    bot = st[:bot]
    channel = st[:channel]
    return if bot.nil? || channel.nil?
    bot.Channel(channel).send("♪ #{text.to_s.gsub(/[\r\n]+/, ' ')[0, 400]}")
  rescue StandardError => e
    puts "[Music] lyric post failed: #{e.class}"
  end
end

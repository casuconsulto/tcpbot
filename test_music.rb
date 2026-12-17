# frozen_string_literal: true
require 'minitest/autorun'
require_relative 'plugins/Music'

class TestMusic < Minitest::Test
  NOW = {
    'track' => { 'track_id' => 'yt:x', 'title' => 'BAH DAH', 'artist' => 'gmcfosho',
                 'short_url' => '/listen/0VRv2VKh/', 'listen_url' => '/listen/yt:x/' },
    'is_playing' => true, 'stale' => false, 'position' => 127.2, 'duration' => 212,
    'queue_position' => 61, 'queue_total' => 71, 'shuffle' => true, 'repeat' => 'off'
  }.freeze

  def test_format_now_playing
    line = Music.format_now(NOW, false)
    assert_includes line, 'playing: BAH DAH - gmcfosho'
    assert_includes line, '[2:07/3:32]'
    assert_includes line, 'queue 62/71'
    assert_includes line, 'shuffle'
    refute_includes line, 'repeat'
    refute_includes line, 'http'
  end

  def test_format_now_link_prefers_short_url
    assert_includes Music.format_now(NOW, true), 'https://tunes.casuconsulto.click/listen/0VRv2VKh/'
  end

  def test_format_now_paused_stale_nothing_unreachable
    assert_includes Music.format_now(NOW.merge('is_playing' => false), false), 'paused:'
    assert_includes Music.format_now(NOW.merge('stale' => true), false), 'stale'
    assert_includes Music.format_now({ 'track' => nil }, false), 'nothing playing'
    assert_includes Music.format_now(nil, false), 'unreachable'
  end

  def test_format_now_stream_mode_primary_session_overrides_stale_top
    data = NOW.merge('is_playing' => false, 'stale' => true,
                     'primary_session_id' => 'desktop-daemon',
                     'sessions' => [{ 'session_id' => 'desktop-daemon', 'stale' => false,
                                      'now_playing' => { 'track_id' => 'yt:x', 'is_playing' => true } }])
    line = Music.format_now(data, true)
    assert_includes line, 'playing (radio): BAH DAH'
    refute_includes line, '[2:07'
    assert_includes line, 'listen/0VRv2VKh'
  end

  def test_format_now_stream_rotated_track_and_idle_station
    data = NOW.merge('stale' => true, 'primary_session_id' => 'desktop-daemon',
                     'sessions' => [{ 'session_id' => 'desktop-daemon', 'stale' => false,
                                      'now_playing' => { 'track_id' => 'yt:new', 'is_playing' => true } }])
    assert_includes Music.format_now(data, false), 'playing (radio): yt:new'
    idle = NOW.merge('stale' => true, 'primary_session_id' => 'desktop-daemon',
                     'sessions' => [{ 'session_id' => 'desktop-daemon', 'stale' => true,
                                      'now_playing' => { 'track_id' => 'yt:x', 'is_playing' => true } }])
    assert_includes Music.format_now(idle, false), 'nothing playing (player stale)'
  end

  def test_search_matches_artist_and_album
    tracks = [{ 'id' => 'sc:1', 'title' => 'foo', 'artist' => 'yung innanet', 'album' => 'ri%' },
              { 'id' => 'sc:2', 'title' => 'bar', 'artist' => 'someone', 'album' => nil }]
    assert_equal ['sc:1'], Music.rank_search(tracks, 'innanet').map { |t| t['id'] }
    assert_equal ['sc:1'], Music.rank_search(tracks, 'ri').map { |t| t['id'] }
  end

  def test_parse_lrc_basic_multi_stamp_offset_metadata_empties
    lrc = <<~LRC
      [ti:Some Song]
      [ar:Some Artist]
      [offset:+500]
      [00:01.00]first line
      [00:05.50][00:20.00]chorus
      [00:10.00]
      not a lyric line
      [01:02.25]last
    LRC
    lines = Music.parse_lrc(lrc)
    assert_equal ['first line', 'chorus', 'chorus', 'last'], lines.map { |l| l[:text] }
    assert_in_delta 0.5, lines[0][:at], 0.001
    assert_in_delta 5.0, lines[1][:at], 0.001
    assert_in_delta 19.5, lines[2][:at], 0.001
    assert_in_delta 61.75, lines[3][:at], 0.001
  end

  def test_parse_lrc_nil_and_plain
    assert_equal [], Music.parse_lrc(nil)
    assert_equal [], Music.parse_lrc("plain lyrics\nno stamps")
  end

  def scheduler(lines)
    t = [1000.0]
    sched = Music::LyricsScheduler.new(lines, clock: -> { t[0] })
    [sched, t]
  end

  def test_scheduler_posts_on_crossing_and_dedupes
    lines = [{ at: 1.0, text: 'one' }, { at: 3.0, text: 'two' }, { at: 5.0, text: 'one' }]
    s, t = scheduler(lines)
    assert_nil s.advance(0.0, true)
    assert_equal 'one', s.advance(1.0, true)
    t[0] += 1.0
    assert_nil s.advance(2.0, true) # nothing due, no repost
    t[0] += 1.0
    assert_equal 'two', s.advance(3.0, true)
    t[0] += 2.0
    assert_equal 'one', s.advance(5.0, true) # chorus repeat is a new index
  end

  def test_scheduler_pause_holds
    lines = [{ at: 1.0, text: 'one' }, { at: 2.0, text: 'two' }]
    s, t = scheduler(lines)
    assert_equal 'one', s.advance(1.0, true)
    t[0] += 10.0
    assert_nil s.advance(1.5, false) # paused: position frozen
    assert_nil s.flush(1.5, false)
    t[0] += 1.0
    assert_equal 'two', s.advance(2.0, true) # resume continues
  end

  def test_scheduler_seek_forward_skips_backlog
    lines = (0..10).map { |i| { at: i * 2.0, text: "line#{i}" } }
    s, t = scheduler(lines)
    assert_equal 'line0', s.advance(0.0, true)
    t[0] += 1.0
    # jump to 15s: lines 1..7 skipped, never dumped
    assert_nil s.advance(15.0, true)
    t[0] += 1.0
    assert_equal 'line8', s.advance(16.0, true)
  end

  def test_scheduler_seek_back_resings
    lines = (0..5).map { |i| { at: i * 2.0, text: "line#{i}" } }
    s, t = scheduler(lines)
    s.prime(9.0)
    t[0] += 1.0
    assert_equal 'line5', s.advance(10.0, true)
    t[0] += 1.0
    assert_nil s.advance(2.0, true) # seek back to 2s
    t[0] += 2.0
    assert_equal 'line2', s.advance(4.0, true)
  end

  def test_scheduler_flood_floor_latest_due_only
    lines = [{ at: 0.0, text: 'a' }, { at: 0.5, text: 'b' },
             { at: 0.8, text: 'c' }, { at: 3.0, text: 'd' }]
    s, t = scheduler(lines)
    assert_equal 'a', s.advance(0.0, true)
    t[0] += 0.5
    assert_nil s.advance(0.5, true)  # b due but inside flood floor
    t[0] += 0.3
    assert_nil s.advance(0.8, true)  # c due, replaces b as pending
    t[0] += 0.3
    assert_equal 'c', s.flush(1.1, true) # latest only; b never posts
    t[0] += 2.0
    assert_equal 'd', s.advance(3.0, true)
  end

  def test_scheduler_prime_mid_track_no_dump
    lines = (0..10).map { |i| { at: i * 2.0, text: "line#{i}" } }
    s, t = scheduler(lines)
    s.prime(11.0)
    assert_nil s.advance(11.0, true)
    t[0] += 1.0
    assert_equal 'line6', s.advance(12.0, true)
  end

  def test_search_ranking
    tracks = [
      { 'id' => '1', 'title' => 'minicard', 'artist' => 'sedoyak' },
      { 'id' => '2', 'title' => 'minicard remix', 'artist' => 'someone' },
      { 'id' => '3', 'title' => 'other song', 'artist' => 'minicard fan' },
      { 'id' => '4', 'title' => 'unrelated', 'artist' => 'nobody' }
    ]
    results = Music.rank_search(tracks, 'minicard')
    assert_equal %w[1 2 3], results.map { |t| t['id'] }
    assert_equal [], Music.rank_search(tracks, 'zzzqqq')
  end

  def test_parse_volume_and_seek_and_on_off
    assert_equal 0.5, Music.parse_volume('50')
    assert_equal 0.5, Music.parse_volume('0.5')
    assert_equal 1.0, Music.parse_volume('100')
    assert_nil Music.parse_volume('101')
    assert_nil Music.parse_volume('loud')
    assert_equal({ 'seconds' => 30.0 }, Music.parse_seek('+30'))
    assert_equal({ 'seconds' => -15.0 }, Music.parse_seek('-15'))
    assert_equal({ 'position' => 83 }, Music.parse_seek('1:23'))
    assert_equal({ 'position' => 83.0 }, Music.parse_seek('83'))
    assert_nil Music.parse_seek('later')
    assert_equal true, Music.parse_on_off('on')
    assert_equal false, Music.parse_on_off('off')
    assert_nil Music.parse_on_off('maybe')
  end

  def test_payload_shapes
    assert_equal({ 'cmd' => 'next' }, Music.build_payload('next'))
    assert_equal({ 'cmd' => 'volume', 'level' => 0.5 },
                 Music.build_payload('volume', { 'level' => 0.5 }))
    assert_equal({ 'cmd' => 'queue', 'track_id' => 'sc:1', 'title' => 't', 'next' => true },
                 Music.build_payload('queue', { 'track_id' => 'sc:1', 'title' => 't', 'next' => true }))
    assert_equal({ 'cmd' => 'playlist', 'playlist_id' => 'sys:sc-mine', 'name' => 'soundcloud · mine' },
                 Music.build_payload('playlist', { 'playlist_id' => 'sys:sc-mine', 'name' => 'soundcloud · mine' }))
  end

  def test_playlist_match
    lists = [
      { 'id' => 'sys:sc-mine', 'name' => 'soundcloud · mine', 'track_count' => 627 },
      { 'id' => 'sys:sc-others', 'name' => 'soundcloud · other folks', 'track_count' => 280 },
      { 'id' => 'sys:suno', 'name' => 'suno', 'track_count' => 576 }
    ]
    assert_equal ['sys:sc-mine'], Music.playlist_match(lists, 'sys:sc-mine').map { |p| p['id'] }
    assert_equal ['sys:suno'], Music.playlist_match(lists, 'SUNO').map { |p| p['id'] }
    assert_equal 2, Music.playlist_match(lists, 'soundcloud').length
    assert_equal [], Music.playlist_match(lists, 'nope')
  end

  def test_lrclib_attempts_swap_fallback
    attempts = Music.lrclib_attempts('Queen - Don\'t Stop Me Now', 'uploader', 209)
    assert_equal 'uploader', attempts[0]['artist_name']
    assert_equal 'Queen', attempts[1]['artist_name']
    assert_equal "Don't Stop Me Now", attempts[1]['track_name']
    assert_equal 209, attempts[0]['duration']
    plain = Music.lrclib_attempts('Song', 'Artist', nil)
    assert_equal 2, plain.length
    assert_nil plain[0]['duration']
  end

  def test_tcpbot_key_absent_and_unconfigured
    no_env_file = '/nonexistent/.env'
    assert_equal '', Music.tcpbot_key({}, env_file: no_env_file)
    assert_equal 'sekrit', Music.tcpbot_key({ 'LAPLAYA_TCPBOT_KEY' => ' sekrit ' },
                                            env_file: no_env_file)
    # the old mcp command key env is deliberately not read anymore
    assert_equal '', Music.tcpbot_key({ 'LAPLAYA_COMMAND_KEY' => 'sekrit' },
                                      env_file: no_env_file)
    status, = Music.send_command({ 'cmd' => 'next' }, key: '')
    assert_equal :unconfigured, status
  end

  def test_payload_requested_by
    assert_equal({ 'cmd' => 'next', 'requested_by' => 'oz' },
                 Music.build_payload('next', {}, requested_by: 'oz'))
    assert_equal({ 'cmd' => 'queue', 'track_id' => 'sc:1', 'requested_by' => 'some[nick]' },
                 Music.build_payload('queue', { 'track_id' => 'sc:1' }, requested_by: 'some[nick]'))
    # blank/absent nick omits the field (api mints via=tcpbot itself)
    assert_equal({ 'cmd' => 'next' }, Music.build_payload('next', {}, requested_by: '  '))
    assert_equal({ 'cmd' => 'next' }, Music.build_payload('next'))
  end

  def test_control_rate_limit_per_nick_sliding_window
    store = {}
    t0 = 10_000.0
    Music::CONTROL_RATE_LIMIT.times do |i|
      assert Music.control_allowed?('Oz', now: t0 + i, store: store),
             "hit #{i + 1} within limit"
    end
    refute Music.control_allowed?('oz', now: t0 + 30, store: store),
           '21st in a minute refused (nick case-insensitive)'
    assert Music.control_allowed?('othernick', now: t0 + 30, store: store),
           'limit is per nick'
    assert Music.control_allowed?('oz', now: t0 + 61, store: store),
           'window slides: oldest hits expire'
  end

  def test_audit_line_nick_cmd_track_no_key
    line = Music.audit_line('oz', 'play-track',
                            'track_id' => 'sc:1', 'title' => "song\ntitle")
    assert_equal '[Music] control nick=oz cmd=play-track track=song title', line
    assert_equal '[Music] control nick=oz cmd=next',
                 Music.audit_line('oz', 'next')
    assert_equal '[Music] control nick=oz cmd=playlist track=suno',
                 Music.audit_line('oz', 'playlist',
                                  'playlist_id' => 'sys:suno', 'name' => 'suno')
  end

  # control handler end to end with send_command stubbed: payload
  # carries requested_by, reply is plain "sent" (no approval-card
  # wording, oz dec 17 2026), rate limit refuses before sending.
  def fake_message(nick)
    replies = []
    user = Struct.new(:nick).new(nick)
    m = Struct.new(:user, :replies) do
      def reply(text)
        replies << text
      end
    end.new(user, replies)
    [m, replies]
  end

  def with_stubbed_send(result)
    sent = []
    sc = Music.singleton_class
    sc.alias_method :__orig_send_command, :send_command
    Music.define_singleton_method(:send_command) do |payload, key: nil|
      sent << payload
      result
    end
    yield sent
  ensure
    sc.alias_method :send_command, :__orig_send_command
    sc.remove_method :__orig_send_command
  end

  def test_control_sends_requested_by_and_replies_sent
    m, replies = fake_message('replytestnick')
    with_stubbed_send([:ok, {}]) do |sent|
      Music.allocate.send(:control, m, 'next')
      assert_equal [{ 'cmd' => 'next', 'requested_by' => 'replytestnick' }], sent
    end
    assert_equal ['♪ next sent'], replies
    refute_includes replies.first, 'approval'
  end

  def test_control_rate_limited_sends_nothing
    nick = 'ratelimitednick'
    Music::CONTROL_RATE_LIMIT.times { Music.control_allowed?(nick) }
    m, replies = fake_message(nick)
    with_stubbed_send([:ok, {}]) do |sent|
      Music.allocate.send(:control, m, 'next')
      assert_empty sent
    end
    assert_includes replies.first, 'rate limited'
  end

  def test_help_entries_and_np_removed
    cmds = Util::PluginHelper.class_variable_get(:@@commands)
    %w[music music.now music.np music.search music.playlists music.pls music.radio
       music.lyrics music.lyrics.status music.play music.pause music.next music.prev
       music.queue music.queue.next music.playlist music.volume music.shuffle
       music.repeat music.seek music.lyrics.on music.lyrics.off].each do |name|
      assert cmds.key?(name), "missing help entry #{name}"
    end
    refute cmds.key?('np')
    refute cmds.key?('np.link')
  end

  def test_control_matchers_acl_gated
    # acl wrappers are named _acl_gate_<handler>_<level> by PluginBase.
    gated = Music.matchers.map { |m| m.method.to_s }.grep(/_acl_gate_/)
    refute_empty gated
    assert(gated.all? { |name| name.end_with?('_50') })
    # read-only handlers are not gated
    plain = Music.matchers.map { |m| m.method.to_s }
    assert_includes plain, 'music_now'
    assert_includes plain, 'music_search'
  end
end

# frozen_string_literal: true
# test_music_pond.rb — :music.pond + :music.add v1 (docs/music-pond.md).
# stubbed http only, no live pond. run: bundle exec ruby test_music_pond.rb
require 'minitest/autorun'
require_relative 'plugins/MusicPond'

FakeUser = Struct.new(:nick, :authname) do
  def authed?
    !authname.nil? && !authname.empty?
  end
end

class FakeMsg
  attr_reader :user, :replies
  attr_accessor :channel, :bot

  def initialize(nick: 'oz', authname: 'ozacct')
    @user = FakeUser.new(nick, authname)
    @replies = []
    @channel = nil
    @bot = nil
  end

  def reply(text)
    @replies << text.to_s
  end
end

class TestMusicPond < Minitest::Test
  RESULTS = [
    { 'id' => 'aaa', 'title' => 'First Song', 'uploader' => 'Up One',
      'duration' => 187, 'url' => 'https://youtube.com/watch?v=aaa',
      'state' => 'in_library' },
    { 'id' => 'bbb', 'title' => 'Second Song', 'uploader' => 'Up Two',
      'duration' => 65, 'url' => 'https://youtube.com/watch?v=bbb',
      'state' => 'queued' },
    { 'id' => 'ccc', 'title' => "Third\x03 Song\r\nInjected", 'uploader' => 'Up Three',
      'duration' => 9, 'url' => 'https://youtube.com/watch?v=ccc',
      'state' => 'tombstoned' }
  ].freeze

  def setup
    @old_env = ENV['POND_MACHINE_TOKEN']
    ENV['POND_MACHINE_TOKEN'] = 'test-token-not-real'
    ENV.delete('POND_API_BASE')
    MusicPond.async_enabled = false
    MusicPond.pacing_enabled = false
    MusicPond.reset_state!
    @calls = []
    @plugin = MusicPond.allocate
    Thread.current[:result] = { 'level' => 100 }
  end

  def teardown
    MusicPond.http_client = nil
    if @old_env.nil?
      ENV.delete('POND_MACHINE_TOKEN')
    else
      ENV['POND_MACHINE_TOKEN'] = @old_env
    end
  end

  # handler lambda: (method, path, params, body) -> [code, parsed]
  def stub_http(&handler)
    calls = @calls
    MusicPond.http_client = lambda do |method, path, params, body|
      calls << [method, path, params, body]
      handler.call(method, path, params, body)
    end
  end

  def msg(nick: 'oz', authname: 'ozacct', level: 100)
    Thread.current[:result] = { 'level' => level }
    FakeMsg.new(nick: nick, authname: authname)
  end

  def test_acl_gates_registered
    gated = MusicPond.matchers.map { |m| m.method.to_s }.grep(/_acl_gate_/)
    refute_empty gated
    # every pond/add handler is gated; no plain (acl0) pond handlers
    plain = MusicPond.matchers.map { |m| m.method.to_s } - gated
    assert_empty plain, "ungated handlers: #{plain.inspect}"
    assert(gated.any? { |n| n.end_with?('_10') }, 'acl10 reads missing')
    assert(gated.any? { |n| n.end_with?('_50') }, 'acl50 mutations missing')
    assert(gated.any? { |n| n.end_with?('_100') }, 'acl100 destructive missing')
    cmds = Util::PluginHelper.class_variable_get(:@@commands)
    %w[music.pond music.pond.status music.pond.list music.pond.failed
       music.pond.delegates music.pond.search music.pond.search.youtube
       music.pond.search.soundcloud music.pond.add music.pond.retry
       music.pond.cancel music.add].each do |name|
      assert cmds.key?(name), "missing help entry #{name}"
    end
  end

  def test_unconfigured_token_replies_and_no_http
    ENV['POND_MACHINE_TOKEN'] = ''
    stub_http { flunk 'http must not be called when unconfigured' }
    m = msg(level: 10)
    @plugin.pond_status(m)
    assert_includes m.replies.join, 'not configured'
    assert_includes m.replies.join, 'POND_MACHINE_TOKEN'
    m2 = msg(level: 50)
    @plugin.music_add(m2, 'anything')
    assert_includes m2.replies.join, 'not configured'
  end

  def test_status_defensive_shapes
    stub_http do |method, path, _params, _body|
      assert_equal :get, method
      assert_equal '/api/status', path
      [200, { 'queue' => { 'queued' => 3, 'downloading' => 1, 'failed' => 2, 'done' => 5 },
              'delegates' => [{ 'name' => 'master', 'online' => true },
                              { 'name' => 'vm', 'online' => false }],
              'youtube_wall' => { 'open' => false } }]
    end
    m = msg(level: 10)
    @plugin.pond_status(m)
    line = m.replies.join
    assert_includes line, 'queued 3'
    assert_includes line, 'running 1'
    assert_includes line, 'failed 2'
    assert_includes line, 'delegates 1/2 online'
  end

  def test_search_defaults_youtube_annotated_numbered_footer
    stub_http do |_method, path, params, _body|
      assert_equal '/api/search', path
      assert_equal 'youtube', params['source']
      assert_equal 'some query', params['q']
      assert_equal 8, params['limit']
      [200, { 'results' => RESULTS }]
    end
    m = msg(level: 10)
    @plugin.pond_search(m, 'some query')
    joined = m.replies.join("\n")
    assert_includes joined, 'youtube'
    assert_includes joined, '1. Up One - First Song (3:07) [in library]'
    assert_includes joined, '2. Up Two - Second Song (1:05) [queued]'
    assert_includes joined, '[tombstoned]'
    assert_includes joined, ':music.pond.add <n>'
    refute_includes joined, "\x03"
    refute_includes joined, 'youtube.com/watch'
  end

  def test_search_soundcloud_and_unknown_providers
    stub_http do |_m, _p, params, _b|
      assert_equal 'soundcloud', params['source']
      [200, RESULTS.first(1)]
    end
    m = msg(level: 10)
    @plugin.pond_search_soundcloud(m, 'q')
    assert_includes m.replies.join, 'soundcloud'

    stub_http { flunk 'unknown provider must not hit pond' }
    suno = msg(level: 10)
    @plugin.pond_search_other(suno, 'suno', 'q')
    assert_includes suno.replies.join, 'paste'
    assert_includes suno.replies.join, ':music.pond.add'
    bc = msg(level: 10)
    @plugin.pond_search_other(bc, 'bandcamp', 'q')
    assert_includes bc.replies.join, 'not supported yet'
    other = msg(level: 10)
    @plugin.pond_search_other(other, 'vimeo', 'q')
    assert_includes other.replies.join, 'youtube'
    assert_includes other.replies.join, 'soundcloud'
  end

  def test_add_by_number_consumed_and_expiry
    stub_http do |method, path, _params, body|
      if path == '/api/search'
        [200, RESULTS]
      else
        assert_equal :post, method
        assert_equal '/api/enqueue', path
        assert_equal 'irc:ozacct', body['origin']
        [200, { 'status' => 'queued', 'id' => 'job-42', 'position' => 4 }]
      end
    end
    m = msg(level: 50)
    @plugin.pond_search(m, 'q')
    add = msg(level: 50)
    @plugin.pond_add(add, '2')
    assert_includes add.replies.join, 'queued'
    assert_includes add.replies.join, 'job-42'
    # consumed: same n again must not enqueue a guess
    again = msg(level: 50)
    @plugin.pond_add(again, '2')
    assert_includes again.replies.join, 'search again'
    assert_equal 1, @calls.count { |c| c[1] == '/api/enqueue' }

    # expiry: search, age the state past 5m, add-by-number errors
    @plugin.pond_search(msg(level: 50), 'q')
    MusicPond.age_search!('ozacct', 301)
    expired = msg(level: 50)
    @plugin.pond_add(expired, '1')
    assert_includes expired.replies.join, 'search again'
    assert_equal 1, @calls.count { |c| c[1] == '/api/enqueue' }
  end

  def test_music_add_first_result_names_it
    stub_http do |_method, path, params, body|
      if path == '/api/search'
        assert_equal 'youtube', params['source']
        [200, RESULTS]
      else
        assert_equal 'aaa', body['id']
        [200, { 'status' => 'queued', 'job_id' => 'job-7', 'position' => 1 }]
      end
    end
    m = msg(level: 50)
    @plugin.music_add(m, 'first song please')
    line = m.replies.join
    assert_includes line, 'Up One - First Song'
    assert_includes line, '3:07'
    assert_includes line, 'job-7'
  end

  def test_music_add_tombstoned_first_no_fallthrough
    stub_http do |_method, path, _params, _body|
      if path == '/api/search'
        [200, [RESULTS[2], RESULTS[0]]]
      else
        [200, { 'status' => 'tombstoned' }]
      end
    end
    m = msg(level: 50)
    @plugin.music_add(m, 'third song')
    assert_includes m.replies.join, 'tombstoned'
    assert_equal 1, @calls.count { |c| c[1] == '/api/enqueue' }
  end

  def test_dedupe_replies_distinct
    {
      'in_library' => 'already in library',
      'already' => 'already in library',
      'already_queued' => 'already queued',
      'tombstoned' => 'tombstoned',
      'deleted' => 'tombstoned'
    }.each do |status, expect|
      MusicPond.reset_state!
      stub_http { |_m, _p, _pa, _b| [200, { 'status' => status, 'position' => 3 }] }
      m = msg(level: 50)
      @plugin.pond_add(m, 'https://youtube.com/watch?v=xyz')
      assert_includes m.replies.join, expect, "status #{status}"
    end
    # counts-only legacy shape
    stub_http { [200, { 'queued' => 0, 'skipped_present' => 1, 'skipped_deleted' => 0 }] }
    m = msg(level: 50)
    @plugin.pond_add(m, 'https://youtube.com/watch?v=xyz')
    assert_includes m.replies.join, 'already in library'
  end

  def test_tombstone_override_only_acl100
    bodies = []
    stub_http do |_m, _p, _pa, body|
      bodies << body
      [200, { 'status' => 'queued', 'id' => 'j1' }]
    end
    @plugin.pond_add(msg(level: 50), 'https://youtube.com/watch?v=xyz')
    refute bodies.last['override_tombstone']
    @plugin.pond_add(msg(level: 100), 'https://youtube.com/watch?v=xyz')
    assert bodies.last['override_tombstone']
  end

  def test_pond_add_query_ambiguous_lists_never_guesses
    stub_http do |_m, path, _pa, _b|
      assert_equal '/api/search', path
      [200, RESULTS]
    end
    m = msg(level: 50)
    @plugin.pond_add(m, 'song')
    assert_includes m.replies.join("\n"), '1. Up One'
    assert_equal 0, @calls.count { |c| c[1] == '/api/enqueue' }
  end

  def test_list_failed_retry_cancel_by_number
    jobs = [
      { 'job_id' => 'job-q1', 'title' => 'Queued One', 'source' => 'youtube',
        'status' => 'queued', 'added_at' => '2026-12-17T00:00:00Z', 'origin' => 'irc:ozacct' },
      { 'job_id' => 'job-f1', 'title' => 'Failed One', 'source' => 'soundcloud',
        'status' => 'failed', 'error' => 'download exploded' }
    ]
    stub_http do |_method, path, _params, body|
      case path
      when '/api/queue' then [200, jobs]
      when '/api/retry'
        assert_equal 'job-f1', (body['id'] || body['job_id'])
        [200, { 'ok' => true, 'status' => 'queued' }]
      when '/api/cancel'
        assert_equal 'job-q1', (body['id'] || body['job_id'])
        [200, { 'ok' => true, 'status' => 'cancelled' }]
      end
    end
    list = msg(level: 10)
    @plugin.pond_list(list, '99')
    assert_includes list.replies.join("\n"), 'Queued One'
    failed = msg(level: 10)
    @plugin.pond_failed(failed)
    assert_includes failed.replies.join("\n"), 'Failed One'
    assert_includes failed.replies.join("\n"), 'download exploded'
    retry_m = msg(level: 50)
    @plugin.pond_retry(retry_m, '1')
    assert_includes retry_m.replies.join, 'retry'
    cancel_m = msg(level: 50)
    @plugin.pond_cancel(cancel_m, '1')
    assert_includes cancel_m.replies.join, 'cancel'
  end

  def test_rate_limits
    stub_http { [200, RESULTS] }
    4.times { @plugin.pond_search(msg(level: 10), 'q') }
    m = msg(level: 10)
    @plugin.pond_search(m, 'q')
    assert_includes m.replies.join, 'rate limit'
    # other nick unaffected
    other = msg(nick: 'someone', authname: 'someacct', level: 10)
    @plugin.pond_search(other, 'q')
    refute_includes other.replies.join, 'rate limit'
  end

  def test_not_yet_commands
    stub_http { flunk 'not-yet must not hit pond' }
    %i[pond_delete pond_drain pond_pause pond_bump].each do |handler|
      m = msg(level: 100)
      @plugin.public_send(handler, m, '1')
      assert_includes m.replies.join, 'not yet', handler.to_s
    end
  end

  def test_sanitize_and_truncate
    dirty = "a\x00b\x03,4c\r\nd" + ('x' * 500)
    clean = MusicPond.sanitize(dirty, 180)
    refute_match(/[\x00-\x1f\x7f]/, clean)
    assert clean.length <= 180
  end
end

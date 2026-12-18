# frozen_string_literal: true
# test_yt.rb — :yt youtube search + :yt.channel + link-by-number
# (docs/yt.md). stubbed http/paste only, no live pond.
# run: bundle exec ruby test_yt.rb
require 'minitest/autorun'
require_relative 'plugins/YouTube'

YtFakeUser = Struct.new(:nick, :authname) do
  def authed?
    !authname.nil? && !authname.empty?
  end
end

class YtFakeMsg
  attr_reader :user, :replies
  attr_accessor :channel, :bot

  def initialize(nick: 'oz', authname: 'ozacct')
    @user = YtFakeUser.new(nick, authname)
    @replies = []
    @channel = nil
    @bot = nil
  end

  def reply(text)
    @replies << text.to_s
  end
end

class TestYouTube < Minitest::Test
  RESULTS = [
    { 'id' => 'aaa111', 'title' => 'First Video', 'uploader' => 'Chan One',
      'duration' => 187, 'view_count' => 1_200_000,
      'url' => 'https://www.youtube.com/watch?v=aaa111', 'state' => 'in_library' },
    { 'id' => 'bbb222', 'title' => 'Second Video', 'uploader' => 'Chan Two',
      'duration' => 3725, 'view_count' => 1234,
      'url' => 'https://www.youtube.com/watch?v=bbb222' },
    { 'id' => 'ccc333', 'title' => "Third\x03 Video\r\nInjected", 'uploader' => 'Chan Three',
      'duration' => 9, 'view_count' => 999,
      'url' => 'https://www.youtube.com/watch?v=ccc333', 'state' => 'queued' }
  ].freeze

  def many_results(n)
    (1..n).map do |i|
      { 'id' => format('vid%04d', i), 'title' => "Video #{i}",
        'uploader' => 'Chan', 'duration' => 60 * i, 'view_count' => i * 1000,
        'url' => "https://www.youtube.com/watch?v=vid#{format('%04d', i)}" }
    end
  end

  def setup
    @old_env = ENV['POND_MACHINE_TOKEN']
    ENV['POND_MACHINE_TOKEN'] = 'test-token-not-real'
    ENV.delete('POND_API_BASE')
    YouTube.async_enabled = false
    YouTube.pacing_enabled = false
    YouTube.reset_state!
    @calls = []
    @pastes = []
    @plugin = YouTube.allocate
    Thread.current[:result] = { 'level' => 10 }
    pastes = @pastes
    YouTube.paste_client = lambda do |text, title|
      pastes << [text, title]
      'https://dpaste.org/TESTYT'
    end
  end

  def teardown
    YouTube.http_client = nil
    YouTube.paste_client = nil
    if @old_env.nil?
      ENV.delete('POND_MACHINE_TOKEN')
    else
      ENV['POND_MACHINE_TOKEN'] = @old_env
    end
  end

  def stub_http(&handler)
    calls = @calls
    YouTube.http_client = lambda do |method, path, params, body|
      calls << [method, path, params, body]
      handler.call(method, path, params, body)
    end
  end

  def msg(nick: 'oz', authname: 'ozacct')
    YtFakeMsg.new(nick: nick, authname: authname)
  end

  def test_acl_gates_and_help_entries
    gated = YouTube.matchers.map { |m| m.method.to_s }.grep(/_acl_gate_/)
    refute_empty gated
    plain = YouTube.matchers.map { |m| m.method.to_s } - gated
    assert_empty plain, "ungated handlers: #{plain.inspect}"
    assert(gated.all? { |n| n.end_with?('_10') }, "non-acl10 gate: #{gated.inspect}")
    cmds = Util::PluginHelper.class_variable_get(:@@commands)
    %w[yt yt.channel yt.link].each do |name|
      assert cmds.key?(name), "missing help entry #{name}"
    end
  end

  def test_search_format_views_duration_state
    stub_http do |method, path, params, _body|
      assert_equal :get, method
      assert_equal '/api/search', path
      assert_equal 'some query', params['q']
      assert_equal 'youtube', params['source']
      assert_equal 15, params['limit']
      [200, { 'results' => RESULTS }]
    end
    m = msg
    @plugin.yt_arg(m, 'some query')
    joined = m.replies.join("\n")
    assert_includes joined, "yt search 'some query' — 3 results"
    assert_includes joined, '1. First Video — Chan One (3:07, 1.2M views) [in library]'
    assert_includes joined, '2. Second Video — Chan Two (1:02:05, 1.2K views)'
    assert_includes joined, '[queued]'
    assert_includes joined, ':yt <n> for link (expires 5m)'
    refute_includes joined, "\x03"
    refute_includes joined, 'watch?v='
    assert_empty @pastes
  end

  def test_fmt_views_compact
    assert_equal '999', YouTube.fmt_views(999)
    assert_equal '1K', YouTube.fmt_views(1000)
    assert_equal '1.2K', YouTube.fmt_views(1234)
    assert_equal '1.2M', YouTube.fmt_views(1_200_000)
    assert_equal '3.4B', YouTube.fmt_views(3_400_000_000)
    assert_equal '1M', YouTube.fmt_views(999_960)
    assert_nil YouTube.fmt_views(nil)
    assert_nil YouTube.fmt_views(-5)
  end

  def test_long_list_inline_eight_plus_dpaste_full
    stub_http { [200, { 'results' => many_results(15) }] }
    m = msg
    @plugin.yt_arg(m, 'q')
    joined = m.replies.join("\n")
    assert_includes joined, '8. Video 8'
    refute_includes joined, '9. Video 9'
    assert_includes joined, '7 more'
    assert_includes joined, 'full list: https://dpaste.org/TESTYT'
    assert_equal 1, @pastes.length
    assert_includes @pastes.first[0], '15. Video 15'
    assert_includes @pastes.first[0], '1. Video 1'
    # numbering covers pasted results too
    link = msg
    @plugin.yt_arg(link, '15')
    assert_includes link.replies.join, 'Video 15'
    assert_includes link.replies.join, 'https://www.youtube.com/watch?v=vid0015'
  end

  def test_exactly_eight_no_paste_nine_pastes
    stub_http { [200, { 'results' => many_results(8) }] }
    m = msg
    @plugin.yt_arg(m, 'q')
    assert_includes m.replies.join("\n"), '8. Video 8'
    assert_empty @pastes

    YouTube.reset_state!
    stub_http { [200, { 'results' => many_results(9) }] }
    m2 = msg
    @plugin.yt_arg(m2, 'q')
    assert_equal 1, @pastes.length
    assert_includes m2.replies.join, '1 more'
  end

  def test_paste_failure_still_numbers
    YouTube.paste_client = ->(_text, _title) { nil }
    stub_http { [200, { 'results' => many_results(12) }] }
    m = msg
    @plugin.yt_arg(m, 'q')
    assert_includes m.replies.join, 'paste failed'
    link = msg
    @plugin.yt_arg(link, '12')
    assert_includes link.replies.join, 'vid0012'
  end

  def test_number_link_and_link_alias
    stub_http { [200, { 'results' => RESULTS }] }
    @plugin.yt_arg(msg, 'q')
    m = msg
    @plugin.yt_arg(m, '2')
    assert_includes m.replies.join, 'Second Video — Chan Two'
    assert_includes m.replies.join, 'https://www.youtube.com/watch?v=bbb222'
    # not consumed: alias still answers
    m2 = msg
    @plugin.yt_link(m2, '1')
    assert_includes m2.replies.join, 'First Video'
    assert_includes m2.replies.join, 'aaa111'
    # out of range / zero: honest, no guess
    m3 = msg
    @plugin.yt_arg(m3, '99')
    assert_includes m3.replies.join, 'pick 1-3'
    m4 = msg
    @plugin.yt_link(m4, '0')
    assert_includes m4.replies.join, 'pick 1-3'
    # other authname has no list
    m5 = msg(nick: 'someone', authname: 'someacct')
    @plugin.yt_arg(m5, '1')
    assert_includes m5.replies.join, 'no live list'
  end

  def test_link_expiry_and_none
    m = msg
    @plugin.yt_arg(m, '1')
    assert_includes m.replies.join, 'no live list'

    stub_http { [200, { 'results' => RESULTS }] }
    @plugin.yt_arg(msg, 'q')
    YouTube.age_list!('ozacct', 301)
    expired = msg
    @plugin.yt_arg(expired, '1')
    assert_includes expired.replies.join, 'no live list'
    refute_includes expired.replies.join, 'watch?v='
  end

  def test_channel_list_then_number_replaces_search
    stub_http do |_method, path, params, _body|
      if path == '/api/search'
        [200, { 'results' => RESULTS }]
      else
        assert_equal '/api/yt/channel', path
        assert_equal '@somehandle', params['channel']
        assert_equal 15, params['limit']
        [200, { 'channel' => { 'name' => 'Some Channel', 'id' => 'UC123',
                               'url' => 'https://www.youtube.com/@somehandle' },
                'results' => many_results(3) }]
      end
    end
    @plugin.yt_arg(msg, 'q')
    m = msg
    @plugin.yt_channel(m, '@somehandle')
    joined = m.replies.join("\n")
    assert_includes joined, 'yt channel Some Channel — 3 videos'
    assert_includes joined, 'https://www.youtube.com/@somehandle'
    assert_includes joined, '1. Video 1 — Chan'
    # channel list replaced the search list
    link = msg
    @plugin.yt_arg(link, '2')
    assert_includes link.replies.join, 'Video 2'
    assert_includes link.replies.join, 'vid0002'
    refute_includes link.replies.join, 'Second Video'
  end

  def test_channel_defensive_and_empty
    stub_http { [200, { 'results' => [] }] }
    m = msg
    @plugin.yt_channel(m, 'UCdoesnotexist')
    assert_includes m.replies.join, 'no videos found'
    assert_includes m.replies.join, 'UCdoesnotexist'

    stub_http { [200, many_results(2)] } # bare array, no channel hash
    m2 = msg
    @plugin.yt_channel(m2, 'some name')
    assert_includes m2.replies.join("\n"), 'yt channel some name — 2 videos'
  end

  def test_usage_lines
    stub_http { flunk 'usage must not hit pond' }
    m = msg
    @plugin.yt_usage(m)
    assert_includes m.replies.join, 'usage :yt <query>'
    assert_includes m.replies.join, ':yt.channel'
    m2 = msg
    @plugin.yt_channel_usage(m2)
    assert_includes m2.replies.join, 'usage :yt.channel <@handle|UC-id|url|name>'
    m3 = msg
    @plugin.yt_link_usage(m3)
    assert_includes m3.replies.join, 'usage :yt.link <n>'
    m4 = msg
    @plugin.yt_link(m4, 'abc')
    assert_includes m4.replies.join, 'usage :yt.link <n>'
  end

  def test_rate_limit_search_bucket
    stub_http { [200, { 'results' => RESULTS }] }
    4.times { @plugin.yt_arg(msg, 'q') }
    m = msg
    @plugin.yt_arg(m, 'q')
    assert_includes m.replies.join, 'rate limit (4/min)'
    assert_equal 4, @calls.length
    # channel shares the search bucket
    m2 = msg
    @plugin.yt_channel(m2, '@x')
    assert_includes m2.replies.join, 'rate limit'
    # other nick unaffected; link-by-number is local, not limited
    other = msg(nick: 'someone', authname: 'someacct')
    @plugin.yt_arg(other, 'q')
    refute_includes other.replies.join, 'rate limit'
    link = msg
    @plugin.yt_arg(link, '1')
    assert_includes link.replies.join, 'First Video'
  end

  def test_pond_error_and_429_passthrough
    stub_http { [429, { 'error' => 'youtube wall open, retry in 600s' }] }
    m = msg
    @plugin.yt_arg(m, 'q')
    assert_includes m.replies.join, 'search failed'
    assert_includes m.replies.join, '429'
    assert_includes m.replies.join, 'youtube wall open, retry in 600s'

    stub_http { [502, { 'error' => 'delegate offline' }] }
    m2 = msg
    @plugin.yt_channel(m2, '@x')
    assert_includes m2.replies.join, 'channel lookup failed'
    assert_includes m2.replies.join, 'delegate offline'

    stub_http { [0, nil] }
    m3 = msg
    @plugin.yt_arg(m3, 'q')
    assert_includes m3.replies.join, 'pond unreachable'
  end

  def test_unconfigured_and_empty_results
    ENV['POND_MACHINE_TOKEN'] = ''
    stub_http { flunk 'http must not be called when unconfigured' }
    m = msg
    @plugin.yt_arg(m, 'q')
    assert_includes m.replies.join, 'not configured'
    assert_includes m.replies.join, 'POND_MACHINE_TOKEN'

    ENV['POND_MACHINE_TOKEN'] = 'test-token-not-real'
    stub_http { [200, { 'results' => [] }] }
    m2 = msg
    @plugin.yt_arg(m2, 'nothingmatches')
    assert_includes m2.replies.join, "no youtube results for 'nothingmatches'"
  end

  def test_url_constructed_from_id_when_missing
    stub_http do
      [200, { 'results' => [{ 'id' => 'xyz789abc', 'title' => 'No URL',
                              'uploader' => 'Chan' }] }]
    end
    @plugin.yt_arg(msg, 'q')
    m = msg
    @plugin.yt_arg(m, '1')
    assert_includes m.replies.join, 'https://www.youtube.com/watch?v=xyz789abc'
  end
end

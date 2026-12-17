# frozen_string_literal: true
require 'minitest/autorun'
require 'stringio'
require 'json'
require 'tmpdir'
require_relative 'classes/Transport'
require_relative 'classes/BownserClient'

class TestTransport < Minitest::Test
  def env(text:, nick: 'oz', ts: Time.now.to_f, id: 'e1', seq: 5, kind: 'message')
    { 'seq' => seq, 'event' => { 'id' => id, 'nick' => nick, 'text' => text,
      'kind' => kind, 'ts' => ts,
      'conversation' => 'irc:tcpbot:ircd.chat:#tcpdirect' } }
  end

  def test_command_dispatchable
    ev = Transport.from_bownser(env(text: ':art.img http://x/y.png'))
    assert_equal '#tcpdirect', ev.channel
    assert ev.dispatchable?
  end

  def test_own_echo_suppressed
    ev = Transport.from_bownser(env(text: ':art.img x', nick: '[0]'))
    assert ev.own
    refute ev.dispatchable?
  end

  def test_stale_command_not_dispatched
    ev = Transport.from_bownser(env(text: ':np', ts: Time.now.to_f - 3600))
    assert ev.stale?
    refute ev.dispatchable?
  end

  def test_dedupe
    d = Transport::Dedupe.new(cap: 2)
    assert d.fresh?('a'); refute d.fresh?('a')
    assert d.fresh?('b'); assert d.fresh?('c'); assert d.fresh?('a')
  end

  def test_pacing_art_burst
    t = 1000.0
    q = Transport::PacingQueue.new(per_min: 3, interval: 0.75, clock: -> { t })
    q.enqueue('irc:tcpbot:ircd.chat:#tcpdirect', (1..10).map { |i| "line#{i}" }.join("\n"))
    assert_equal 10, q.size
    refute_nil q.shift_due
    assert_nil q.shift_due # interval
    t += 1; refute_nil q.shift_due
    t += 1; refute_nil q.shift_due
    t += 1; assert_nil q.shift_due # per-min cap
    t += 61; refute_nil q.shift_due
  end

  def test_ws_frame_roundtrip
    frame = BownserClient.encode_frame('hello bownser')
    opcode, payload, fin = BownserClient.decode_frame(StringIO.new(frame))
    assert_equal 1, opcode
    assert_equal 'hello bownser', payload
    assert fin
  end

  def test_shadow_handle_and_seq_persist
    Dir.mktmpdir do |dir|
      c = BownserClient.new(state_file: "#{dir}/seq", shadow_log: "#{dir}/shadow.ndjson")
      rec = c.handle_envelope(env(text: ':np'))
      assert rec['would_dispatch']
      assert_equal 5, c.last_seq
      assert_nil c.handle_envelope(env(text: ':np')) # dupe id
      lines = File.readlines("#{dir}/shadow.ndjson")
      assert_equal 1, lines.size
    end
  end

  def test_mode_default_direct
    assert_equal 'direct', Transport.mode({})
    assert_equal 'shadow', Transport.mode({ 'TCPBOT_TRANSPORT' => 'shadow' })
    assert_equal 'direct', Transport.mode({ 'TCPBOT_TRANSPORT' => 'bogus' })
  end
end

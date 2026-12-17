# frozen_string_literal: true
# f35 tcpbot-on-bownser: normalized transport events.
# plugins keep consuming cinch-shaped messages in direct mode;
# bownser mode adapts pubsub envelopes into Event structs with
# the same fields command dispatch needs. reload-safe: plain
# classes, no monkeypatching.
require 'json'
require 'time'

module Transport
  Event = Struct.new(:id, :seq, :nick, :conversation, :channel,
                     :text, :kind, :ts, :own, keyword_init: true) do
    def command?
      !own && kind.to_s == 'message' && text.to_s.start_with?(':')
    end

    def stale?(now: Time.now.to_f, cutoff: 120)
      ts && (now - ts) > cutoff
    end

    def dispatchable?(now: Time.now.to_f, cutoff: 120)
      command? && !stale?(now: now, cutoff: cutoff)
    end
  end

  # bownser pubsub envelope -> Event. tolerant of field naming
  # variants across f21/f27 (owner/conversation/kind/ts).
  def self.from_bownser(env, own_nick: '[0]')
    e = env['event'] || env
    conv = e['conversation'] || e['channel'] || ''
    channel = conv.split(':').last
    channel = "##{channel}" if conv.include?(':') && !channel.start_with?('#') && e['kind'].to_s != 'dm'
    nick = e['nick'] || e['from'] || e['user'] || ''
    ts = e['ts'] || e['timestamp']
    ts = ts.is_a?(String) ? (Time.parse(ts).to_f rescue nil) : ts&.to_f
    Event.new(id: e['id'] || env['id'], seq: env['seq'] || e['seq'],
              nick: nick, conversation: conv, channel: channel,
              text: e['text'] || e['message'] || '',
              kind: e['kind'] || e['type'] || 'message', ts: ts,
              own: e['own'] == true || nick == own_nick)
  end

  def self.from_cinch(m, own_nick: '[0]')
    nick = m.user&.nick.to_s
    chan = m.channel&.name
    Event.new(id: nil, seq: nil, nick: nick,
              conversation: chan || nick, channel: chan,
              text: m.message.to_s, kind: 'message',
              ts: Time.now.to_f, own: nick == own_nick)
  end

  # bounded event-id dedupe (replay/reconnect safety)
  class Dedupe
    def initialize(cap: 5000)
      @cap = cap; @seen = {}; @order = []
    end

    # true if new (and records), false if duplicate
    def fresh?(id)
      return true if id.nil? || id.to_s.empty?
      return false if @seen[id]

      @seen[id] = true; @order << id
      @seen.delete(@order.shift) while @order.size > @cap
      true
    end
  end

  # outbound pacing under bownser per-user caps (60/min, 700ms).
  # art bursts chunk through here; never burst the api.
  class PacingQueue
    def initialize(per_min: 55, interval: 0.75, clock: -> { Time.now.to_f })
      @per_min = per_min; @interval = interval; @clock = clock
      @sent = []; @last = 0.0; @queue = []
    end

    def enqueue(conversation, text, kind: nil)
      text.to_s.split("\n").each do |line|
        @queue << { 'conversation' => conversation, 'text' => line,
                    'kind' => kind,
                    'client_id' => "tcpbot-#{@clock.call.to_i}-#{rand(1 << 30)}" }
      end
      @queue.size
    end

    # next payload allowed now, or nil (wait / empty)
    def shift_due
      return nil if @queue.empty?

      now = @clock.call
      @sent.reject! { |t| now - t >= 60 }
      return nil if @sent.size >= @per_min
      return nil if now - @last < @interval && @last.positive?

      @last = now; @sent << now
      @queue.shift
    end

    def size = @queue.size
  end

  def self.mode(env = ENV)
    m = (env['TCPBOT_TRANSPORT'] || 'direct').downcase
    %w[direct shadow bownser].include?(m) ? m : 'direct'
  end
end

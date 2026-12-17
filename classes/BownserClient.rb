# frozen_string_literal: true
# f35: bownser pubsub client (shadow first). stdlib only:
# hand-rolled ws client framing (masked client frames, ping/pong,
# fragmentation reassembly) against bownser's stdlib ws server.
# shadow mode: log normalized events + would-dispatch, NEVER send.
require 'socket'
require 'openssl'
require 'json'
require 'base64'
require 'securerandom'
require 'uri'
require_relative 'Transport'

class BownserClient
  def initialize(ws_url: ENV['BOWNSER_WS_URL'],
                 token_file: ENV['BOWNSER_TOKEN_FILE'],
                 state_file: ENV['BOWNSER_STATE_FILE'] || 'etc/bownser-last-seq',
                 shadow_log: ENV['BOWNSER_SHADOW_LOG'] || 'logs/bownser-shadow.ndjson',
                 cutoff: (ENV['TCPBOT_STALE_CUTOFF'] || 120).to_i)
    @ws_url = ws_url; @token_file = token_file
    @state_file = state_file; @shadow_log = shadow_log
    @cutoff = cutoff; @dedupe = Transport::Dedupe.new
    @last_seq = read_seq
  end

  attr_reader :last_seq

  def read_seq
    File.read(@state_file).strip.to_i
  rescue StandardError
    0
  end

  def persist_seq(seq)
    @last_seq = seq
    File.write(@state_file, seq.to_s)
  rescue StandardError
    nil
  end

  # one envelope -> shadow record or nil (dupe/own/system noise kept
  # in log with flags; dispatch decision explicit)
  def handle_envelope(env, now: Time.now.to_f)
    ev = Transport.from_bownser(env)
    return nil unless @dedupe.fresh?(ev.id)

    persist_seq(ev.seq) if ev.seq && ev.seq > @last_seq
    rec = { 'id' => ev.id, 'seq' => ev.seq, 'nick' => ev.nick,
            'conversation' => ev.conversation, 'text' => ev.text,
            'kind' => ev.kind, 'own' => ev.own,
            'stale' => ev.stale?(now: now, cutoff: @cutoff),
            'would_dispatch' => ev.dispatchable?(now: now, cutoff: @cutoff) }
    File.open(@shadow_log, 'a') { |f| f.puts JSON.generate(rec) }
    rec
  end

  # ws frame encode (client, masked)
  def self.encode_frame(payload, opcode: 1)
    data = payload.b
    mask = SecureRandom.random_bytes(4)
    head = [0x80 | opcode]
    len = data.bytesize
    if len < 126
      head << (0x80 | len)
    elsif len < 65_536
      head << (0x80 | 126); head.concat([len].pack('n').bytes)
    else
      head << (0x80 | 127); head.concat([len].pack('Q>').bytes)
    end
    masked = data.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack('C*')
    head.pack('C*') + mask + masked
  end

  # decode one frame from io -> [opcode, payload] or nil on eof
  def self.decode_frame(io)
    b0 = io.read(2)
    return nil if b0.nil? || b0.bytesize < 2

    fin_op, b1 = b0.bytes
    opcode = fin_op & 0x0f
    masked = (b1 & 0x80) != 0
    len = b1 & 0x7f
    len = io.read(2).unpack1('n') if len == 126
    len = io.read(8).unpack1('Q>') if len == 127
    mask = masked ? io.read(4) : nil
    payload = len.positive? ? io.read(len).to_s : ''.b
    if mask
      payload = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack('C*')
    end
    [opcode, payload, (fin_op & 0x80) != 0]
  end

  def connect
    uri = URI.parse(@ws_url)
    token = File.read(@token_file).strip
    sock = TCPSocket.new(uri.host, uri.port)
    if uri.scheme == 'wss'
      ctx = OpenSSL::SSL::SSLContext.new
      sock = OpenSSL::SSL::SSLSocket.new(sock, ctx)
      sock.hostname = uri.host; sock.connect
    end
    path = uri.path.empty? ? '/' : uri.path
    path += "?last_seq=#{@last_seq}" if @last_seq.positive?
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    sock.write("GET #{path} HTTP/1.1\r\nHost: #{uri.host}\r\n" \
               "Upgrade: websocket\r\nConnection: Upgrade\r\n" \
               "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n" \
               "Sec-WebSocket-Protocol: bownser.bearer, #{token}\r\n\r\n")
    status = sock.gets
    raise "ws upgrade failed: #{status}" unless status&.include?('101')

    while (line = sock.gets) && line != "\r\n"; end
    sock
  end

  # shadow loop with reconnect backoff; returns on stop flag
  def run_shadow(stop: -> { false })
    backoff = 1
    until stop.call
      begin
        sock = connect
        backoff = 1
        frag = ''.b
        while (frame = self.class.decode_frame(sock))
          opcode, payload, fin = frame
          case opcode
          when 9 then sock.write(self.class.encode_frame(payload, opcode: 10))
          when 8 then break
          when 1, 2, 0
            frag += payload
            next unless fin

            handle_envelope(JSON.parse(frag)) rescue nil
            frag = ''.b
          end
        end
      rescue StandardError => e
        warn "[BownserClient] #{e.class}: #{e.message}"
      end
      sleep backoff unless stop.call
      backoff = [backoff * 2, 60].min
    end
  end
end

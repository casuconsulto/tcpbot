# frozen_string_literal: true

require 'cinch'
require 'open-uri'
require_relative '../classes/Util'
require_relative '../classes/AnsiFilter'

# Channel message logger storing chat history to SQLite.
# Automatically buffers consecutive rapid messages from a user, checks if the
# completed burst is ANSI/ASCII art, and collapses art bursts into a single
# summarized log record.
#
# @author [0] Core Team
class Loggr
  include Cinch::Plugin
  include Hooks::ACLHook
  include Util::PluginHelper
  listen_to :channel

  BURST_WINDOW = 2.0 # Inactivity window in seconds to seal and evaluate a burst

  def initialize(*args)
    super
    @buffers = {}
    @mutex = Mutex.new
  end

  # Listens to channel messages, buffering bursts and persisting to SQLite.
  #
  # @param m [Cinch::Message] The incoming IRC message
  # @return [void]
  def listen(m)
    return if m.message.nil?
    text = m.message
    return if text.start_with?(":")

    user = m.user ? m.user.nick : "unknown"
    channel = m.channel ? m.channel.name : "global"
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}") rescue (m.bot.config.server || "default")
    tm = Time.now.to_i
    now = Time.now.to_f
    key = [server, channel, user]

    @mutex.synchronize do
      buf = @buffers[key]
      if buf && (now - buf[:last_at] <= BURST_WINDOW)
        buf[:messages] << { text: text, time: tm }
        buf[:last_at] = now
      else
        flush_buffer_locked(key) if buf
        @buffers[key] = {
          server: server,
          channel: channel,
          user: user,
          messages: [{ text: text, time: tm }],
          last_at: now
        }
        start_watcher_locked(key)
      end
    end
  end

  # Flushes all pending in-memory buffers immediately.
  #
  # @return [void]
  def flush_all!
    @mutex.synchronize do
      @buffers.keys.each { |key| flush_buffer_locked(key) }
    end
  end

  private

  def start_watcher_locked(key)
    buf = @buffers[key]
    Thread.new do
      loop do
        sleep 0.4
        state = @mutex.synchronize do
          current = @buffers[key]
          if !current.equal?(buf)
            :gone # buffer flushed or replaced; this watcher is done
          elsif Time.now.to_f - buf[:last_at] >= BURST_WINDOW
            :flush
          else
            :wait
          end
        end
        # NOTE: `break` inside the synchronize block above would only exit
        # synchronize, not this loop -- that was the thread leak (one
        # immortal watcher per burst). Decide outside the mutex instead.
        break if state == :gone
        if state == :flush
          @mutex.synchronize { flush_buffer_locked(key) if @buffers[key].equal?(buf) }
          break
        end
      end
    end
  end

  def flush_buffer_locked(key)
    buf = @buffers.delete(key)
    return unless buf && !buf[:messages].empty?

    messages = buf[:messages]
    lines = messages.map { |m| m[:text] }
    is_art, reason, _conf = AnsiFilter.classify_burst(lines)

    db = Util::Util.instance.getCollection("extendobot", "logs")
    return unless db

    if is_art
      summary_text = "[ansi art: #{lines.length} lines from #{buf[:user]}]"
      puts "loggr [compressed art burst]:\n\t#{buf[:user]}: #{summary_text} (#{reason})"
      db.insert_one({
        'channel' => buf[:channel],
        'user'    => buf[:user],
        'text'    => summary_text,
        'time'    => messages.first[:time],
        'server'  => buf[:server]
      })
    else
      messages.each do |m|
        puts "loggr\n\t#{buf[:user]}: #{m[:text]}"
        db.insert_one({
          'channel' => buf[:channel],
          'user'    => buf[:user],
          'text'    => m[:text],
          'time'    => m[:time],
          'server'  => buf[:server]
        })
      end
    end
  rescue => e
    puts "[Loggr] Error flushing buffer for #{key.inspect}: #{e.message}"
  end
end

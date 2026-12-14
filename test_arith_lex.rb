# frozen_string_literal: true

require 'cinch'
require_relative 'classes/Util'
require_relative 'classes/PluginBase'
require_relative 'plugins/ArithLex'

puts "=== TESTING ARITHLEX PLUGIN ==="

bot = Cinch::Bot.new do
  configure do |c|
    c.server = "ircd.chat"
    c.port = 6697
    c.nick = "extendobot"
  end
end

plugin = ArithLex.new(bot)

# Mock message
class MockUser
  attr_reader :nick
  def initialize(nick); @nick = nick; end
end

class MockChannel
  attr_reader :name
  def initialize(name); @name = name; end
end

class MockMessage
  attr_reader :bot, :channel, :user, :message, :replies

  def initialize(bot, message, user: "tester", channel: "#testchan")
    @bot = bot
    @user = MockUser.new(user)
    @channel = channel ? MockChannel.new(channel) : nil
    @message = message
    @replies = []
  end

  def reply(text)
    @replies << text
  end
end

# 1. Clear scope first
m_clear = MockMessage.new(bot, ":arith.clear")
plugin.clear_cmd(m_clear)
puts "1. Clear output: #{m_clear.replies.last}"

# 2. Check stats on empty scope
m_stats1 = MockMessage.new(bot, ":arith.stats")
plugin.stats_cmd(m_stats1)
puts "2. Empty stats: #{m_stats1.replies.last}"

# 3. Simulate channel messages
puts "3. Learning from channel messages..."
corpus = [
  "the quick brown fox jumps over the lazy dog",
  "markus is a structural thinker in an irc channel",
  "welcome to tcpdirect on ircd chat"
]

corpus.each do |line|
  m = MockMessage.new(bot, line)
  plugin.on_channel_message(m)
end

# Give async thread time to finish recording
sleep 0.8

# 4. Check stats after learning
m_stats2 = MockMessage.new(bot, ":arith.stats")
plugin.stats_cmd(m_stats2)
puts "4. Populated stats: #{m_stats2.replies.last}"
raise "Expected messages > 0" unless m_stats2.replies.last.include?("messages=3")

# Round-trip helper: encode, then decode the exact printed decimal string.
# Never route the encoded value through Float (to_f) -- that was the same
# precision-loss bug this suite now guards against.
round_trip = lambda do |text|
  m_enc = MockMessage.new(bot, ":arith.encode #{text}")
  plugin.encode_cmd(m_enc, text)
  sleep 0.8
  encoded = m_enc.replies.last[/0\.\d+/]
  raise "Encode failed for #{text.inspect}: #{m_enc.replies.last}" unless encoded

  m_dec = MockMessage.new(bot, ":arith #{encoded}")
  plugin.decode_cmd(m_dec, encoded)
  sleep 0.8
  [encoded, m_dec.replies.last]
end

# 5. Test encode command
m_enc = MockMessage.new(bot, ":arith.encode the quick brown")
plugin.encode_cmd(m_enc, "the quick brown")
sleep 0.8
puts "5. Encode output: #{m_enc.replies.last}"
raise "Encode failed" unless m_enc.replies.last.match?(/\d+\.\d+/)

encoded_num = m_enc.replies.last[/0\.\d+/]

# 6. Test decode command, echoing the full supplied precision
m_dec = MockMessage.new(bot, ":arith #{encoded_num}")
plugin.decode_cmd(m_dec, encoded_num)
sleep 0.8
puts "6. Decode output: #{m_dec.replies.last}"
raise "Decode failed" unless m_dec.replies.last.include?(%("the quick brown"))
raise "Decode echo truncated the supplied precision" unless m_dec.replies.last.include?("x=#{encoded_num}")

# 7. Test integer syntax (e.g. 42 -> 0.42)
m_dec42 = MockMessage.new(bot, ":arith 42")
plugin.decode_cmd(m_dec42, "42")
sleep 0.8
puts "7. Decode 42 output: #{m_dec42.replies.last}"
raise "Decode 42 failed" unless m_dec42.replies.last.include?("x=0.42)")

# 7b. The x= echo preserves the supplied decimal exactly: every digit,
# trailing zeros included, no 10-place truncation, no re-rounding.
supplied = "0.2455815289018657310700"
m_echo = MockMessage.new(bot, ":arith #{supplied}")
plugin.decode_cmd(m_echo, supplied)
sleep 0.8
puts "7b. Full-precision echo output: #{m_echo.replies.last}"
raise "Echo did not preserve supplied precision exactly" unless m_echo.replies.last.include?("x=#{supplied})")

# 7c. Fraction input echoes as supplied too, not reduced.
m_frac = MockMessage.new(bot, ":arith 2/4")
plugin.decode_cmd(m_frac, "2/4")
sleep 0.8
puts "7c. Fraction echo output: #{m_frac.replies.last}"
raise "Fraction echo was not preserved as supplied" unless m_frac.replies.last.include?("x=2/4)")

# 8. Regression: "dong doctor" (live, dec 13 2026). The encoder printed
# 0.24558152890186573107 -- the exact midpoint truncated to 20 digits --
# which fell outside the encoded interval, so decoding drifted to
# "dond r". The printed number must now lie inside the interval, however
# many digits that takes, and round-trip exactly.
encoded_dong, decoded_dong = round_trip.call("dong doctor")
puts "8. Dong doctor round-trip: #{encoded_dong} -> #{decoded_dong}"
raise "Dong doctor round-trip failed" unless decoded_dong.include?(%("dong doctor"))
raise "Dong doctor echo truncated the supplied precision" unless decoded_dong.include?("x=#{encoded_dong}")

# 9. Longer string with repeated unseen transitions: the interval is far
# narrower than 1e-20, so a fixed 20-digit print cannot round-trip it.
# The encoder must emit more digits, and decoding must stay exact.
long_text = "dong doctor dong doctor dong doctor"
encoded_long, decoded_long = round_trip.call(long_text)
digits_long = encoded_long.split(".").last.length
puts "9. Long round-trip (#{digits_long} digits): #{encoded_long} -> #{decoded_long}"
raise "Long round-trip failed" unless decoded_long.include?(%("#{long_text}"))
raise "Expected more than 20 digits for the long string, got #{digits_long}" unless digits_long > 20

# 10. Over the 64-char decode limit, encode refuses instead of printing a
# number that could never round-trip.
m_long = MockMessage.new(bot, ":arith.encode #{'dong ' * 20}")
plugin.encode_cmd(m_long, "dong " * 20)
puts "10. Overlong encode output: #{m_long.replies.last}"
raise "Overlong encode was not refused" unless m_long.replies.last.include?("could never round-trip")

# 11. Clean up test scope
plugin.clear_cmd(MockMessage.new(bot, ":arith.clear"))

puts "\n=== ALL ARITHLEX TESTS PASSED ==="

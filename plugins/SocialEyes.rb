# encoding: utf-8
require 'cinch'
require_relative '../classes/Util.rb'

# Social interaction triggers and pattern reaction engine.
#
# @author [0] Core Team
class SocialEyes
  include Util::PluginHelper

  Opticon = Struct.new(:match, :callback) do
    def valid?; match.is_a?(Regexp) && callback.respond_to?(:call); end
    def test(str); str.match(match); end
    def stdout; callback.call; end
    def match!(m); self.match = m; end
    def callback!(&cb); self.callback = cb; end
  end
  def initialize(*args)
    super
    @responses = [
      { :match => /^h$/i, :response => "h" },
      { :match => /^same\s*$/i, :response => "[✔] Same" },
      { :match => /^hi$/i, :response => "yes helo" },
      { :match => /^the$/i, :response => "the" },
      { :match => /^(5 *|(5 )+)$/, :method => :five_alive },
      { :match => /good bot/i, :method => Util::Util.instance.method(:getSuccess)},
      { :match => /bad bot/i, :method => Util::Util.instance.method(:getExcuse)},
      { :match => /queed squad/i, :response => "QUEED SQUAD RE%" }, 
      { :match => /re%/i, :response => "RE% 5 EVR"  }
    ]
    @actions = @responses.map { |i| mak i }
    @cooldowns = {}
    @cooldown_seconds = 5
    @cooldown_mutex = Mutex.new
  end
  
  def five_alive
    # Only *.5ive files are banners; anything else in the directory
    # (notes, readmes) must never get posted to channel as art.
    files = Dir.glob("*.5ive", base: "etc/5ive")
    return "5" if files.empty?

    file = files.sample
    res = File.open("etc/5ive/#{file}") { |f|
      f.read
    }
    return res
  end

  def mak(spec)
    raise "no match provided" if spec[:match].nil?
    match = spec[:match]
    action = nil
    if spec[:method].is_a?(Symbol)
      spec[:method] = self.method(spec[:method])
    end
    if spec[:response] && spec[:method].nil?
      action = ->() { spec[:response] }
    elsif spec[:method].nil? || !spec[:method].respond_to?(:call)
      raise "the method provided was either missing, or not callable: #{spec[:method].inspect}"
    else
      action = spec[:method]
    end
    add_act do |act|
      act.match! match
      act.callback! &action
    end
  end

  def add_act
    act = Opticon.new
    raise "block required" unless block_given?
    yield act
    if act.valid?
      act
    else
      raise "invalid action: #{act.inspect}"
    end
  end

  def scan(msg)
    @actions.find { |i| i.test(msg) }
  end
  include Cinch::Plugin
  listen_to :message

  def listen(m)
    msg = m.message
    return if msg.nil? || msg.empty?

    action = scan(msg)
    return if action.nil?

    # Cooldown protection per trigger pattern to prevent spamming
    key = action.match.to_s
    now = Time.now.to_f
    @cooldown_mutex.synchronize do
      last_time = @cooldowns[key] || 0.0
      return if (now - last_time) < @cooldown_seconds
      @cooldowns[key] = now
    end

    response = action.stdout
    m.reply response if response && !response.to_s.empty?
  end

end



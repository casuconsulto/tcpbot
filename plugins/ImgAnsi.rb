# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util'
require_relative '../classes/PluginBase'
require_relative '../classes/ImgAnsi'

# ImgAnsi — :imgansi <url> [width] [hybrid|ascii|blocks] [dither|nodither] [truecolor]
#
# Image to ansi/ascii art. Hybrid default: flat regions render as ansi
# color blocks, detail/gradient regions as colored ascii glyphs.
# Spec: docs/IMGANSI_SPEC.md. Anyone may run it; 30s per-nick cooldown,
# one render at a time bot-wide, ssrf-guarded fetch.
class ImgAnsi < PluginBase
  COOLDOWN = 30

  cmd "imgansi <args>", desc: ":imgansi <url> [width] [hybrid|ascii|blocks] [dither|nodither] [truecolor] - image to ansi/ascii art", method: :imgansi
  cmd "ansi.img <args>", desc: ":ansi.img <url> ... - alias for :imgansi", method: :imgansi, name: "ansi.img"

  def initialize(*args)
    super
    @cooldowns = {}
    @render_lock = Mutex.new
    @rendering = false
  end

  def imgansi(m, args)
    nick = m.user.nick.downcase
    now = Time.now
    if @cooldowns[nick] && now - @cooldowns[nick] < COOLDOWN
      m.reply "#{m.user.nick}: imgansi cooldown, #{(COOLDOWN - (now - @cooldowns[nick])).ceil}s"
      return
    end

    opts = self.class.parse_args(args)
    if opts[:error]
      m.reply "#{m.user.nick}: imgansi: #{opts[:error]}"
      return
    end

    busy = @render_lock.synchronize do
      if @rendering
        true
      else
        @rendering = true
        @cooldowns[nick] = now
        false
      end
    end
    if busy
      m.reply "#{m.user.nick}: imgansi busy, try again in a bit"
      return
    end

    async(m) do
      begin
        bytes = ImgAnsiCore.fetch_image(opts[:url])
        grid = ImgAnsiCore.decode_grid(bytes, opts[:width])
        lines = ImgAnsiCore.render(grid, mode: opts[:mode], dither: opts[:dither],
                                         truecolor: opts[:truecolor])
        if lines.empty?
          m.reply "#{m.user.nick}: imgansi: nothing rendered"
        else
          send_throttled_lines(m, lines, 'imgansi')
        end
      rescue ImgAnsiCore::FetchError => e
        m.reply "#{m.user.nick}: imgansi: #{e.message}"
      ensure
        @render_lock.synchronize { @rendering = false }
      end
    end
  end

  def self.parse_args(args)
    parts = args.to_s.strip.split(/\s+/)
    url = parts.shift
    return { error: 'usage: :imgansi <url> [width] [hybrid|ascii|blocks]' } if url.nil? || url.empty?

    opts = { url: url, width: 56, mode: :hybrid, dither: nil, truecolor: false }
    parts.each do |p|
      case p.downcase
      when 'hybrid', 'ascii', 'blocks' then opts[:mode] = p.downcase.to_sym
      when 'dither' then opts[:dither] = true
      when 'nodither' then opts[:dither] = false
      when 'truecolor' then opts[:truecolor] = true
      when /\A\d+\z/ then opts[:width] = p.to_i.clamp(16, 72)
      else return { error: "unknown option #{p}" }
      end
    end
    opts
  end
end

# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util'
require_relative '../classes/PluginBase'
require_relative '../classes/ImgAnsi'

# ImgAnsi — :art.img <url> [width] [hybrid|ascii|blocks|braille] [dither|nodither]
#   [truecolor] plus img2irc-style key-value options (sad's !img2irc parity,
#   dec 16 2026): width N height N render irc|ansi|ansi24 render-mode
#   dither|blocks|ascii|hybrid|braille blocks dither,balanced contrast N
#   gamma N saturation N brightness N hue N +sharpen grayscale nograyscale
#   grayscale-tolerance N normalize
# (:art is the namespace for ansi art — oz, dec 16 2026; :imgansi and
# :ansi.img kept as aliases)
#
# Image to ansi/ascii art. Hybrid default: flat regions render as ansi
# color blocks, detail/gradient regions as colored ascii glyphs.
# Spec: docs/IMGANSI_SPEC.md. Anyone may run it; 30s per-nick cooldown,
# one render at a time bot-wide, ssrf-guarded fetch.
class ImgAnsi < PluginBase
  COOLDOWN = 30

  cmd "art.img <args>", desc: ":art.img <url> [width] [hybrid|ascii|blocks|braille] [options: render irc, contrast N, gamma N, saturation N, +sharpen, dither,balanced ...] - image to ansi/ascii art", method: :imgansi, name: "art.img"
  cmd "imgansi <args>", desc: ":imgansi <url> ... - alias for :art.img", method: :imgansi
  cmd "ansi.img <args>", desc: ":ansi.img <url> ... - alias for :art.img", method: :imgansi, name: "ansi.img"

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
      m.reply "#{m.user.nick}: art.img cooldown, #{(COOLDOWN - (now - @cooldowns[nick])).ceil}s"
      return
    end

    opts = self.class.parse_args(args)
    if opts[:error]
      m.reply "#{m.user.nick}: art.img: #{opts[:error]}"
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
      m.reply "#{m.user.nick}: art.img busy, try again in a bit"
      return
    end

    async(m) do
      begin
        bytes = ImgAnsiCore.fetch_image(opts[:url])
        grid = ImgAnsiCore.decode_grid(bytes, opts[:width], max_rows: opts[:height])
        grid = ImgAnsiCore.adjust_grid(grid, **opts[:adjust])
        lines = ImgAnsiCore.render(grid, mode: opts[:mode], dither: opts[:dither],
                                         palette: opts[:palette],
                                         nograyscale: opts[:nograyscale],
                                         grayscale_tolerance: opts[:grayscale_tolerance])
        if lines.empty?
          m.reply "#{m.user.nick}: art.img: nothing rendered"
        else
          send_art_lines(m, lines)
        end
      rescue ImgAnsiCore::FetchError => e
        m.reply "#{m.user.nick}: art.img: #{e.message}"
      ensure
        @render_lock.synchronize { @rendering = false }
      end
    end
  end

  # raw PRIVMSG per line: cinch Target#send (m.reply) splits at the
  # 512-byte irc limit, which would break width-100 art lines in half;
  # ircd.chat delivers long lines (sad's bot sends 667-919 byte lines).
  # pacing mirrors send_throttled_lines defaults (groups of 4).
  def send_art_lines(m, lines)
    target = m.channel ? m.channel.name : m.user.nick
    lines.each_slice(4).with_index do |slice, group_idx|
      sleep 1.2 if group_idx.positive?
      slice.each_with_index do |line, line_idx|
        sleep 0.35 if line_idx.positive?
        m.bot.irc.send("PRIVMSG #{target} :#{line}")
      end
    end
  end

  # accepts our flag style and sad's !img2irc key-value style:
  #   width 100 render irc render-mode dither blocks dither,balanced
  #   contrast 40 gamma 40 +sharpen saturation 10 grayscale-tolerance 0
  def self.parse_args(args)
    parts = args.to_s.strip.split(/\s+/)
    url = parts.shift
    return { error: 'usage: :art.img <url> [width] [hybrid|ascii|blocks|braille] [key value ...]' } if url.nil? || url.empty?

    opts = { url: url, width: 56, height: 36, mode: :hybrid, dither: nil,
             palette: :mirc16, nograyscale: false, grayscale_tolerance: nil,
             adjust: { brightness: 0, contrast: 0, gamma: 0, saturation: 0,
                       hue: 0, sharpen: false, grayscale: false, normalize: false } }
    i = 0
    while i < parts.length
      p = parts[i].downcase
      key, eq, val = p.partition('=')
      take = lambda do
        if eq == '='
          val
        else
          i += 1
          parts[i]&.downcase
        end
      end
      case key
      when 'hybrid', 'ascii', 'braille' then opts[:mode] = key.to_sym
      when 'blocks'
        opts[:mode] = :blocks
        take.call if eq == '=' # block types accepted, half/full used
      when 'dither'
        v = eq == '=' ? val : nil
        opts[:dither] = (v == 'balanced' ? :balanced : true)
      when 'dither,balanced' then opts[:dither] = :balanced
      when 'nodither', 'no-dither' then opts[:dither] = false
      when 'truecolor', 'ansi24' then opts[:palette] = :truecolor
      when 'irc99', '99' then opts[:palette] = :irc99
      when 'width'
        w = take.call.to_i
        return { error: 'width: positive integer' } unless w.positive?
        opts[:width] = w # no clamp (oz dec 16 2026 22:01 cst: "remove width clamp too")
      when 'height', 'rows' then opts[:height] = take.call.to_i.clamp(1, 50)
      when 'render'
        case take.call
        when 'irc', 'ansi' then opts[:palette] = :irc99 # ansi256 -> irc99 codes
        when 'ansi24', 'truecolor' then opts[:palette] = :truecolor
        when '16', 'mirc16' then opts[:palette] = :mirc16
        else return { error: 'render: irc|ansi|ansi24' }
        end
      when 'render-mode', 'render_mode'
        case take.call
        when 'dither' then opts[:mode] = :blocks; opts[:dither] = :balanced
        when 'blocks' then opts[:mode] = :blocks
        when 'ascii' then opts[:mode] = :ascii
        when 'hybrid' then opts[:mode] = :hybrid
        when 'braille' then opts[:mode] = :braille
        else return { error: 'render-mode: dither|blocks|ascii|hybrid|braille' }
        end
      when 'contrast' then opts[:adjust][:contrast] = take.call.to_f.clamp(-255, 255)
      when 'gamma' then opts[:adjust][:gamma] = take.call.to_f.clamp(-254, 254)
      when 'saturation' then opts[:adjust][:saturation] = take.call.to_f.clamp(-100, 100)
      when 'brightness' then opts[:adjust][:brightness] = take.call.to_f.clamp(-100, 100)
      when 'hue' then opts[:adjust][:hue] = take.call.to_f % 360
      when 'sharpen', '+sharpen' then opts[:adjust][:sharpen] = true
      when 'grayscale', 'greyscale' then opts[:adjust][:grayscale] = true
      when 'nograyscale', 'no-grayscale', 'nogreyscale' then opts[:nograyscale] = true
      when 'grayscale-tolerance', 'greyscale-tolerance'
        v = take.call
        opts[:grayscale_tolerance] = v.nil? ? 16 : v.to_i.clamp(0, 255)
      when 'normalize', 'normalise' then opts[:adjust][:normalize] = true
      when 'colorspace', 'colourspace'
        v = take.call
        return { error: 'colorspace: hsl|hsv|hsluv|lch' } unless %w[hsl hsv hsluv lch].include?(v)
        # accepted for parity; saturation/hue operate in hsv
      when /\A\d+\z/
        w = key.to_i
        return { error: 'width: positive integer' } unless w.positive?
        opts[:width] = w # no clamp, see above
      else return { error: "unknown option #{parts[i]}" }
      end
      i += 1
    end
    opts
  end
end

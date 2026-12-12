# frozen_string_literal: true

require 'cinch'
require 'shellwords'
require 'uri'
require 'net/http'
require_relative '../classes/Util.rb'
require_relative '../classes/Sandbox.rb'
require_relative '../classes/Toilet.rb'

# Terminal fun utilities: pure-Ruby TOIlet & FIGlet text banners with registry filters/palettes,
# cowsay speech bubbles, fortunes, and font discovery with flood-safe throttling.
#
# @author [0] Core Team
class Unixfun
  include Cinch::Plugin
  include Util::PluginHelper
  include Util::PasteMaker
  set :prefix, /^:/

  @clist = %w{unix unix.fortune unix.cowsay unix.figlet unix.toilet unix.toilet.fonts unix.toilet.filters unix.toilet.random unix.toilet.throttle}
  @@commands["unix"] = ":unix - display a random *nix fortune"
  @@commands["unix.fortune"] = ":unix.fortune - *nix fortunes"
  @@commands["unix.cowsay"] = ":unix.cowsay <string> - cowsay with speech bubble"
  @@commands["unix.figlet"] = ":unix.figlet <string> - render banner with FIGlet/TOIlet"
  @@commands["unix.toilet"] = ":unix.toilet [-f font|-r] [-F filter]... <text> - render TOIlet banner with IRC colours (-r random font, :toilet.filters lists filters/palettes)"
  @@commands["unix.toilet.fonts"] = ":unix.toilet.fonts [filter] - list 15 random fonts (or search with filter)"
  @@commands["unix.toilet.filters"] = ":unix.toilet.filters - list toilet filters and color palettes"
  @@commands["unix.toilet.random"] = ":unix.toilet.random [-F filter]... <text> - render TOIlet banner using a random font"
  @@commands["unix.toilet.throttle"] = ":unix.toilet.throttle [<param> <val>] - view or configure flood throttling for TOIlet banners"
  @@commands["toilet"] = ":toilet [-f font|-r] [-F filter]... <text> - render TOIlet banner with IRC colours (-r random font, :toilet.filters lists filters/palettes)"
  @@commands["toilet.fonts"] = ":toilet.fonts [filter] - list 15 random fonts (or search with filter)"
  @@commands["toilet.filters"] = ":toilet.filters - list toilet filters and color palettes"
  @@commands["toilet.random"] = ":toilet.random [-F filter]... <text> - render TOIlet banner using a random font"
  @@commands["toilet.throttle"] = ":toilet.throttle [<param> <val>] - view or configure flood throttling for TOIlet banners"
  @@commands["figlet"] = ":figlet <string> - invoke figlet banner with IRC formatting"
  @@commands["cowsay"] = ":cowsay <string> - invoke cowsay with string"
  @@commands["fortune"] = ":fortune - display random *nix fortune"

  # Hierarchical matches
  match /unix$/, method: :fortune
  match /unix\.fortune$/, method: :fortune
  match /unix\.cowsay (.+)/, method: :cowsay
  match /unix\.figlet (.+)/, method: :figlet
  match /unix\.toilet\.fonts(?:\s+(.+))?$/, method: :toilet_fonts
  match /unix\.toilet\.filters$/, method: :toilet_filters
  match /unix\.toilet\.random(?:\s+(.+))?$/, method: :toilet_random
  match /unix\.toilet\.throttle(?:\s+(.+))?$/, method: :toilet_throttle
  match /unix\.toilet(?:\s+(.+))?$/, method: :toilet

  # Legacy aliases
  match /fortunes?$/, method: :fortune
  match /cowsay (.+)/, method: :cowsay
  match /figlet (.+)/, method: :figlet
  match /toilet\.fonts(?:\s+(.+))?$/, method: :toilet_fonts
  match /toilet\.filters$/, method: :toilet_filters
  match /toilet\.random(?:\s+(.+))?$/, method: :toilet_random
  match /toilet\.throttle(?:\s+(.+))?$/, method: :toilet_throttle
  match /toilet(?:\s+(.+))?$/, method: :toilet

  def initialize(*args)
    super
    @toilet = Util::Toilet.new
  end

  def fortune(m)
    res = Util::Sandbox.exec_command("fortune -s", timeout_sec: 3.0, max_lines: 6)
    if res[:success]
      res[:output].each_line { |line| m.reply line.chomp }
    else
      m.reply "#{m.user.nick}: #{Util::Util.instance.getExcuse}"
    end
  end

  def cowsay(m, str)
    str = str.to_s.strip
    cmd = "cowsay -W 45 -- #{str.shellescape}"
    res = Util::Sandbox.exec_command(cmd, timeout_sec: 3.0, max_lines: 15)
    if res[:success]
      res[:output].each_line { |line| m.reply line.chomp }
    else
      bubble = ruby_cowsay(str)
      bubble.each_line { |l| m.reply l.chomp }
    end
  end

  def figlet(m, str)
    toilet(m, str)
  end

  def toilet_fonts(m, filter = nil)
    fonts = @toilet.available_fonts

    if fonts.empty?
      m.reply "#{m.user.nick}: no TOIlet/FIGlet fonts found on system or in etc/fonts/."
      return
    end

    if filter && !filter.strip.empty?
      clean_filter = filter.strip
      rx = clean_filter.start_with?("/") && clean_filter.end_with?("/") ?
        Regexp.new(clean_filter[1..-2], Regexp::IGNORECASE) :
        Regexp.new(Regexp.escape(clean_filter), Regexp::IGNORECASE) rescue /#{clean_filter}/i
      matched = fonts.select { |f| f.match?(rx) }
      if matched.empty?
        m.reply "#{m.user.nick}: no fonts matched '#{filter}'."
      elsif matched.length <= 15
        m.reply "#{m.user.nick}: #{matched.length} font(s) matched '#{filter}': " + matched.join(", ")
      else
        selection = matched.take(15).join(", ")
        m.reply "#{m.user.nick}: #{matched.length} fonts matched! First 15: #{selection}"
        title = "TOIlet/FIGlet fonts matching '#{filter}' (#{matched.length} fonts)"
        link = paste(matched.join("\n"), title)
        if link
          m.reply "#{m.user.nick}: for the rest, pls refer to: #{link}"
        else
          m.reply "#{m.user.nick}: (plus #{matched.length - 15} more)"
        end
      end
    else
      sample = fonts.sample(15).sort
      selection = sample.join(", ")
      m.reply "#{m.user.nick}: #{fonts.length} fonts available! 15 random picks: #{selection}"
      title = "TOIlet/FIGlet Fonts (#{fonts.length} available)"
      link = paste(fonts.join("\n"), title)
      if link
        m.reply "#{m.user.nick}: for the rest, pls refer to: #{link}"
      end
      m.reply "Usage: :toilet [-f font|-r] [-F filter]... <text> (:toilet.filters lists filters/palettes, :toilet.fonts <search> searches fonts)"
    end
  end

  def toilet_filters(m)
    transforms = Util::Toilet.filters.select { |_, e| e[:stage] == :transform }.keys.sort
    decorate = Util::Toilet.filters.select { |_, e| e[:stage] == :decorate }.keys.sort
    m.reply "#{m.user.nick}: filters: #{(transforms + decorate).join(', ')} " \
            "(args after a colon, e.g. -F glitch:6)"
    m.reply "#{m.user.nick}: palettes: #{@toilet.available_palettes.join(', ')} " \
            "(modes: -F neon:line, :diag, :wide; default column)"
  end

  def toilet_random(m, args)
    if args.nil? || args.strip.empty?
      m.reply "#{m.user.nick}: usage: :toilet.random [-F filter]... <text>"
      return
    end
    toilet(m, "-r #{args}")
  end

  def toilet(m, args)
    if args.nil? || args.strip.empty?
      m.reply "#{m.user.nick}: usage: :toilet [-f font|-r] [-F filter]... <text> (:toilet.filters lists filters/palettes)"
      return
    end

    tokens = Shellwords.split(args) rescue args.split
    font = nil
    random_font = false
    filters = []
    text_parts = []

    idx = 0
    while idx < tokens.length
      tok = tokens[idx]
      case tok
      when "-f", "--font"
        idx += 1
        font = tokens[idx]
      when "-r", "--random", "-rnd"
        random_font = true
      when "-F", "--filter"
        idx += 1
        filters << tokens[idx] if tokens[idx]
      else
        # --<name>[:arg] for any registered filter/palette (--neon,
        # --glitch:6, --border, ...). Unknown --words stay literal text.
        if tok.start_with?("--") && Util::Toilet.known_filter?(tok[2..-1])
          filters << tok[2..-1]
          idx += 1
          next
        end
        text_parts << tok
      end
      idx += 1
    end

    text = text_parts.join(" ")
    if text.empty?
      m.reply "#{m.user.nick}: please provide text to render (e.g. :toilet --rainbow Hello)"
      return
    end

    is_random = false
    if random_font || font.to_s.casecmp("random").zero? || font.to_s.casecmp("rnd").zero?
      avail = @toilet.available_fonts
      font = avail.empty? ? 'standard' : avail.sample
      is_random = true
    end

    # Unknown filters are a user typo, not an engine failure: say so
    # instead of silently rendering plain or falling back to the binary.
    unknown = filters.reject { |f| Util::Toilet.known_filter?(f) }
    unless unknown.empty?
      m.reply "#{m.user.nick}: unknown filter(s): #{unknown.join(', ')} " \
              "(known: #{@toilet.available_filters.join(', ')})"
      return
    end

    # Default to rainbow filter if neither font nor filters were specified
    filters << "rainbow" if filters.empty? && font.nil?

    header = is_random ? "[font: #{font}]" : nil

    # Try pure Ruby TOIlet engine first (portable, packaged fonts)
    begin
      lines = @toilet.render(text, font_name: font || 'standard', filters: filters, format: :irc)
      send_throttled_lines(m, lines, 'toilet', header: header)
      return
    rescue ArgumentError => err
      # Bad filter spec (e.g. unknown palette mode): report, don't fall back.
      m.reply "#{m.user.nick}: #{err.message}"
      return
    rescue => err
      # If a random font failed to render, try another random font
      if is_random
        fallback_font = (@toilet.available_fonts - [font]).sample || 'standard'
        header = "[font: #{fallback_font}]"
        begin
          lines = @toilet.render(text, font_name: fallback_font, filters: filters, format: :irc)
          send_throttled_lines(m, lines, 'toilet', header: header)
          return
        rescue => _
        end
      end

      # Fallback to system binary if available
      cmd_parts = ["toilet", "--irc"]
      filters.each { |f| cmd_parts << "-F" << f }
      cmd_parts << "-f" << font if font
      cmd_parts << "--" << text

      escaped_cmd = cmd_parts.map(&:shellescape).join(" ")
      res = Util::Sandbox.exec_command(escaped_cmd, timeout_sec: 4.0, max_lines: 100)
      if res[:success]
        output_lines = res[:output].split(/\r?\n/).reject { |l| l.strip.empty? }
        send_throttled_lines(m, output_lines, 'toilet', header: header)
      else
        m.reply "#{m.user.nick}: [TOIlet Error] #{err.message}"
      end
    end
  end

  private

  def ruby_cowsay(text)
    words = text.split
    lines = []
    current = ""
    words.each do |w|
      if current.length + w.length + 1 > 40
        lines << current
        current = w
      else
        current = current.empty? ? w : "#{current} #{w}"
      end
    end
    lines << current unless current.empty?

    max_w = lines.map(&:length).max || 0
    top = " " + ("_" * (max_w + 2))
    bottom = " " + ("-" * (max_w + 2))

    body = if lines.length == 1
      ["< #{lines[0].ljust(max_w)} >"]
    else
      lines.map.with_index do |l, i|
        left = (i == 0) ? "/" : (i == lines.length - 1 ? "\\" : "|")
        right = (i == 0) ? "\\" : (i == lines.length - 1 ? "/" : "|")
        "#{left} #{l.ljust(max_w)} #{right}"
      end
    end

    cow = <<~'COW'
            \   ^__^
             \  (oo)\_______
                (__)\       )\/\
                    ||----w |
                    ||     ||
    COW

    ([top] + body + [bottom, cow]).join("\n")
  end

  def toilet_throttle(m, args = nil)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}") rescue 'default'
    if args.nil? || args.strip.empty?
      cfg = Util::ThrottleManager.get(server, 'toilet')
      status = cfg[:enabled] ? "ENABLED" : "DISABLED"
      m.reply "#{m.user.nick}: [TOIlet Throttle] status: #{status} | group_size: #{cfg[:group_size]} lines | line_delay: #{cfg[:line_delay]}s | group_delay: #{cfg[:group_delay]}s (use :throttle.set toilet <param> <val> to change)"
    else
      tokens = args.strip.split(/\s+/)
      throttle_plugin = Throttle.allocate
      throttle_plugin.instance_variable_set(:@bot, m.bot)
      if tokens.length == 1 && (tokens[0] == "toggle" || tokens[0] == "on" || tokens[0] == "off")
        throttle_plugin.cmd_toggle(m, 'toilet')
      elsif tokens.length >= 2
        throttle_plugin.cmd_set(m, 'toilet', tokens[0], tokens[1])
      else
        m.reply "#{m.user.nick}: usage: :toilet.throttle or :toilet.throttle <param> <val> (e.g. :toilet.throttle enabled false)"
      end
    end
  end
end

# encoding: utf-8
module Util
  # Pure-Ruby TOIlet/FIGlet banner renderer with a filter + palette registry.
  #
  # Filters are named row transforms applied in stage order -- :transform,
  # then :decorate, then :colorize -- regardless of the order they were
  # requested in. Colorize runs last on purpose: flipping or slicing rows
  # that already contain IRC color codes would mangle the codes themselves.
  # Within a stage, filters run in the order given.
  #
  # A filter spec is a name with an optional argument, and specs chain
  # with colons the way upstream TOIlet does it: "crop:neon",
  # "glitch=3:border", "neon=line:border". The legacy tcpbot form
  # "name:arg" ("glitch:3", "neon:line") still works: a colon segment
  # that does not name a known filter is read as the previous filter's
  # argument. Use "=" when an argument could be mistaken for a filter.
  # Palettes are colorize-stage filters generated from the
  # palette registry, so every palette name is also a filter name. Palette
  # arguments pick the coloring mode: column (default, rotate every two
  # columns -- the classic rainbow/metal look), wide (every six), line
  # (one color per row), or diag (column + row). If several palettes are
  # requested the last one wins.
  #
  # Making up your own is the point:
  #
  #   Util::Toilet.register_palette("ozwave", %w[13 11 06 15])
  #   Util::Toilet.register_filter("shout", stage: :transform) { |rows| rows.map(&:upcase) }
  #
  # Registered palettes/filters are immediately usable via -F in :toilet.
  # Unknown filter names raise ArgumentError instead of silently doing
  # nothing, because a typo that renders plain text helps nobody.
  class Toilet
    # Built-in IRC color palettes. Values are two-digit IRC color codes.
    # Add new ones here, or at runtime with register_palette.
    PALETTES = {
      "rainbow"     => %w[04 07 08 09 11 12 06], # red orange yellow green cyan blue purple
      "metal"       => %w[14 15 11 10 12 11 15 14], # grays, cyan, teal, blue
      "neon"        => %w[09 11 13 12],          # light green, cyan, pink, blue
      "sunset"      => %w[04 07 08 13 06],       # red through pink to purple
      "ice"         => %w[15 11 12 10],          # light gray, cyan, blue, teal
      "toxic"       => %w[09 03 08],             # light green, green, yellow
      "candy"       => %w[13 11 08 09],          # pink, cyan, yellow, light green
      "ember"       => %w[08 07 04],             # yellow, orange, red
      "vapor"       => %w[13 06 11 15],          # vaporwave pink/purple/cyan/gray
      "phosphor"    => %w[09 03 10],            # terminal green decay
      "ultraviolet" => %w[06 13 12 02],          # purple, pink, blue, navy
      "blood"       => %w[04 05 13 14],          # red, maroon, pink, dark gray
      # casuconsulto.click site themes (ozmos343/themes), accent tokens
      # mapped to the nearest IRC colors. phosphor above is the site
      # phosphor theme. light themes (classic, paper, gameboy) are
      # mapped for dark chat backgrounds, so their ink colors carry.
      "hub"         => %w[09 11 07 04 15],       # site green, teal, amber, red, bone
      "playa"       => %w[09 11 13 14],          # green, teal, hot pink, gray
      "bbs"         => %w[12 11 09 08 04],       # ansi blue board: blue cyan green gold red
      "terminal"    => %w[10 03 08 04 15],       # solarized-dark accents
      "classic"     => %w[03 12 08 04],          # green, blue, pale gold, crimson
      "gameboy"     => %w[03 09 08],             # four greens, three IRC codes
      "c64"         => %w[06 13 09 08],          # purple ground, lavender, green, yellow
      "vhs"         => %w[13 11 09 08],          # tracking pink, cyan, green, yellow
      "paper"       => %w[03 02 07 05],          # ink green, navy, ochre, brick
      "midnight"    => %w[12 10 07 04 14],       # blue hour: blue teal brass rose gray
      "synthwave"   => %w[06 13 11 08],          # purple, hot pink, cyan, yellow
      "studio"      => %w[09 07 04 15],          # console green, amber, red, bone
      "helm"        => %w[11 10 09 08 13]        # hud cyan teal green amber pink
    }.freeze

    # Back-compat constants for anything referencing the original palettes.
    RAINBOW_COLORS = PALETTES["rainbow"]
    METAL_COLORS   = PALETTES["metal"]

    # Pipeline stages, in the order they run.
    STAGES = %i[transform decorate colorize].freeze

    # Built-in non-palette filters. Handler symbols name private instance
    # methods taking (rows, arg, ctx) and returning new rows.
    FILTERS = {
      "crop"     => { stage: :transform, handler: :filter_crop },
      "flip"     => { stage: :transform, handler: :filter_flip },
      "flop"     => { stage: :transform, handler: :filter_flop },
      "glitch"   => { stage: :transform, handler: :filter_glitch },
      "halftone" => { stage: :transform, handler: :filter_halftone },
      "border"   => { stage: :decorate,  handler: :filter_border }
    }.freeze

    @palettes = PALETTES.transform_values(&:dup)
    @filters = FILTERS.transform_values(&:dup)

    class << self
      # All registered palettes, name => array of two-digit color codes.
      def palettes
        @palettes
      end

      # All registered non-palette filters, name => {stage:, handler:}.
      def filters
        @filters
      end

      def available_palettes
        @palettes.keys.sort
      end

      # Every usable filter name, palettes included.
      def available_filters
        (@filters.keys + @palettes.keys).sort
      end

      # Expand one filter spec into [[name, arg], ...]. Colon chains
      # filters ("crop:neon"), "=" attaches an argument
      # ("neon=line:border"), and the legacy "name:arg" form still
      # works because a segment naming no known filter is consumed as
      # the previous filter's argument ("neon:line", "glitch:3:border").
      def expand_filter_spec(spec)
        segments = spec.to_s.strip.downcase.split(":").reject(&:empty?)
        specs = []
        i = 0
        while i < segments.length
          name, arg = segments[i].split("=", 2)
          arg = nil if arg.nil? || arg.empty?
          if arg.nil? && i + 1 < segments.length &&
             !available_filters.include?(segments[i + 1].split("=", 2).first)
            arg = segments[i + 1]
            i += 1
          end
          specs << [name.to_s, arg]
          i += 1
        end
        specs
      end

      # True if every filter in a spec ("neon", "glitch:3",
      # "neon=line:border") names a known filter.
      def known_filter?(spec)
        specs = expand_filter_spec(spec)
        !specs.empty? &&
          specs.all? { |name, _arg| available_filters.include?(name) }
      end

      # Registry entry for a filter name, or nil. Palettes resolve to a
      # colorize-stage entry carrying the palette name.
      def filter_entry(name)
        name = name.to_s.downcase
        return @filters[name] if @filters.key?(name)
        return { stage: :colorize, palette: name } if @palettes.key?(name)

        nil
      end

      # Register a new palette. +colors+ are IRC color codes, integers
      # 0-15 or numeric strings. The palette name becomes a filter name.
      def register_palette(name, colors)
        name = validate_registry_name(name)
        raise ArgumentError, "filter '#{name}' already exists" if @filters.key?(name)

        codes = Array(colors).map do |c|
          n = Integer(c.to_s, 10) rescue nil
          raise ArgumentError, "invalid IRC color code: #{c.inspect}" if n.nil? || n.negative? || n > 15

          format("%02d", n)
        end
        raise ArgumentError, "palette '#{name}' needs at least one color" if codes.empty?

        @palettes[name] = codes
        name
      end

      # Register a new filter. The block receives (rows, arg, ctx) --
      # arg is the part after ":" in the spec, ctx is
      # {format:, rng:, toilet:} -- and must return the new rows.
      # Blocks taking fewer arguments are called with what they accept.
      def register_filter(name, stage: :transform, &block)
        name = validate_registry_name(name)
        raise ArgumentError, "palette '#{name}' already exists" if @palettes.key?(name)
        raise ArgumentError, "unknown filter stage: #{stage.inspect}" unless STAGES.include?(stage)
        raise ArgumentError, "register_filter needs a block" unless block

        @filters[name] = { stage: stage, handler: block }
        name
      end

      private

      def validate_registry_name(name)
        clean = name.to_s.strip.downcase
        unless clean.match?(/\A[a-z0-9][a-z0-9_-]*\z/)
          raise ArgumentError, "invalid filter/palette name: #{name.inspect}"
        end

        clean
      end
    end

    def available_palettes
      self.class.available_palettes
    end

    def available_filters
      self.class.available_filters
    end

    class Font
      attr_reader :name, :hardblank, :height, :baseline, :max_length,
                  :old_layout, :comment_lines, :print_direction, :full_layout, :chars

      def initialize(file_path)
        @file_path = file_path
        @name = File.basename(file_path).sub(/\.(tlf|flf)$/i, '')
        @chars = {}
        load_font!
      end

      def load_font!
        # Fonts are UTF-8 when they contain block/box glyphs (ANSI Shadow
        # and friends). Tagging the bytes as UTF-8 preserves those glyphs;
        # converting from binary instead stripped every non-ASCII byte and
        # block fonts rendered as blank space. Genuinely invalid bytes
        # (some old fonts carry CP437/latin1) are scrubbed as before.
        raw = File.binread(@file_path).force_encoding('UTF-8')
        raw = raw.scrub('') unless raw.valid_encoding?
        lines = raw.lines
        header = lines[0]
        unless header =~ /^[tf]lf2a(.)\s+(\d+)\s+(\d+)\s+(\d+)\s+(-?\d+)\s+(\d+)(?:\s+(-?\d+)\s+(-?\d+))?/
          raise "Invalid FIGlet/TOIlet font header in #{@file_path}"
        end

        @hardblank = $1
        @height = $2.to_i
        @baseline = $3.to_i
        @max_length = $4.to_i
        @old_layout = $5.to_i
        @comment_lines = $6.to_i
        @print_direction = $7 ? $7.to_i : 0
        @full_layout = $8 ? $8.to_i : nil

        idx = 1 + @comment_lines

        # In FIGlet spec, the endmark is declared by the last character of the first line of char 32 (space)
        first_line = lines[idx].to_s.chomp("\r\n").chomp("\n")
        endmark = first_line[-1] || '@'

        # Standard ASCII characters 32 (space) through 126 (~)
        (32..126).each do |cp|
          break if idx + @height > lines.length
          char_matrix = []
          @height.times do |h|
            line = lines[idx + h].chomp("\r\n").chomp("\n")
            # Strip 1 endmark (or 2 if last line of character ends with double endmark)
            clean_line = if h == @height - 1 && line.end_with?("#{endmark}#{endmark}")
              line[0...-2]
            elsif line.end_with?(endmark)
              line[0...-1]
            else
              line
            end
            char_matrix << clean_line
          end
          @chars[cp] = char_matrix
          idx += @height
        end

        # Code-tagged extended characters (if any)
        while idx < lines.length
          tag_line = lines[idx].to_s.strip
          idx += 1
          next if tag_line.empty?
          if tag_line =~ /^(-?\d+|0x[0-9a-fA-F]+)\s*(.*)/
            raw_val = $1
            cp = raw_val.start_with?("0x", "0X") ? raw_val.to_i(16) : raw_val.to_i
            next if idx + @height > lines.length
            char_matrix = []
            @height.times do |h|
              line = lines[idx + h].chomp("\r\n").chomp("\n")
              clean_line = if h == @height - 1 && line.end_with?("#{endmark}#{endmark}")
                line[0...-2]
              elsif line.end_with?(endmark)
                line[0...-1]
              else
                line
              end
              char_matrix << clean_line
            end
            @chars[cp] = char_matrix if cp > 0
            idx += @height
          end
        end
      end

      # Computes the effective smush & kerning mode bitmask
      def smush_mode
        if @full_layout
          return @full_layout
        end

        if @old_layout == 0
          64 # Kerning / fitting only
        elsif @old_layout == -1
          0  # Full width (no fitting, no smushing)
        elsif @old_layout > 0
          # Old layout bitmask: rules 1..6 (1, 2, 4, 8, 16, 32) + horizontal fitting (64)
          @old_layout | 64
        else
          64 # Default to kerning
        end
      end

      def get_char(char)
        cp = char.ord
        matrix = @chars[cp] || @chars[char.upcase.ord] || @chars[32]
        matrix || Array.new(@height, " ")
      end
    end

    def initialize(fonts_dir = nil)
      @fonts_dir = fonts_dir || File.expand_path("../etc/fonts", __dir__)
      @fallback_dir = "/usr/share/figlet"
      @font_cache = {}
    end

    def available_fonts
      dirs = [@fonts_dir, @fallback_dir].select { |d| d && Dir.exist?(d) }
      found = []
      dirs.each do |d|
        Dir.glob("#{d}/*.{tlf,flf}").each do |f|
          found << File.basename(f).sub(/\.(tlf|flf)$/i, '')
        end
      end
      found.uniq.sort
    end

    def find_font_file(font_name)
      clean = font_name.to_s.strip.sub(/\.(tlf|flf)$/i, '')
      dirs = [@fonts_dir, @fallback_dir].select { |d| d && Dir.exist?(d) }
      dirs.each do |d|
        [".tlf", ".flf"].each do |ext|
          path = File.join(d, "#{clean}#{ext}")
          return path if File.exist?(path)
          match = Dir.glob("#{d}/*#{ext}").find { |f| File.basename(f, ext).casecmp(clean).zero? }
          return match if match
        end
      end
      nil
    end

    def random_font_name
      fonts = available_fonts
      fonts.empty? ? 'standard' : fonts.sample
    end

    def get_font(font_name = 'standard')
      font_name = 'standard' if font_name.nil? || font_name.strip.empty?
      font_name = random_font_name if font_name.to_s.downcase == 'random' || font_name.to_s.downcase == 'rnd'

      path = find_font_file(font_name)
      path ||= find_font_file('standard')
      path ||= find_font_file('slant')
      path ||= find_font_file('ascii9')

      raise "No suitable FIGlet/TOIlet font found for '#{font_name}'" unless path && File.exist?(path)

      # Cache by resolved path, not requested name: bogus names used to
      # each retain a fresh fallback Font under the bogus key, growing
      # the cache without bound. Keyed by path, retention is bounded by
      # the number of font files that actually exist.
      @font_cache[path] ||= Font.new(path)
    end

    # Renders text with spec-compliant FIGlet/TOIlet kerning, smushing, and IRC formatting.
    # +filters+ are registry specs ("border", "glitch:3", "neon:line");
    # unknown names raise ArgumentError. +rng+ seeds the glitch filter,
    # mainly so tests can be deterministic.
    def render(text, font_name: 'standard', filters: [], format: :irc, rng: nil)
      font = get_font(font_name)
      specs = Array(filters).flat_map { |f| self.class.expand_filter_spec(f) }
      unknown = specs.map(&:first).reject { |name| self.class.filter_entry(name) }
      unless unknown.empty?
        raise ArgumentError,
              "unknown toilet filter(s): #{unknown.uniq.join(', ')} " \
              "(known: #{available_filters.join(', ')})"
      end

      chars_to_render = text.to_s.chars
      return [] if chars_to_render.empty?

      # 1. Spec-compliant FIGlet kerning & smushing composition
      mode = font.smush_mode

      # Start with first character's matrix
      rows = font.get_char(chars_to_render.first).map(&:dup)

      chars_to_render[1..-1].each do |ch|
        next_matrix = font.get_char(ch)
        rows = append_char(rows, next_matrix, font, mode)
      end

      # Replace hardblanks with space AFTER kerning and smushing is complete
      rows = rows.map { |r| r.gsub(font.hardblank, ' ') }

      # Run the filter pipeline stage by stage. Within a stage, filters
      # run in the order they were requested.
      ctx = { format: format, rng: rng, toilet: self }
      STAGES.each do |stage|
        specs.each do |name, arg|
          entry = self.class.filter_entry(name)
          next unless entry[:stage] == stage

          rows = if entry[:palette]
                   if format == :irc
                     apply_irc_palette(rows, self.class.palettes[entry[:palette]], mode: arg)
                   else
                     rows
                   end
                 else
                   dispatch_filter(entry[:handler], rows, arg, ctx)
                 end
        end
      end

      rows
    end

    private

    def dispatch_filter(handler, rows, arg, ctx)
      return send(handler, rows, arg, ctx) if handler.is_a?(Symbol)

      case handler.arity
      when 0 then handler.call
      when 1 then handler.call(rows)
      when 2 then handler.call(rows, arg)
      else handler.call(rows, arg, ctx)
      end
    end

    # --- built-in transform/decorate filters ---

    def filter_crop(rows, _arg, _ctx)
      rows = rows.dup
      rows.shift while rows.first && rows.first.strip.empty?
      rows.pop while rows.last && rows.last.strip.empty?
      rows
    end

    def filter_flip(rows, _arg, _ctx)
      rows.map(&:reverse)
    end

    def filter_flop(rows, _arg, _ctx)
      rows.reverse
    end

    def filter_border(rows, _arg, _ctx)
      max_w = rows.map(&:length).max || 0
      padded = rows.map { |r| r.ljust(max_w) }
      ["┌" + ("─" * (max_w + 2)) + "┐"] +
        padded.map { |row| "│ #{row} │" } +
        ["└" + ("─" * (max_w + 2)) + "┘"]
    end

    GLITCH_NOISE = %w[░▒ ▒▓ ▓░ ░░ ▒▒].freeze

    # Slice each row sideways by a random offset and splice in a little
    # block noise. Arg is intensity (max shift in columns, 1-6, default 3):
    # -F glitch:6 is properly unhinged, -F glitch:1 is a tracking error.
    def filter_glitch(rows, arg, ctx)
      intensity = arg ? arg.to_i.clamp(1, 6) : 3
      rng = ctx[:rng] || Random.new
      rows.map do |row|
        shift = rng.rand(-intensity..intensity)
        sliced = if shift.positive?
                   (" " * shift) + row
                 elsif shift.negative?
                   row[-shift..-1] || ""
                 else
                   row.dup
                 end
        if sliced.strip.length > 4 && rng.rand < 0.35
          pos = rng.rand(0...(sliced.length - 1))
          sliced[pos, 2] = GLITCH_NOISE.sample(random: rng)
        end
        sliced.rstrip
      end
    end

    HALFTONE_SHADES = %w[░ ▒ ▓ █].freeze

    # Replace every glyph with a shade block, ramping light-to-dark across
    # the banner (-F halftone:rtl ramps the other way). Made for block
    # fonts; on ascii fonts it keeps the silhouette and loses the detail,
    # which is either a bug or the entire aesthetic depending on the day.
    def filter_halftone(rows, arg, _ctx)
      shades = arg.to_s.downcase == "rtl" ? HALFTONE_SHADES.reverse : HALFTONE_SHADES
      max_w = rows.map(&:length).max || 0
      return rows if max_w.zero?

      rows.map do |row|
        row.each_char.with_index.map do |ch, x|
          ch == " " ? ch : shades[[(x * shades.length) / max_w, shades.length - 1].min]
        end.join.rstrip
      end
    end

    # FIGlet smushing rules
    def smushem(ch1, ch2, hardblank, sm_mode)
      return ch2 if ch1.nil? || ch1 == ' '
      return ch1 if ch2.nil? || ch2 == ' '

      # Disallow smushing if either character is hardblank unless rule 6 (hardblank smushing: bit 32)
      if ch1 == hardblank || ch2 == hardblank
        if (sm_mode & 32) != 0 && ch1 == hardblank && ch2 == hardblank
          return hardblank
        end
        return nil
      end

      # Rule 1: EQUAL CHARACTERS (bit 1)
      if (sm_mode & 1) != 0 && ch1 == ch2
        return ch1
      end

      # Rule 2: UNDERSCORE (bit 2)
      if (sm_mode & 2) != 0
        underscores = "|/\\[]{}()<>"
        return ch2 if ch1 == '_' && underscores.include?(ch2)
        return ch1 if ch2 == '_' && underscores.include?(ch1)
      end

      # Rule 3: HIERARCHY (bit 4)
      # Hierarchy classes: | > /\ > [] > {} > () > <>
      if (sm_mode & 4) != 0
        h_classes = {
          '|' => 1,
          '/' => 2, '\\' => 2,
          '[' => 3, ']' => 3,
          '{' => 4, '}' => 4,
          '(' => 5, ')' => 5,
          '<' => 6, '>' => 6
        }
        c1_class = h_classes[ch1]
        c2_class = h_classes[ch2]
        if c1_class && c2_class && c1_class != c2_class
          return c1_class > c2_class ? ch1 : ch2
        end
      end

      # Rule 4: OPPOSITE BRACKET (bit 8)
      # [] -> |, {} -> |, () -> |
      if (sm_mode & 8) != 0
        pairs = [ ['[', ']'], ['{', '}'], ['(', ')'] ]
        pairs.each do |p1, p2|
          return '|' if (ch1 == p1 && ch2 == p2) || (ch1 == p2 && ch2 == p1)
        end
      end

      # Rule 5: BIG X (bit 16)
      # / and \ -> |, \ and / -> Y, > and < -> X
      if (sm_mode & 16) != 0
        return '|' if ch1 == '/' && ch2 == '\\'
        return 'Y' if ch1 == '\\' && ch2 == '/'
        return 'X' if ch1 == '>' && ch2 == '<'
      end

      # Universal horizontal smushing (bit 128 / 256)
      if (sm_mode & 128) != 0 || (sm_mode & 256) != 0
        return ch2
      end

      nil
    end

    # Determines the maximum allowable leftward shift between two character matrices
    def smush_amount(cur_rows, next_rows, font, sm_mode)
      # If neither fitting (64) nor smushing is enabled, full-width: 0 shift
      return 0 if (sm_mode & (64 | 1 | 2 | 4 | 8 | 16 | 32 | 128 | 256)) == 0

      max_shift = nil

      font.height.times do |h|
        c = cur_rows[h] || ""
        n = next_rows[h] || ""

        # Find trailing spaces on current row
        c_match = c.match(/( +)$/)
        t_spaces = c_match ? c_match[1].length : 0
        r_char = c.length > t_spaces ? c[c.length - t_spaces - 1] : nil

        # Find leading spaces on next row
        n_match = n.match(/^( +)/)
        l_spaces = n_match ? n_match[1].length : 0
        l_char = n.length > l_spaces ? n[l_spaces] : nil

        # If one row is completely empty, it can shift freely
        if r_char.nil? || l_char.nil?
          line_shift = c.length + n.length
        else
          line_shift = t_spaces + l_spaces
          # Check if sub-characters can smush by 1 extra column
          if (sm_mode & (1 | 2 | 4 | 8 | 16 | 32 | 128 | 256)) != 0
            smushed = smushem(r_char, l_char, font.hardblank, sm_mode)
            line_shift += 1 if smushed
          end
        end

        max_shift = line_shift if max_shift.nil? || line_shift < max_shift
      end

      max_shift = 0 if max_shift.nil? || max_shift < 0
      max_shift
    end

    # Appends next_rows to cur_rows with kerning/smushing shift
    def append_char(cur_rows, next_rows, font, sm_mode)
      shift = smush_amount(cur_rows, next_rows, font, sm_mode)

      merged = []
      font.height.times do |h|
        c = (cur_rows[h] || "").dup
        n = (next_rows[h] || "").dup

        if shift == 0
          merged << (c + n)
          next
        end

        overlap_start = c.length - shift
        if overlap_start < 0
          c = (" " * (-overlap_start)) + c
          overlap_start = 0
        end

        row_out = c[0...overlap_start]
        overlap_len = c.length - overlap_start

        overlap_len.times do |i|
          c_ch = c[overlap_start + i] || ' '
          n_ch = n[i] || ' '
          if c_ch == ' '
            row_out << n_ch
          elsif n_ch == ' '
            row_out << c_ch
          else
            sm = smushem(c_ch, n_ch, font.hardblank, sm_mode)
            row_out << (sm || n_ch)
          end
        end

        row_out << (n[overlap_len..-1] || "")
        merged << row_out
      end
      merged
    end

    PALETTE_MODES = %w[column wide line diag].freeze

    # Colorize rows with a palette. Modes:
    #   column - rotate every 2 columns (classic rainbow/metal look)
    #   wide   - rotate every 6 columns
    #   line   - one color per row, cycling down the banner
    #   diag   - column rotation offset by row, so color runs diagonally
    # Existing color codes are stripped first, so stacking palettes means
    # the last one wins instead of codes nesting into garbage.
    def apply_irc_palette(rows, palette, mode: nil)
      mode = (mode.nil? || mode.empty? ? "column" : mode.to_s.downcase)
      unless PALETTE_MODES.include?(mode)
        raise ArgumentError,
              "unknown palette mode: #{mode} (known: #{PALETTE_MODES.join(', ')})"
      end

      rows = rows.map { |r| r.gsub(/\x03\d{0,2}(?:,\d{1,2})?|\x0f/, "") }
      max_w = rows.map(&:length).max || 0
      return rows if max_w == 0

      step = mode == "wide" ? 6 : 2
      rows.map.with_index do |row, y|
        if mode == "line"
          next row if row.strip.empty?

          next "\x03#{palette[y % palette.length]}#{row}\x03"
        end

        out = +""
        current_col = -1
        row.each_char.with_index do |ch, x|
          if ch == ' ' || ch == "\t"
            out << ch
            next
          end
          pal_idx = ((x / step) + (mode == "diag" ? y : 0)) % palette.length
          color_code = palette[pal_idx]
          if color_code != current_col
            out << "\x03#{color_code}"
            current_col = color_code
          end
          out << ch
        end
        out << "\x03" unless current_col == -1 # Reset color at line end
        out
      end
    end
  end
end

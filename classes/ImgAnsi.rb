# frozen_string_literal: true

require 'uri'
require 'net/http'
require 'resolv'
require 'ipaddr'
require 'openssl'

# Image -> ansi/ascii art renderer + guarded fetcher for :art.img (aliases :imgansi, :ansi.img).
# Spec: docs/IMGANSI_SPEC.md
#
# Renderer is pure (pixel grid in, irc lines out) so it tests without
# rmagick or network. Grid rows are sample rows; each output cell covers
# a vertical pair (top, bottom), half-block geometry cancelling the
# ~1:2 char-cell aspect.
module ImgAnsiCore
  # mirc 0-15 palette, standard rgb values
  PALETTE = [
    [255, 255, 255], [0, 0, 0],       [0, 0, 127],     [0, 147, 0],
    [255, 0, 0],     [127, 0, 0],     [156, 0, 156],   [252, 127, 0],
    [255, 255, 0],   [0, 252, 0],     [0, 147, 147],   [0, 255, 255],
    [0, 0, 252],     [255, 0, 255],   [127, 127, 127], [210, 210, 210]
  ].freeze

  # mirc extended palette 16-98 (modern.ircdocs.horse/formatting)
  PALETTE99 = (PALETTE + %w[
    470000 472100 474700 324700 004700 00472c 004747 002747 000047 2e0047 470047 47002a
    740000 743a00 747400 517400 007400 007449 007474 004074 000074 4b0074 740074 740045
    b50000 b56300 b5b500 7db500 00b500 00b571 00b5b5 0063b5 0000b5 7500b5 b500b5 b5006b
    ff0000 ff8c00 ffff00 b2ff00 00ff00 00ffa0 00ffff 008cff 0000ff a500ff ff00ff ff0098
    ff5959 ffb459 ffff71 cfff60 6fff6f 65ffc9 6dffff 59b4ff 5959ff c459ff ff66ff ff59bc
    ff9c9c ffd39c ffff9c e2ff9c 9cff9c 9cffdb 9cffff 9cd3ff 9c9cff dc9cff ff9cff ff94d3
    000000 131313 282828 363636 4d4d4d 656565 818181 9f9f9f bcbcbc e2e2e2 ffffff
  ].map { |h| [h[0,2].to_i(16), h[2,2].to_i(16), h[4,2].to_i(16)] }).freeze

  RAMP = ' .:-=+*#%@'
  # no byte-cap downsample: width means width (oz dec 16 2026, malcom
  # "does it just ignore the arguments" — width 100 rendered 25 cells).
  # ircd.chat delivers >512-byte lines (sad's pyylmeaux width-100 lines
  # measured 667-919 bytes in #tcpdirect archive, dec 16 2026); the
  # width clamp (<=100) is the size limit. cinch Target#send would split
  # at 512, so the plugin sends raw PRIVMSG via bot.irc.
  FLAT_DIST = 42.0      # top/bottom color distance below this = flat
  EDGE_DIST = 90.0      # above this = sharp horizontal edge
  GRAD_DIST = 55.0      # neighbor gradient above this = detail

  module_function

  def luminance(rgb)
    (0.299 * rgb[0]) + (0.587 * rgb[1]) + (0.114 * rgb[2])
  end

  def color_dist(a, b)
    Math.sqrt((2.0 * (a[0] - b[0])**2) + (4.0 * (a[1] - b[1])**2) + (3.0 * (a[2] - b[2])**2))
  end

  def nearest_palette(rgb, palette: PALETTE, nograyscale: false, grayscale_tolerance: nil)
    near_gray = (rgb.max - rgb.min) <= (grayscale_tolerance || 16)
    cands = palette.each_with_index.to_a
    if nograyscale && !near_gray
      chromatic = cands.reject { |c, _i| (c.max - c.min) <= 16 }
      cands = chromatic unless chromatic.empty?
    elsif !grayscale_tolerance.nil? && near_gray
      grays = cands.select { |c, _i| (c.max - c.min) <= 16 }
      cands = grays unless grays.empty?
    end
    cands.min_by { |c, _i| color_dist(rgb, c) }[1]
  end

  # image adjustments, img2irc/photon-rs scales exactly (dec 16 2026 fix:
  # our gamma exponent was inverted vs img2irc and blew highlights white
  # at contrast 40 gamma 40). pipeline order matches img2irc default:
  # brightness -> saturation -> contrast -> hue -> gamma -> normalize ->
  # sharpen -> grayscale.
  #   brightness/saturation: hsl lighten/darken, saturate/desaturate by
  #     |v|/100 (photon colour_spaces hsl, palette Shade/Saturate)
  #   contrast: photon adjust_contrast factor 259(c+255)/(255(259-c)),
  #     c in -255..255 (40 -> 1.368)
  #   gamma: img2irc g = 1 - gamma/255, photon exponent 1/g
  #     (gamma 40 -> exp 1.186, darkens midtones slightly; gamma 0..255)
  #   hue: hsl rotate degrees
  def adjust_grid(grid, brightness: 0, contrast: 0, gamma: 0, saturation: 0,
                  hue: 0, sharpen: false, grayscale: false, normalize: false)
    g = grid.map { |row| row.map { |px| px.map(&:to_f) } }
    unless brightness.zero? && saturation.zero?
      g = g.map do |row|
        row.map do |px|
          h, s, l = rgb_to_hsl(px)
          amt = brightness.abs / 100.0
          l = brightness.positive? ? l + ((1.0 - l) * amt) : l * (1.0 - amt)
          amt = saturation.abs / 100.0
          s = saturation.positive? ? s + ((1.0 - s) * amt) : s * (1.0 - amt)
          hsl_to_rgb(h, s.clamp(0.0, 1.0), l.clamp(0.0, 1.0))
        end
      end
    end
    unless contrast.zero?
      c = contrast.clamp(-255.0, 255.0)
      factor = (259.0 * (c + 255.0)) / (255.0 * (259.0 - c))
      g = g.map { |row| row.map { |px| px.map { |v| (factor * (v - 128.0)) + 128.0 } } }
    end
    unless hue.zero?
      g = g.map do |row|
        row.map do |px|
          h, s, l = rgb_to_hsl(px)
          hsl_to_rgb((h + hue) % 360.0, s, l)
        end
      end
    end
    unless gamma.zero?
      exp = 1.0 / (1.0 - (gamma.clamp(-254.0, 254.0) / 255.0))
      g = g.map do |row|
        row.map { |px| px.map { |v| 255.0 * ((v.clamp(0, 255) / 255.0)**exp) } }
      end
    end
    if normalize
      lums = g.flatten(1).map { |px| luminance(px) }
      lo, hi = lums.minmax
      if hi > lo
        g = g.map { |row| row.map { |px| px.map { |v| (v - lo) * 255.0 / (hi - lo) } } }
      end
    end
    g = g.map { |row| row.map { |px| px.map { |v| v.round.clamp(0, 255) } } }
    g = sharpen_grid(g) if sharpen
    g = g.map { |row| row.map { |px| [luminance(px).round] * 3 } } if grayscale
    g
  end

  def rgb_to_hsl(rgb)
    r, g, b = rgb.map { |v| v.clamp(0, 255) / 255.0 }
    max, min = [r, g, b].max, [r, g, b].min
    d = max - min
    l = (max + min) / 2.0
    return [0.0, 0.0, l] if d.zero?

    s = l > 0.5 ? d / (2.0 - max - min) : d / (max + min)
    h = if max == r then 60.0 * (((g - b) / d) % 6)
        elsif max == g then 60.0 * (((b - r) / d) + 2)
        else 60.0 * (((r - g) / d) + 4)
        end
    [h, s, l]
  end

  def hsl_to_rgb(h, s, l)
    c = (1.0 - ((2.0 * l) - 1.0).abs) * s
    x = c * (1.0 - (((h / 60.0) % 2) - 1).abs)
    m = l - (c / 2.0)
    rgb = case (h / 60.0).floor % 6
          when 0 then [c, x, 0] when 1 then [x, c, 0] when 2 then [0, c, x]
          when 3 then [0, x, c] when 4 then [x, 0, c] else [c, 0, x]
          end
    rgb.map { |v| (v + m) * 255.0 }
  end

  def sharpen_grid(grid)
    grid.each_with_index.map do |row, y|
      row.each_with_index.map do |px, x|
        neigh = [[x-1,y],[x+1,y],[x,y-1],[x,y+1]].filter_map { |nx, ny| grid[ny][nx] if ny.between?(0, grid.length-1) && nx.between?(0, row.length-1) }
        px.each_with_index.map do |v, i|
          avg_n = neigh.sum { |n| n[i] } / [neigh.length, 1].max.to_f
          (v + (v - avg_n) * 0.8).round.clamp(0, 255)
        end
      end
    end
  end

  def avg(a, b)
    [(a[0] + b[0]) / 2, (a[1] + b[1]) / 2, (a[2] + b[2]) / 2]
  end

  # grid: array of rows, each row array of [r,g,b] (0-255).
  # mode: :hybrid | :ascii | :blocks. dither: nil = mode default.
  # truecolor: emit \x04RRGGBB instead of mirc codes.
  # Returns array of irc lines (strings with color codes).
  # palette: :mirc16 (default) | :irc99 (render irc) | :truecolor.
  # dither: nil=mode default | true/false | :balanced (color error diffusion).
  def render(grid, mode: :hybrid, dither: nil, truecolor: false, palette: nil,
             nograyscale: false, grayscale_tolerance: nil)
    return [] if grid.nil? || grid.empty? || grid[0].empty?

    palette ||= (truecolor ? :truecolor : :mirc16)
    dither = (mode == :ascii) if dither.nil?
    opts = { palette: palette, nograyscale: nograyscale,
             grayscale_tolerance: grayscale_tolerance }
    render_grid(grid, mode, dither, opts)
  end

  def render_grid(grid, mode, dither, opts)
    return render_braille(grid, opts) if mode == :braille

    grid = color_dither(grid, opts) if dither == :balanced
    rows = grid.length
    cols = grid[0].length
    lum = grid.map { |row| row.map { |px| luminance(px) } }
    lum = floyd_steinberg(lum) if dither == true

    lines = []
    (0...rows).step(2) do |y|
      cells = []
      cols.times do |x|
        top = grid[y][x]
        bottom = grid[y + 1] ? grid[y + 1][x] : top
        cells << cell(top, bottom, lum, grid, x, y, mode)
      end
      lines << encode_line(cells, opts)
    end
    lines
  end

  # braille: 2x4 dots per cell, luminance threshold, fg = mean color
  BRAILLE_BITS = [[0x01, 0x08], [0x02, 0x10], [0x04, 0x20], [0x40, 0x80]].freeze
  def render_braille(grid, opts)
    lines = []
    (0...grid.length).step(4) do |y|
      cells = []
      (0...grid[0].length).step(2) do |x|
        bits = 0
        pxs = []
        4.times do |dy|
          2.times do |dx|
            px = grid[y + dy] && grid[y + dy][x + dx]
            next unless px

            pxs << px
            bits |= BRAILLE_BITS[dy][dx] if luminance(px) > 96
          end
        end
        mean = pxs.empty? ? [0, 0, 0] : [0, 1, 2].map { |i| pxs.sum { |p| p[i] } / pxs.length }
        cells << [(0x2800 + bits).chr(Encoding::UTF_8), mean, nil]
      end
      lines << encode_line(cells, opts)
    end
    lines
  end

  # balanced dither: floyd-steinberg on palette quantization error (color)
  def color_dither(grid, opts)
    pal = opts[:palette] == :irc99 ? PALETTE99 : PALETTE
    work = grid.map { |row| row.map { |px| px.map(&:to_f) } }
    out = grid.map { |row| row.map(&:dup) }
    work.each_with_index do |row, y|
      row.each_with_index do |px, x|
        idx = nearest_palette(px.map { |v| v.round.clamp(0, 255) }, palette: pal,
                              nograyscale: opts[:nograyscale],
                              grayscale_tolerance: opts[:grayscale_tolerance])
        q = pal[idx]
        out[y][x] = q.dup
        err = px.each_with_index.map { |v, i| v - q[i] }
        [[x+1,y,7],[x-1,y+1,3],[x,y+1,5],[x+1,y+1,1]].each do |nx, ny, w|
          next unless ny.between?(0, work.length-1) && nx.between?(0, row.length-1)

          3.times { |i| work[ny][nx][i] += err[i] * w / 16.0 }
        end
      end
    end
    out
  end

  # returns [char, fg_rgb, bg_rgb_or_nil]
  def cell(top, bottom, lum, grid, x, y, mode)
    mean = avg(top, bottom)
    case mode
    when :blocks
      ['▀', top, bottom]
    when :ascii
      [glyph(lum, x, y), mean, nil]
    else # hybrid
      vert = color_dist(top, bottom)
      grad = neighbor_gradient(grid, x, y)
      if vert < FLAT_DIST && grad < GRAD_DIST
        ['█', mean, nil]
      elsif vert >= EDGE_DIST && grad < GRAD_DIST
        ['▀', top, bottom]
      else
        darker = luminance(top) < luminance(bottom) ? top : bottom
        [glyph(lum, x, y), mean, darker]
      end
    end
  end

  def neighbor_gradient(grid, x, y)
    # sideways only: vertical difference is the half-block's job, not detail
    grads = []
    grads << color_dist(grid[y][x], grid[y][x + 1]) if grid[y][x + 1]
    grads << color_dist(grid[y + 1][x], grid[y + 1][x + 1]) if grid[y + 1] && grid[y + 1][x + 1]
    grads.max || 0.0
  end

  def glyph(lum, x, y)
    l = (lum[y][x] + (lum[y + 1] ? lum[y + 1][x] : lum[y][x])) / 2.0
    idx = (l / 256.0 * RAMP.length).floor.clamp(0, RAMP.length - 1)
    RAMP[idx]
  end

  def floyd_steinberg(lum)
    out = lum.map(&:dup)
    levels = RAMP.length
    out.each_with_index do |row, y|
      row.each_with_index do |v, x|
        quantized = (v / 256.0 * levels).floor.clamp(0, levels - 1) * (256.0 / levels)
        err = v - quantized
        out[y][x] = quantized
        distribute(out, x + 1, y, err * 7 / 16.0)
        distribute(out, x - 1, y + 1, err * 3 / 16.0)
        distribute(out, x, y + 1, err * 5 / 16.0)
        distribute(out, x + 1, y + 1, err * 1 / 16.0)
      end
    end
    out
  end

  def distribute(lum, x, y, delta)
    return if y.negative? || y >= lum.length || x.negative? || x >= lum[y].length

    lum[y][x] += delta
  end

  # rle encode: color code only on fg/bg change
  def encode_line(cells, opts)
    truecolor = opts[:palette] == :truecolor
    pal = opts[:palette] == :irc99 ? PALETTE99 : PALETTE
    pick = lambda do |rgb|
      truecolor ? rgb : nearest_palette(rgb, palette: pal,
                                        nograyscale: opts[:nograyscale],
                                        grayscale_tolerance: opts[:grayscale_tolerance])
    end
    out = String.new(encoding: 'UTF-8')
    cur_fg = nil
    cur_bg = :unset
    cells.each do |char, fg, bg|
      fg_key = pick.call(fg)
      bg_key = bg.nil? ? nil : pick.call(bg)
      if bg_key != cur_bg
        # bg changed (incl. to/from none): full fg,bg code; 99 = default
        # bg (hardchats treats >15 as default, mirc convention agrees)
        out << color_code(fg_key, bg_key, truecolor)
        cur_fg = fg_key
        cur_bg = bg_key
      elsif fg_key != cur_fg
        # fg-only change: bg persists, emit fg alone (img2irc does same)
        out << (truecolor ? format("\x04%02X%02X%02X", *fg_key) : "\x03#{fg_key}")
        cur_fg = fg_key
      end
      out << char
    end
    out << "\x0F"
    out
  end

  # no zero-padding: \x034,12 not \x0304,12 (bytes matter at width 100)
  def color_code(fg, bg, truecolor)
    if truecolor
      return "\x0F" + format("\x04%02X%02X%02X", fg[0], fg[1], fg[2]) if bg.nil?

      format("\x04%02X%02X%02X,%02X%02X%02X", fg[0], fg[1], fg[2], bg[0], bg[1], bg[2])
    else
      "\x03#{fg},#{bg || 99}"
    end
  end

  # ---- fetch guard ----

  class FetchError < StandardError; end

  MAX_BYTES = 8 * 1024 * 1024
  MAX_REDIRECTS = 3
  TIMEOUT = 10

  def public_ip?(ip_str)
    ip = IPAddr.new(ip_str)
    return false if ip.loopback? || ip.private? || ip.link_local?

    # reserved / documentation / unspecified / multicast ranges
    v4_blocked = %w[0.0.0.0/8 100.64.0.0/10 192.0.0.0/24 192.0.2.0/24
                    198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
                    255.255.255.255/32]
    v6_blocked = %w[::/128 64:ff9b::/96 100::/64 2001:db8::/32 fc00::/7
                    fe80::/10 ff00::/8]
    blocked = ip.ipv4? ? v4_blocked : v6_blocked
    blocked.none? { |cidr| IPAddr.new(cidr).include?(ip) }
  rescue IPAddr::InvalidAddressError
    false
  end

  def validate_url!(url)
    uri = URI.parse(url.to_s)
    raise FetchError, 'only http/https urls' unless %w[http https].include?(uri.scheme)
    raise FetchError, 'missing host' if uri.host.nil? || uri.host.empty?

    addrs = Resolv.getaddresses(uri.host)
    raise FetchError, 'cannot resolve host' if addrs.empty?
    raise FetchError, 'host resolves to a non-public address' unless addrs.all? { |a| public_ip?(a) }

    uri
  rescue URI::InvalidURIError
    raise FetchError, 'bad url'
  end

  def sniff_image?(bytes)
    return false if bytes.nil? || bytes.bytesize < 12

    b = bytes.b
    b.start_with?("\x89PNG\r\n\x1A\n".b) ||
      b.start_with?("\xFF\xD8\xFF".b) ||
      b.start_with?('GIF87a') || b.start_with?('GIF89a') ||
      (b.start_with?('RIFF') && b[8, 4] == 'WEBP') ||
      b.start_with?('BM')
  end

  def fetch_image(url)
    current = url
    (MAX_REDIRECTS + 1).times do |hop|
      uri = validate_url!(current)
      body = nil
      redirect = nil
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = TIMEOUT
      http.read_timeout = TIMEOUT
      req = Net::HTTP::Get.new(uri.request_uri)
      req['User-Agent'] = 'tcpbot-imgansi/1.0'
      http.start do |h|
        h.request(req) do |res|
          if res.is_a?(Net::HTTPRedirection) && res['location']
            redirect = URI.join(current, res['location']).to_s
          elsif res.is_a?(Net::HTTPSuccess)
            ctype = res['content-type'].to_s
            if !ctype.empty? && !ctype.start_with?('image/')
              raise FetchError, "not an image (#{ctype.split(';').first})"
            end

            body = String.new(encoding: 'BINARY')
            res.read_body do |chunk|
              body << chunk
              raise FetchError, 'image too large (>8mb)' if body.bytesize > MAX_BYTES
            end
          else
            raise FetchError, "http #{res.code}"
          end
        end
      end
      if redirect
        raise FetchError, 'too many redirects' if hop == MAX_REDIRECTS

        current = redirect
        next
      end
      raise FetchError, 'not an image (bad magic bytes)' unless sniff_image?(body)

      return body
    end
  rescue FetchError
    raise
  rescue StandardError => e
    raise FetchError, e.message.to_s[0, 80]
  end

  # decode bytes -> pixel grid sized width x 2*rows, center-cropped
  # vertically to max_rows output lines. requires rmagick.
  def decode_grid(bytes, width, max_rows: 36)
    require 'rmagick'
    img = Magick::Image.from_blob(bytes).first
    raise FetchError, 'could not decode image' if img.nil?

    img = img.auto_orient
    # composite alpha on black
    if img.alpha?
      bg = Magick::Image.new(img.columns, img.rows) { |i| i.background_color = 'black' }
      img = bg.composite(img, Magick::CenterGravity, Magick::OverCompositeOp)
    end
    rows = ((width * img.rows.to_f / img.columns) / 2.0).round.clamp(1, max_rows)
    # sample height for full aspect, then center-crop to capped rows
    full_h = [((width * img.rows.to_f / img.columns)).round, 2].max
    resized = img.resize(width, full_h)
    crop_h = rows * 2
    if full_h > crop_h
      resized = resized.crop(Magick::CenterGravity, width, crop_h)
    elsif full_h.odd?
      resized = resized.resize(width, full_h + 1)
    end
    px = resized.export_pixels(0, 0, width, resized.rows, 'RGB')
    grid = px.each_slice(3).map { |r, g, b| [r >> 8, g >> 8, b >> 8] }
             .each_slice(width).to_a
    img.destroy! rescue nil
    resized.destroy! rescue nil
    grid
  end
end

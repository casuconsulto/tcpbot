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

  RAMP = ' .:-=+*#%@'
  MAX_LINE_BYTES = 440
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

  def nearest_palette(rgb)
    PALETTE.each_with_index.min_by { |p, _i| color_dist(rgb, p) }[1]
  end

  def avg(a, b)
    [(a[0] + b[0]) / 2, (a[1] + b[1]) / 2, (a[2] + b[2]) / 2]
  end

  # grid: array of rows, each row array of [r,g,b] (0-255).
  # mode: :hybrid | :ascii | :blocks. dither: nil = mode default.
  # truecolor: emit \x04RRGGBB instead of mirc codes.
  # Returns array of irc lines (strings with color codes).
  def render(grid, mode: :hybrid, dither: nil, truecolor: false)
    return [] if grid.nil? || grid.empty? || grid[0].empty?

    dither = (mode == :ascii) if dither.nil?
    lines = render_grid(grid, mode, dither, truecolor)
    # byte cap: downsample grid horizontally until lines fit irc limit
    g = grid
    while lines.any? { |l| l.bytesize > MAX_LINE_BYTES } && g[0].length > 16
      g = downsample_x(g)
      lines = render_grid(g, mode, dither, truecolor)
    end
    lines
  end

  def downsample_x(grid)
    grid.map do |row|
      row.each_slice(2).map { |pair| pair.length == 2 ? avg(pair[0], pair[1]) : pair[0] }
    end
  end

  def render_grid(grid, mode, dither, truecolor)
    rows = grid.length
    cols = grid[0].length
    lum = grid.map { |row| row.map { |px| luminance(px) } }
    lum = floyd_steinberg(lum) if dither

    lines = []
    (0...rows).step(2) do |y|
      cells = []
      cols.times do |x|
        top = grid[y][x]
        bottom = grid[y + 1] ? grid[y + 1][x] : top
        cells << cell(top, bottom, lum, grid, x, y, mode)
      end
      lines << encode_line(cells, truecolor)
    end
    lines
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
  def encode_line(cells, truecolor)
    out = String.new(encoding: 'UTF-8')
    cur_fg = nil
    cur_bg = :unset
    cells.each do |char, fg, bg|
      fg_key = truecolor ? fg : nearest_palette(fg)
      bg_key = bg.nil? ? nil : (truecolor ? bg : nearest_palette(bg))
      if fg_key != cur_fg || bg_key != cur_bg
        out << color_code(fg_key, bg_key, truecolor)
        cur_fg = fg_key
        cur_bg = bg_key
      end
      out << char
    end
    out << "\x0F"
    out
  end

  def color_code(fg, bg, truecolor)
    if truecolor
      code = format("\x04%02X%02X%02X", fg[0], fg[1], fg[2])
      code += format(",%02X%02X%02X", bg[0], bg[1], bg[2]) if bg
      code
    elsif bg
      format("\x03%02d,%02d", fg, bg)
    else
      # fg only; trailing comma+99 clears bg in mirc convention, but
      # hardchats treats >15 as default which is exactly the intent
      format("\x03%02d,99", fg)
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

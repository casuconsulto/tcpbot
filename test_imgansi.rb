# frozen_string_literal: true

# imgansi tests: ruby test_imgansi.rb (rmagick section skips if absent)
require_relative 'classes/ImgAnsi'

$failures = 0
def check(name, cond)
  if cond
    puts "ok - #{name}"
  else
    puts "FAIL - #{name}"
    $failures += 1
  end
end

def grid(w, h)
  Array.new(h) { |y| Array.new(w) { |x| yield(x, y) } }
end

def strip_codes(line)
  line.gsub(/\x03\d{0,2}(?:,\d{0,2})?|\x04[0-9A-Fa-f]{6}(?:,[0-9A-Fa-f]{6})?|\x0F/, '')
end

# palette golden
check('palette red', ImgAnsiCore.nearest_palette([255, 0, 0]) == 4)
check('palette black', ImgAnsiCore.nearest_palette([10, 10, 10]) == 1)
check('palette white', ImgAnsiCore.nearest_palette([250, 250, 250]) == 0)
check('palette teal-ish', ImgAnsiCore.nearest_palette([0, 140, 140]) == 10)

# flat image -> blocks dominate
flat = grid(40, 24) { |x, _y| x < 20 ? [200, 30, 30] : [30, 30, 200] }
lines = ImgAnsiCore.render(flat)
chars = lines.map { |l| strip_codes(l) }.join.chars
blocks = chars.count { |c| c == '█' || c == '▀' }
check('flat: 12 lines', lines.length == 12)
check("flat: blocks dominate (#{blocks}/#{chars.length})", blocks > chars.length * 0.9)
check('flat: red code present', lines.join.match?(/\x034(,|\D)/))
check('flat: reset at line end', lines.all? { |l| l.end_with?("\x0F") })

# detailed image -> glyphs dominate (noise-ish gradient)
srand(42)
detail = grid(40, 24) { |x, y| v = ((x * 37 + y * 91 + rand(120)) % 256); [v, (v * 2) % 256, 255 - v] }
lines = ImgAnsiCore.render(detail)
chars = lines.map { |l| strip_codes(l) }.join.chars
glyphs = chars.count { |c| ImgAnsiCore::RAMP.include?(c) }
check("detail: glyphs dominate (#{glyphs}/#{chars.length})", glyphs > chars.length * 0.5)

# mode flags
lines = ImgAnsiCore.render(detail, mode: :blocks)
chars = lines.map { |l| strip_codes(l) }.join.chars
check('blocks mode: all half-block', chars.all? { |c| c == '▀' })
lines = ImgAnsiCore.render(flat, mode: :ascii)
chars = lines.map { |l| strip_codes(l) }.join.chars
check('ascii mode: all ramp glyphs', chars.all? { |c| ImgAnsiCore::RAMP.include?(c) })

# sharp horizontal edge -> half-block in hybrid
edge = grid(20, 4) { |_x, y| y.even? ? [255, 255, 255] : [0, 0, 0] }
lines = ImgAnsiCore.render(edge)
check('edge: half-blocks', strip_codes(lines[0]).chars.all? { |c| c == '▀' })

# dither changes ascii output on smooth gradient
grad = grid(40, 24) { |x, _y| v = x * 255 / 39; [v, v, v] }
d = ImgAnsiCore.render(grad, mode: :ascii, dither: true)
nd = ImgAnsiCore.render(grad, mode: :ascii, dither: false)
check('dither: output differs', d != nd)

# truecolor flag
lines = ImgAnsiCore.render(flat, truecolor: true)
check('truecolor: hex codes', lines.join.match?(/\x04[0-9A-F]{6}/))

# width means width (oz dec 16 2026): no byte-cap downsample.
# width 100 blocks/irc99/noisy = 100 cells every line, bytes may exceed
# 512 (ircd.chat delivers long lines; plugin sends raw PRIVMSG).
wide = grid(100, 72) { |x, y| [(x * 53 + y * 29) % 256, (x * 97) % 256, (y * 61) % 256] }
lines = ImgAnsiCore.render(wide, mode: :blocks, palette: :irc99, dither: :balanced)
check("width100: 36 lines", lines.length == 36)
check("width100: 100 cells/line", lines.all? { |l| strip_codes(l).length == 100 })
check("width100: minimal encoding max #{lines.map(&:bytesize).max}b", lines.map(&:bytesize).max < 1000)
wide56 = grid(56, 24) { |x, y| [(x * 53 + y * 29) % 256, (x * 97) % 256, (y * 61) % 256] }
lines = ImgAnsiCore.render(wide56)
check("width56: 56 cells/line", lines.all? { |l| strip_codes(l).length == 56 })

# ssrf classification
check('ssrf loopback', !ImgAnsiCore.public_ip?('127.0.0.1'))
check('ssrf private 10', !ImgAnsiCore.public_ip?('10.0.0.5'))
check('ssrf private 192.168', !ImgAnsiCore.public_ip?('192.168.1.1'))
check('ssrf metadata link-local', !ImgAnsiCore.public_ip?('169.254.169.254'))
check('ssrf cgnat/tailnet-ish', !ImgAnsiCore.public_ip?('100.88.160.73'))
check('ssrf v6 loopback', !ImgAnsiCore.public_ip?('::1'))
check('ssrf v6 ula', !ImgAnsiCore.public_ip?('fd7a:115c:a1e0::1'))
check('ssrf public ok', ImgAnsiCore.public_ip?('93.184.216.34'))
check('ssrf garbage', !ImgAnsiCore.public_ip?('not-an-ip'))

begin
  ImgAnsiCore.validate_url!('file:///etc/passwd')
  check('url scheme rejected', false)
rescue ImgAnsiCore::FetchError
  check('url scheme rejected', true)
end
begin
  ImgAnsiCore.validate_url!('http://127.0.0.1:11434/api/tags')
  check('url loopback rejected', false)
rescue ImgAnsiCore::FetchError
  check('url loopback rejected', true)
end

# sniff
check('sniff png', ImgAnsiCore.sniff_image?("\x89PNG\r\n\x1A\n".b + ('x' * 20)))
check('sniff jpeg', ImgAnsiCore.sniff_image?("\xFF\xD8\xFF\xE0".b + ('x' * 20)))
check('sniff html rejected', !ImgAnsiCore.sniff_image?('<html><body>hi there friend</body>'))

# rmagick integration (skip if absent)
begin
  require 'rmagick'
  img = Magick::Image.new(80, 40) { |i| i.background_color = 'red' }
  blob = img.to_blob { |i| i.format = 'PNG' }
  g = ImgAnsiCore.decode_grid(blob, 40)
  check("rmagick solid: grid #{g[0].length}x#{g.length}", g[0].length == 40 && g.length == 20)
  check('rmagick solid: red pixels', g[0][0][0] > 200 && g[0][0][1] < 60)
  lines = ImgAnsiCore.render(g)
  check('rmagick solid: blocks', strip_codes(lines[0]).chars.all? { |c| c == '█' })

  tall = Magick::Image.new(40, 400) { |i| i.background_color = 'blue' }
  g2 = ImgAnsiCore.decode_grid(tall.to_blob { |i| i.format = 'PNG' }, 40)
  check("rmagick tall: height capped (#{g2.length} sample rows)", g2.length <= 72)

  trans = Magick::Image.new(20, 20) { |i| i.background_color = 'transparent' }
  g3 = ImgAnsiCore.decode_grid(trans.to_blob { |i| i.format = 'PNG' }, 20)
  check('rmagick transparent: composited dark', g3[0][0].max < 60)
rescue LoadError
  puts 'skip - rmagick not available'
end

# command naming: :art.img primary (oz dec 16 2026, :art is the ansi-art
# namespace), :imgansi + :ansi.img aliases kept
plugin_src = File.read(File.expand_path('plugins/ImgAnsi.rb', __dir__))
check('art.img primary cmd', plugin_src.include?('cmd "art.img <args>"'))
check('imgansi alias kept', plugin_src.include?('cmd "imgansi <args>"'))
check('ansi.img alias kept', plugin_src.include?('cmd "ansi.img <args>"'))
check('usage names art.img', plugin_src.include?('usage: :art.img <url>'))

# --- sad !img2irc parity options (dec 16 2026) ---
# irc99 palette
check('palette99 size', ImgAnsiCore::PALETTE99.length == 99)
lines = ImgAnsiCore.render(flat, palette: :irc99)
check('irc99: extended code used', lines.join.match?(/\x03(1[6-9]|[2-9]\d)/))
check('irc99 nearest exact', ImgAnsiCore.nearest_palette([0x47,0,0], palette: ImgAnsiCore::PALETTE99) == 16)
# nograyscale / grayscale-tolerance
check('nograyscale avoids gray', ![0,1,14,15].include?(ImgAnsiCore.nearest_palette([150,115,115], nograyscale: true)))
check('gray tolerance snaps gray', [0,1,14,15].include?(ImgAnsiCore.nearest_palette([130,128,126], grayscale_tolerance: 8)))
# adjustments
g1 = ImgAnsiCore.adjust_grid([[[100,100,100]]], brightness: 10)
check('brightness up', g1[0][0][0] > 100)
g2 = ImgAnsiCore.adjust_grid([[[200,200,200]]], contrast: 40)
check('contrast stretches', g2[0][0][0] > 200)
# img2irc gamma scale: gamma 40 -> photon exp 1/(1-40/255)=1.186,
# darkens midtones slightly (old inverted exponent blew highlights)
g3 = ImgAnsiCore.adjust_grid([[[64,64,64]]], gamma: 40)
check("gamma40 darkens midtone img2irc-style (#{g3[0][0][0]})", g3[0][0][0] < 64 && g3[0][0][0] > 40)
g3b = ImgAnsiCore.adjust_grid([[[210,185,175]]], contrast: 40, gamma: 40, saturation: 10)
check("contrast40+gamma40+saturation10 no white blowout (#{g3b[0][0].inspect})", g3b[0][0].max < 255)
g3c = ImgAnsiCore.adjust_grid([[[200,200,200]]], contrast: 40)
check("contrast40 photon factor (#{g3c[0][0][0]})", (g3c[0][0][0] - 227).abs <= 2)
g4 = ImgAnsiCore.adjust_grid([[[200,100,100]]], saturation: 50)
check('saturation spreads', (g4[0][0].max - g4[0][0].min) > 100)
g5 = ImgAnsiCore.adjust_grid([[[200,100,50]]], grayscale: true)
check('grayscale equal', g5[0][0].uniq.length == 1)
g6 = ImgAnsiCore.adjust_grid([[[255,0,0]]], hue: 120)
check('hue rotates red->green', g6[0][0][1] > 200 && g6[0][0][0] < 60)
g7 = ImgAnsiCore.adjust_grid(grid(5,5){|x,y| x==2&&y==2 ? [255,255,255] : [0,0,0]}, sharpen: true)
check('sharpen keeps peak', g7[2][2][0] >= 200)
# braille mode
lines = ImgAnsiCore.render(flat, mode: :braille)
check('braille chars', strip_codes(lines[0]).chars.all? { |c| (0x2800..0x28FF).cover?(c.ord) })
# balanced color dither differs / valid
lines = ImgAnsiCore.render(grad, mode: :blocks, dither: :balanced, palette: :irc99)
check('balanced dither renders', lines.length == 12 && lines.all? { |l| strip_codes(l).length == 40 })

check('parse: render-mode in plugin', plugin_src.include?("'render-mode'"))
check('parse: grayscale-tolerance in plugin', plugin_src.include?("'grayscale-tolerance'"))
check('parse: no width clamp', !plugin_src.include?('clamp(16, 100)'))
# width 120 honored (oz dec 16 2026 22:01 cst "remove width clamp too")
wide120 = grid(120, 72) { |x, y| [(x * 53 + y * 29) % 256, (x * 97) % 256, (y * 61) % 256] }
lines = ImgAnsiCore.render(wide120, mode: :blocks, palette: :irc99)
check("width120: 120 cells/line", lines.all? { |l| strip_codes(l).length == 120 })
puts $failures.zero? ? 'all imgansi tests passed' : "#{$failures} failures"
exit($failures.zero? ? 0 : 1)

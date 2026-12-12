# frozen_string_literal: true

# Filter + palette registry tests for Util::Toilet.
# Pure ruby, no cinch: ruby test_toilet_filters.rb

require_relative 'classes/Toilet'

$failures = []

def check(name)
  yield
  puts "  [OK] #{name}"
rescue StandardError => e
  $failures << name
  puts "  [FAIL] #{name}: #{e.class}: #{e.message}"
end

def assert(cond, msg = "assertion failed")
  raise msg unless cond
end

def assert_raises(klass)
  yield
  raise "expected #{klass}, nothing raised"
rescue klass
  true
end

def strip_codes(rows)
  rows.map { |r| r.gsub(/\x03\d{0,2}(?:,\d{1,2})?|\x0f/, "") }
end

def codes_in(rows)
  rows.join.scan(/\x03(\d{2})/).flatten.uniq
end

toilet = Util::Toilet.new
plain = toilet.render("5ive", font_name: "standard")

puts "=== registry contents ==="
check("built-in filters registered") do
  %w[crop flip flop glitch halftone border].each do |f|
    assert Util::Toilet.known_filter?(f), "missing filter #{f}"
  end
end

check("built-in palettes registered") do
  %w[rainbow metal neon sunset ice toxic candy ember vapor phosphor
     ultraviolet blood hub playa bbs terminal classic gameboy c64 vhs
     paper midnight synthwave studio helm].each do |p|
    assert toilet.available_palettes.include?(p), "missing palette #{p}"
    assert Util::Toilet.known_filter?(p), "palette #{p} is not a filter"
    assert Util::Toilet.known_filter?("#{p}:line"), "palette spec #{p}:line unknown"
  end
end

check("unknown filter is not known") do
  assert !Util::Toilet.known_filter?("sparkle")
end

puts "=== rendering ==="
check("plain render has no color codes") do
  assert codes_in(plain).empty?
end

check("neon colorizes with neon codes only, shape preserved") do
  rows = toilet.render("5ive", font_name: "standard", filters: ["neon"])
  assert (codes_in(rows) - %w[09 11 13 12]).empty?, "codes: #{codes_in(rows)}"
  assert strip_codes(rows) == plain
end

check("legacy rainbow still column mode, shape preserved") do
  rows = toilet.render("5ive", font_name: "standard", filters: ["rainbow"])
  assert (codes_in(rows) - Util::Toilet::RAINBOW_COLORS).empty?
  assert strip_codes(rows) == plain
end

check("palette modes line/diag/wide colorize, shape preserved") do
  %w[line diag wide column].each do |mode|
    rows = toilet.render("5ive", font_name: "standard", filters: ["sunset:#{mode}"])
    assert !codes_in(rows).empty?, "mode #{mode} produced no codes"
    assert strip_codes(rows) == plain, "mode #{mode} changed shape"
  end
end

check("line mode: one code per non-blank row") do
  rows = toilet.render("5ive", font_name: "standard", filters: ["ice:line"])
  rows.reject { |r| strip_codes([r]).first.strip.empty? }.each do |r|
    assert r.scan(/\x03\d{2}/).length == 1, "row has != 1 code: #{r.inspect}"
  end
end

check("unknown palette mode raises") do
  assert_raises(ArgumentError) do
    toilet.render("5ive", font_name: "standard", filters: ["neon:spiral"])
  end
end

check("colon chains filters, = attaches args, legacy name:arg survives") do
  chained = toilet.render("5ive", font_name: "standard", filters: ["crop:neon=line:border"])
  stacked = toilet.render("5ive", font_name: "standard", filters: %w[crop neon:line border])
  assert chained == stacked, "chain != stacked specs"
  legacy = toilet.render("5ive", font_name: "standard", filters: ["glitch:3:border"], rng: Random.new(5))
  modern = toilet.render("5ive", font_name: "standard", filters: ["glitch=3:border"], rng: Random.new(5))
  assert legacy == modern, "glitch:3:border != glitch=3:border"
  assert Util::Toilet.known_filter?("crop:neon")
  assert Util::Toilet.known_filter?("neon=line:border")
  assert Util::Toilet.known_filter?("neon:line")
  assert !Util::Toilet.known_filter?("sparkle:neon")
end

check("unknown filter raises and names it") do
  begin
    toilet.render("5ive", font_name: "standard", filters: ["sparkle"])
    raise "nothing raised"
  rescue ArgumentError => e
    assert e.message.include?("sparkle"), e.message
    assert e.message.include?("neon"), "error should list known filters"
  end
end

check("stacked palettes: last wins, no nested codes") do
  rows = toilet.render("5ive", font_name: "standard", filters: %w[rainbow neon])
  assert (codes_in(rows) - %w[09 11 13 12]).empty?, "codes: #{codes_in(rows)}"
  assert strip_codes(rows) == plain
end

check("stage order: transform runs before colorize regardless of request order") do
  a = toilet.render("5ive", font_name: "standard", filters: %w[neon flip border])
  b = toilet.render("5ive", font_name: "standard", filters: %w[border flip neon])
  # border is decorate (after flip), so both requests produce flip->border->neon
  assert a == b
  plain_fb = toilet.render("5ive", font_name: "standard", filters: %w[flip border])
  assert strip_codes(a) == plain_fb
end

check("glitch is deterministic with a seeded rng and changes rows") do
  a = toilet.render("5ive", font_name: "ANSI Shadow", filters: ["glitch:4"], rng: Random.new(5))
  b = toilet.render("5ive", font_name: "ANSI Shadow", filters: ["glitch:4"], rng: Random.new(5))
  assert a == b, "same seed, different glitch"
  base = toilet.render("5ive", font_name: "ANSI Shadow")
  assert a != base, "glitch changed nothing"
  assert a.length == base.length
end

check("glitch intensity clamps instead of exploding") do
  rows = toilet.render("5ive", font_name: "standard", filters: ["glitch:99"], rng: Random.new(1))
  assert rows.length == plain.length
end

check("halftone keeps silhouette, only shade glyphs") do
  base = toilet.render("5ive", font_name: "ANSI Shadow")
  rows = toilet.render("5ive", font_name: "ANSI Shadow", filters: ["halftone"])
  assert rows.length == base.length
  rows.each_with_index do |row, i|
    assert row.match?(/\A[ ░▒▓█]*\z/), "non-shade glyph in #{row.inspect}"
    row.each_char.with_index do |ch, x|
      base_ch = base[i][x] || " "
      assert (ch == " ") == (base_ch == " "), "silhouette changed at #{i},#{x}"
    end
  end
end

check("halftone:rtl ramps the other way") do
  ltr = toilet.render("5", font_name: "ANSI Shadow", filters: ["halftone"])
  rtl = toilet.render("5", font_name: "ANSI Shadow", filters: ["halftone:rtl"])
  assert ltr != rtl
end

check("unicode block fonts render their glyphs (not blank)") do
  rows = toilet.render("5ive", font_name: "ANSI Shadow")
  assert rows.join.include?("█"), "ANSI Shadow rendered blank: #{rows.inspect}"
end

puts "=== making up your own ==="
check("register_palette makes a usable filter") do
  Util::Toilet.register_palette("testpal", [13, "11", 6])
  rows = toilet.render("5ive", font_name: "standard", filters: ["testpal"])
  assert (codes_in(rows) - %w[13 11 06]).empty?, "codes: #{codes_in(rows)}"
  assert Util::Toilet.known_filter?("testpal:diag")
end

check("register_palette validates colors and names") do
  assert_raises(ArgumentError) { Util::Toilet.register_palette("badpal", [99]) }
  assert_raises(ArgumentError) { Util::Toilet.register_palette("badpal", []) }
  assert_raises(ArgumentError) { Util::Toilet.register_palette("bad name!", [13]) }
  assert_raises(ArgumentError) { Util::Toilet.register_palette("border", [13]) }
end

check("register_filter makes a usable transform, stage-ordered") do
  Util::Toilet.register_filter("testshout", stage: :transform) { |rows| rows.map(&:upcase) }
  rows = toilet.render("5ive", font_name: "standard", filters: %w[neon testshout])
  assert strip_codes(rows) == plain.map(&:upcase),
         "transform should run before colorize even when listed after it"
end

check("register_filter validates stage, block, and collisions") do
  assert_raises(ArgumentError) do
    Util::Toilet.register_filter("testx", stage: :sideways) { |rows| rows }
  end
  assert_raises(ArgumentError) { Util::Toilet.register_filter("testy") }
  assert_raises(ArgumentError) do
    Util::Toilet.register_filter("neon") { |rows| rows }
  end
end

check("filter arg passes through to registered filters") do
  Util::Toilet.register_filter("testarg", stage: :transform) do |rows, arg|
    rows.map { |r| "#{arg}#{r}" }
  end
  rows = toilet.render("5", font_name: "standard", filters: ["testarg:>> "])
  assert rows.all? { |r| r.start_with?(">> ") }
end

if $failures.empty?
  puts "\n=== ALL TOILET FILTER TESTS PASSED ==="
else
  puts "\n=== #{$failures.length} FAILURE(S): #{$failures.join(', ')} ==="
  exit 1
end

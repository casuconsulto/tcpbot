# frozen_string_literal: true

# Paste provider layer tests: fake adapters + fake http
# transport, no network, no cinch/sqlite. Run: ruby
# test_paste_providers.rb (exit 0 = pass).
#
# Pins: fallthrough order, fallback-only labeling, url host
# allowlist + crlf strip, https only, 5s timeout wrapping,
# config validation failing loud on unknown provider, title
# prepend only for no-title providers, dpaste expires=604800
# for 7d, casu token env-only.

require_relative 'classes/PasteProviders'

$failures = []
def check(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  $failures << name
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
end

def assert(cond, msg = 'assertion failed')
  raise msg unless cond
end

def assert_equal(want, got)
  raise "want #{want.inspect}, got #{got.inspect}" unless want == got
end

def assert_raises(klass)
  yield
  raise "expected #{klass}, nothing raised"
rescue klass => e
  e
end

# Fake adapter speaking the create(...) -> Result contract.
class FakeAdapter
  attr_reader :calls

  def initialize(provider, fail_with: nil)
    @provider = provider
    @fail_with = fail_with
    @calls = []
  end

  def create(content, title: nil, language: nil, expiry_days: 7)
    @calls << { content: content, title: title,
                language: language, expiry_days: expiry_days }
    raise PasteProviders::PasteError, @fail_with if @fail_with
    PasteProviders::Result.new(
      url: "https://#{@provider}.example/abc123",
      provider: @provider)
  end
end

class Maker
  include Util::PasteMaker
end

check('fallthrough order: first success wins, attempts logged') do
  casu = FakeAdapter.new('casu', fail_with: 'token missing')
  dpaste = FakeAdapter.new('dpaste')
  ix = FakeAdapter.new('ix')
  logs = []
  result = PasteProviders.create(
    'body', title: 't', order: 'casu,dpaste,ix',
    adapters: { 'casu' => casu, 'dpaste' => dpaste, 'ix' => ix },
    logger: ->(m) { logs << m })
  assert_equal 'dpaste', result.provider
  assert_equal 1, casu.calls.length
  assert_equal 1, dpaste.calls.length
  assert_equal 0, ix.calls.length
  assert logs.any? { |l| l.include?('casu failed') }, logs.inspect
  assert logs.any? { |l| l.include?('dpaste ok') }, logs.inspect
  assert logs.none? { |l| l.include?('body') }, 'content logged!'
end

check('all fail raises PasteError naming every provider') do
  adapters = { 'dpaste' => FakeAdapter.new('dpaste', fail_with: 'down'),
               'ix' => FakeAdapter.new('ix', fail_with: 'down too') }
  e = assert_raises(PasteProviders::PasteError) do
    PasteProviders.create('x', order: %w[dpaste ix],
                          adapters: adapters, logger: ->(_) {})
  end
  assert e.message.include?('dpaste: down'), e.message
  assert e.message.include?('ix: down too'), e.message
end

check('fallback-only labeling via PasteMaker#paste signature') do
  maker = Maker.new
  casu = { 'casu' => FakeAdapter.new('casu') }
  assert_equal 'https://casu.example/abc123',
               maker.paste('body', 'title', 'ruby',
                           order: 'casu', adapters: casu,
                           logger: ->(_) {})
  dpaste = { 'dpaste' => FakeAdapter.new('dpaste') }
  assert_equal 'https://dpaste.example/abc123 (via dpaste)',
               maker.paste('body', 'title', nil,
                           order: 'dpaste', adapters: dpaste,
                           logger: ->(_) {})
  ix = { 'ix' => FakeAdapter.new('ix') }
  assert_equal 'https://ix.example/abc123 (via ix)',
               maker.paste('body', nil, nil,
                           order: 'ix', adapters: ix,
                           logger: ->(_) {})
  # all fail -> nil, historical return contract
  down = { 'ix' => FakeAdapter.new('ix', fail_with: 'down') }
  assert_equal nil, maker.paste('body', nil, nil, order: 'ix',
                                adapters: down, logger: ->(_) {})
end

check('config validation fails loud on unknown provider') do
  e = assert_raises(PasteProviders::ConfigError) do
    PasteProviders.validate_order!('casu,sprunge,ix')
  end
  assert e.message.include?('sprunge'), e.message
  assert e.message.include?('casu, dpaste, ix'), e.message
  assert_raises(PasteProviders::ConfigError) do
    PasteProviders.validate_order!('')
  end
  # PasteMaker propagates it instead of returning nil
  assert_raises(PasteProviders::ConfigError) do
    Maker.new.paste('x', nil, nil, order: 'nope',
                    adapters: {}, logger: ->(_) {})
  end
end

check('config order resolution: explicit > env > config > default') do
  env = { 'PASTE_PROVIDERS' => 'ix,dpaste' }
  assert_equal %w[casu], PasteProviders.configured_order(
    'casu', config_value: 'dpaste', env: env)
  assert_equal %w[ix dpaste], PasteProviders.configured_order(
    nil, config_value: 'dpaste', env: env)
  assert_equal %w[dpaste], PasteProviders.configured_order(
    nil, config_value: 'dpaste', env: {})
  assert_equal %w[dpaste ix], PasteProviders.configured_order(
    nil, config_value: nil, env: {})
end

# Fake http transport capturing uri/form/headers.
def fake_http(status, body, capture)
  lambda do |uri, form, headers = {}|
    capture << { uri: uri, form: form, headers: headers }
    [status, body]
  end
end

check('casu adapter: title field, no prepend, token env-only') do
  capture = []
  adapter = PasteProviders::Casu.new(
    http: fake_http(200, "https://paste.casuconsulto.click/AbC12345\n",
                    capture))
  # no token -> PasteError before any request
  ENV.delete('CASU_PASTE_TOKEN')
  e = assert_raises(PasteProviders::PasteError) do
    adapter.create('body', title: 't')
  end
  assert e.message.include?('CASU_PASTE_TOKEN'), e.message
  assert_equal 0, capture.length
  ENV['CASU_PASTE_TOKEN'] = 'test-token-value'
  begin
    result = adapter.create('body', title: 'my title',
                            language: 'ruby', expiry_days: 7)
    assert_equal 'casu', result.provider
    assert_equal 'https://paste.casuconsulto.click/AbC12345',
                 result.url
    form = capture[0][:form]
    assert_equal 'body', form['content'] # title NOT prepended
    assert_equal 'my title', form['title']
    assert_equal 'ruby', form['lexer']
    assert_equal '7', form['expiry_days']
    assert_equal 'Bearer test-token-value',
                 capture[0][:headers]['Authorization']
    assert_equal 'https', capture[0][:uri].scheme
  ensure
    ENV.delete('CASU_PASTE_TOKEN')
  end
end

check('dpaste adapter: expires=604800 for 7d, title prepended') do
  capture = []
  adapter = PasteProviders::Dpaste.new(
    http: fake_http(200, '"https://dpaste.org/xyz789"', capture))
  result = adapter.create('body', title: 'my title',
                          language: 'ruby', expiry_days: 7)
  assert_equal 'https://dpaste.org/xyz789', result.url
  form = capture[0][:form]
  assert_equal '604800', form['expires']
  assert_equal "my title\n\nbody", form['content']
  assert_equal 'ruby', form['lexer']
  assert !form.key?('title'), 'dpaste.org has no title field'
  assert !form.key?('expiry_days'), 'v2 field must not be sent'
  assert_equal 'https://dpaste.org/api/', capture[0][:uri].to_s
end

check('ix adapter: https, f:1, title prepended, language ignored') do
  capture = []
  adapter = PasteProviders::Ix.new(
    http: fake_http(200, "https://ix.io/abc\n", capture))
  result = adapter.create('body', title: 't', language: 'ruby')
  assert_equal 'https://ix.io/abc', result.url
  assert_equal "t\n\nbody", capture[0][:form]['f:1']
  assert_equal 'https', capture[0][:uri].scheme
  assert_equal 'ix.io', capture[0][:uri].host
end

check('url validation: host allowlist, https, crlf strip') do
  evil = PasteProviders::Dpaste.new(
    http: fake_http(200, 'https://evil.example/xyz', []))
  e = assert_raises(PasteProviders::PasteError) { evil.create('x') }
  assert e.message.include?('not allowlisted'), e.message

  plain = PasteProviders::Dpaste.new(
    http: fake_http(200, 'http://dpaste.org/xyz', []))
  assert_raises(PasteProviders::PasteError) { plain.create('x') }

  injected = PasteProviders::Dpaste.new(
    http: fake_http(200,
                    "https://dpaste.org/xyz\r\nPRIVMSG #chan :pwned",
                    []))
  result = injected.create('x')
  assert_equal 'https://dpaste.org/xyz', result.url
  assert !result.labeled.include?("\r"), 'crlf reached label'
  assert !result.labeled.include?('PRIVMSG'), 'injection kept'

  garbage = PasteProviders::Ix.new(
    http: fake_http(200, 'not a url at all', []))
  assert_raises(PasteProviders::PasteError) { garbage.create('x') }

  http_err = PasteProviders::Ix.new(
    http: fake_http(500, 'server error', []))
  e = assert_raises(PasteProviders::PasteError) { http_err.create('x') }
  assert e.message.include?('http 500'), e.message
end

check('timeout: transport timeout wraps as PasteError, falls through') do
  slow = PasteProviders::Dpaste.new(
    http: ->(*) { raise Net::ReadTimeout })
  e = assert_raises(PasteProviders::PasteError) { slow.create('x') }
  assert e.message.include?('timeout'), e.message
  assert_equal 5, PasteProviders::TIMEOUT
  # default transport refuses non-https before connecting
  e = assert_raises(PasteProviders::PasteError) do
    PasteProviders::HttpTransport.call(
      URI.parse('http://ix.io/'), { 'f:1' => 'x' })
  end
  assert e.message.include?('non-https'), e.message
end

puts
if $failures.empty?
  puts 'all paste provider tests passed'
else
  puts "#{$failures.length} failures: #{$failures.join(', ')}"
  exit 1
end

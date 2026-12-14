# frozen_string_literal: true

# Tests for :ai.models multi-provider listing logic (classes/ModelListing.rb).
# Pure formatting/decision tests — no harness, no IRC, no paste HTTP.
# The paste path is exercised by passing a fake URL / nil, mirroring how
# Ollama#list_models calls ModelListing.reply_lines after Util::PasteMaker.

require_relative 'classes/ModelListing'

$failures = 0
def check(name, cond)
  if cond
    puts "ok - #{name}"
  else
    $failures += 1
    puts "FAIL - #{name}"
  end
end

# Fixture mirroring live state dec 13 2026: local-ollama down (laptop via
# tailscale unreachable), gemini/openrouter/groq live.
def live_groups(openrouter_count: 413)
  [
    { provider: 'local-ollama', models: [], down: true, endpoint: 'http://100.88.160.73:11434' },
    { provider: 'gemini', models: %w[gemini-flash-latest gemini-2.5-flash], active_model: 'gemini-flash-latest' },
    { provider: 'openrouter', models: (1..openrouter_count).map { |i| "vendor/model-#{i}:free" } },
    { provider: 'groq', models: %w[openai/gpt-oss-20b openai/gpt-oss-120b] }
  ]
end

# 1. Short listing stays inline, full, one line per provider, down shown.
short = [
  { provider: 'local-ollama', models: [], down: true, endpoint: 'http://100.88.160.73:11434' },
  { provider: 'groq', models: %w[openai/gpt-oss-20b openai/gpt-oss-120b] }
]
lines = ModelListing.reply_lines('oz', short)
check('short listing inline, 2 lines', lines.length == 2)
check('down provider named with endpoint', lines[0] == 'oz: local-ollama: down (http://100.88.160.73:11434 unreachable)')
check('short listing shows all models', lines[1].include?('openai/gpt-oss-20b') && lines[1].include?('openai/gpt-oss-120b'))

# 2. Long listing needs paste.
check('445-model listing needs paste', ModelListing.needs_paste?(live_groups))
check('short listing does not need paste', !ModelListing.needs_paste?(short))

# 3. Long listing + paste URL -> one summary line with counts, down, link.
lines = ModelListing.reply_lines('oz', live_groups, 'https://dpaste.org/abc123')
check('paste path is one line', lines.length == 1)
check('summary has per-provider counts', lines[0].include?('gemini 2') && lines[0].include?('openrouter 413') && lines[0].include?('groq 2'))
check('summary shows down provider + endpoint', lines[0].include?('local-ollama down http://100.88.160.73:11434'))
check('summary carries paste link', lines[0].end_with?('full list: https://dpaste.org/abc123'))

# 4. Long listing + paste failure (nil) -> truncated inline fallback.
lines = ModelListing.reply_lines('oz', live_groups, nil)
check('fallback is one line per provider', lines.length == 4)
check('fallback caps openrouter with +N more', lines[2].include?('(+407 more'))
check('fallback still shows down provider', lines[0].include?('local-ollama: down'))
check('fallback lines bounded', lines.all? { |l| l.length < 500 })

# 5. Full paste text contains every model, grouped, active marked.
text = ModelListing.full_text(live_groups)
check('paste text has all openrouter models', text.include?('vendor/model-413:free') && text.include?('vendor/model-1:free'))
check('paste text marks active', text.include?('gemini-flash-latest [ACTIVE]'))
check('paste text shows down provider', text.include?('local-ollama: down (http://100.88.160.73:11434 unreachable)'))

# 6. Scoped single provider: short inline; long scoped truncates at old cap 15.
scoped_short = [{ provider: 'groq', models: %w[a b c] }]
check('scoped short inline', ModelListing.reply_lines('oz', scoped_short) == ['oz: groq models (3): a | b | c'])
scoped_long = [{ provider: 'openrouter', models: (1..413).map { |i| "m#{i}" } }]
lines = ModelListing.reply_lines('oz', scoped_long, nil)
check('scoped long fallback cap 15', lines[0].include?('(+398 more'))

# 7. Filter label carried into summary.
lines = ModelListing.reply_lines('oz', live_groups, 'https://dpaste.org/x', 'gpt-oss')
check('filter named in summary', lines[0].include?("matching 'gpt-oss'"))

# 8. Empty-but-not-down provider.
lines = ModelListing.reply_lines('oz', [{ provider: 'gemini', models: [] }])
check('empty provider line', lines == ['oz: gemini: no live models'])

if $failures.zero?
  puts 'ALL PASS'
else
  puts "#{$failures} FAILURES"
  exit 1
end

# frozen_string_literal: true

# Live failover test against a running 343-harness.
#
# No model names are hardcoded here: providers and models are negotiated
# from the harness's live registry (`/health` + `/v1/models`) at run time,
# and each chat call passes `auto` so the harness picks the cheapest
# capable model the provider currently advertises. A provider retiring or
# renaming a model therefore cannot break this test. The only named model
# is a deliberately nonexistent one, used to force the failover path.
#
# Skips (exit 0) when no harness is reachable, so it is safe to run in CI;
# run it against a live harness for the real check.

require_relative 'classes/Util'
require_relative 'classes/CloudInference'
require_relative 'classes/TokenLedger'
require_relative 'classes/SessionManager'

puts '=== TESTING CLOUD INFERENCE & FAILOVER (negotiated models) ==='

ci = CloudInference.instance
tl = TokenLedger.instance

health = ci.cached_health
if health.nil?
  puts "SKIP: 343-harness unreachable at #{ci.harness_url}; live failover not tested."
  exit 0
end

providers = ci.live_provider_names - ['harness']
ready = providers.select { |prov| ci.ready?(prov) && tl.available_for_rotation?(prov) }
puts "1. Live providers: #{providers.join(', ')}"
puts "   Ready/in rotation: #{ready.join(', ')}"

if ready.empty?
  puts 'SKIP: no provider ready/in rotation; live failover not tested.'
  exit 0
end

# 2. Negotiated chat per ready provider: model list comes from the harness,
#    the call itself uses `auto` (harness negotiates cheapest capable).
ready.each do |prov|
  models = ci.models_for_provider(prov)
  puts "\n2. Testing #{prov} live (#{models.length} negotiated models, calling with auto)..."
  ok, ans, meta = ci.chat(prov, 'auto', [{ role: 'user', content: 'say pong' }])
  puts "   #{prov} result: ok=#{ok}, model=#{meta[:model]}, ans='#{ans}'"
  raise "#{prov} chat failed: #{ans}" unless ok
end

# 3. Cascading failover simulation: a deliberately nonexistent model must
#    fail, then failover to a ready provider with `auto` must succeed.
puts "\n3. Testing cascading failover simulation..."
bad_provider = ready.first
bad_model = 'nonexistent-model-xyz-404'
messages = [{ role: 'user', content: 'say failover works' }]

success, answer, meta = ci.chat(bad_provider, bad_model, messages)
puts "   Initial call (#{bad_provider}:#{bad_model}): success=#{success}, error='#{answer}'"
raise 'Bad model unexpectedly succeeded' if success

attempted = [bad_provider.to_s.downcase]
failover_winner = nil

ready.each do |cand_prov|
  break if success
  next if attempted.include?(cand_prov)

  puts "   Cascading failover -> trying #{cand_prov}:auto..."
  attempted << cand_prov

  fb_success, fb_answer, fb_meta = ci.chat(cand_prov, 'auto', messages)
  if fb_success
    success = true
    failover_winner = "#{cand_prov}:#{fb_meta[:model]}"
    answer = fb_answer
    meta = fb_meta
    break
  else
    puts "   Candidate #{cand_prov} also failed: #{fb_answer}"
  end
end

# Single-provider setups have no second provider to fail over to; the bad
# model failing closed is the assertion that matters there.
if ready.length > 1
  puts "   Failover succeeded via: #{failover_winner}!"
  puts "   Final answer: #{answer}"
  raise 'Cascading failover failed' unless success && failover_winner
else
  puts '   Only one ready provider; failover target unavailable, bad model failed closed.'
end

puts "\n=== ALL CLOUD INFERENCE & FAILOVER TESTS PASSED ==="

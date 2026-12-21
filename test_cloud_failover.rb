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
negotiated = ci.models_for_provider('harness')
puts "1. Live providers: #{providers.join(', ')}"
puts "   Ready/in rotation: #{ready.join(', ')}"
puts "   Negotiated models via harness: #{negotiated.length}"

# Current harness /health is a bare ok/status probe and names no providers;
# negotiation then happens entirely through /v1/models + `auto` routing
# (cheapest capable tier, no pin — oz dec 21). Fall back to the harness
# route itself instead of skipping a live, model-rich registry.
if ready.empty? && ci.ready?('harness') && !negotiated.empty?
  ready = ['harness']
  puts '   No named providers in /health; testing negotiated harness:auto route.'
end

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
puts "   Initial call (#{bad_provider}:#{bad_model}): success=#{success}, model=#{meta[:model]}, answer='#{answer}'"

# The harness may fail over internally: an unknown model succeeding via a
# different, negotiated model is failover working, not a bad-model pass.
# Only succeeding *as* the nonexistent model would be a failure.
if success
  raise 'Bad model unexpectedly succeeded as itself' if meta[:model].to_s == bad_model

  puts "   Harness failed over internally to #{meta[:model]}; cascading retry not needed."
  puts "\n=== ALL CLOUD INFERENCE & FAILOVER TESTS PASSED ==="
  exit 0
end

attempted = [bad_provider.to_s.downcase]
failover_winner = nil

# Failover candidates: other ready providers, or — when only the negotiated
# harness route is available — that same route with `auto` (the bad call
# pinned a nonexistent model; the retry pins nothing).
candidates = ready.reject { |prov| attempted.include?(prov) }
candidates = ['harness'] if candidates.empty? && ci.ready?('harness')

candidates.each do |cand_prov|
  break if success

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

puts "   Failover succeeded via: #{failover_winner}!"
puts "   Final answer: #{answer}"
raise 'Cascading failover failed' unless success && failover_winner

puts "\n=== ALL CLOUD INFERENCE & FAILOVER TESTS PASSED ==="

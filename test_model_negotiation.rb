# frozen_string_literal: true

# Offline unit tests for model negotiation in CloudInference.
#
# The harness `/health` and `/v1/models` payloads are stubbed into the
# client's caches with synthetic provider/model ids, so these tests prove
# the client reads live negotiated lists (and defaults to `auto`) without
# any hardcoded model name and without a running harness. For the live
# end-to-end check see test_cloud_failover.rb.
#
# Run: bundle exec ruby test_model_negotiation.rb

require_relative 'classes/CloudInference'

$failures = 0

def assert_eq(expected, actual, label)
  if expected == actual
    puts "ok - #{label}"
  else
    $failures += 1
    puts "FAIL - #{label}: expected #{expected.inspect}, got #{actual.inspect}"
  end
end

ci = CloudInference.instance

# Stub the negotiated registry exactly as 343-harness would serve it.
health = {
  'status' => 'ok',
  'ollama_first' => true,
  'ollama' => { 'up' => true, 'models' => ['acme-local-x:latest'], 'base_url' => 'http://127.0.0.1:11434' }
}
models = [
  { 'id' => 'acme-local-x:latest', 'owned_by' => 'local-ollama', 'supports_tools' => true },
  { 'id' => 'vendor/acme-chat-x:free', 'owned_by' => 'acme-cloud', 'supports_tools' => true },
  { 'id' => 'vendor/acme-chat-y', 'owned_by' => 'acme-cloud', 'supports_tools' => false }
]
ci.instance_variable_set(:@health_cache, health)
ci.instance_variable_set(:@health_cache_at, Time.now.to_i)
ci.instance_variable_set(:@models_cache, models)
ci.instance_variable_set(:@models_cache_at, Time.now.to_i)

# The compatibility map pins no model: default is negotiation (`auto`).
assert_eq('auto', CloudInference::PROVIDERS['harness'][:default_model],
          'harness default model is auto (negotiated)')
assert_eq([], CloudInference::PROVIDERS['harness'][:recommended_models],
          'no hardcoded recommended models')

# Provider/model lists come from the live registry, not a local table.
assert_eq(%w[local-ollama acme-cloud harness], ci.live_provider_names,
          'live provider names from /v1/models owners')
assert_eq(['vendor/acme-chat-x:free', 'vendor/acme-chat-y'],
          ci.models_for_provider('acme-cloud'),
          'models for provider from /v1/models')
assert_eq(['acme-local-x:latest'], ci.models_for_provider('ollama'),
          'ollama alias resolves to live ollama provider models')
assert_eq([], ci.models_for_provider('no-such-provider'),
          'unknown provider has no models')

# Exact model lookup finds the owning provider from the negotiated list.
assert_eq('acme-cloud', ci.find_provider_for_model('vendor/acme-chat-y'),
          'find_provider_for_model from negotiated list')
assert_eq(nil, ci.find_provider_for_model('vendor/no-such-model'),
          'find_provider_for_model rejects unknown id')

# `auto` resolves to the live local model when ollama_first is active;
# an explicit pin passes through untouched.
assert_eq('acme-local-x:latest', ci.resolve_target_model('harness', 'auto'),
          'auto resolves via live ollama models')
assert_eq('vendor/acme-chat-y', ci.resolve_target_model('acme-cloud', 'vendor/acme-chat-y'),
          'explicit model pin passes through')

# Suggestions are drawn from the negotiated candidates.
assert_eq(['vendor/acme-chat-x:free'],
          ci.suggest_models('acme-chat-x', ci.models_for_provider('acme-cloud'), limit: 1),
          'suggest_models ranks negotiated candidates')

# :ai.providers registry derives from /v1/models owners, not the dead
# /health.providers field: harness + each owner ready with model counts.
statuses = ci.provider_statuses
assert_eq(%w[harness local-ollama acme-cloud], statuses.map { |st| st[:id] },
          'provider_statuses ids from model owners')
assert_eq([true, true, true], statuses.map { |st| st[:ready] },
          'provider_statuses ready when models negotiated')
assert_eq(true, statuses.first[:name].include?('3 models, 2 providers'),
          'harness status names total models/providers')
assert_eq(true, ci.ready?('harness'), 'ready?(harness) with live models')
assert_eq(true, ci.ready?('acme-cloud'), 'ready?(owner) with live models')
assert_eq(false, ci.ready?('no-such-provider'), 'ready? rejects unknown provider')

# No negotiated models: harness reports not-ready, no phantom providers.
ci.instance_variable_set(:@models_cache, [])
ci.instance_variable_set(:@models_cache_at, Time.now.to_i)
assert_eq(['harness'], ci.live_provider_names, 'no models -> only harness route')
assert_eq(false, ci.provider_statuses.first[:ready],
          'harness not-ready with zero models')
assert_eq(false, ci.ready?('harness'), 'ready?(harness) false with zero models')

if $failures.zero?
  puts "\n=== ALL MODEL NEGOTIATION TESTS PASSED ==="
else
  puts "\n=== #{$failures} MODEL NEGOTIATION TEST(S) FAILED ==="
  exit 1
end

# frozen_string_literal: true

# Pure formatting/decision logic for :ai.models multi-provider listings.
#
# Groups are hashes:
#   { provider: 'gemini', models: ['a', 'b'], active_model: 'a' (optional),
#     down: true/false, endpoint: 'http://...' (optional, for down providers) }
#
# Short listings render inline in full. Long listings go to a paste
# (dpaste via Util::PasteMaker) with a compact per-provider summary in
# channel; if the paste fails, a truncated inline listing is used.
# This module never does I/O — the caller supplies the paste URL (or nil).
module ModelListing
  # Inline-full budget: total models and total rendered characters.
  INLINE_MAX_MODELS = 30
  INLINE_MAX_CHARS = 1200
  # Truncated fallback: models shown per provider on one IRC line.
  TRUNCATED_PER_PROVIDER = 6
  # Scoped single-provider truncated fallback keeps the old cap.
  TRUNCATED_SCOPED = 15

  module_function

  def total_models(groups)
    groups.sum { |g| (g[:models] || []).length }
  end

  def needs_paste?(groups)
    return true if total_models(groups) > INLINE_MAX_MODELS

    inline_lines('nick', groups).sum(&:length) > INLINE_MAX_CHARS
  end

  # Full listing text for the paste body: every model, grouped.
  def full_text(groups, filter = nil)
    lines = []
    lines << "ai.models#{filter ? " matching '#{filter}'" : ''} — #{total_models(groups)} models across #{groups.length} providers"
    groups.each do |g|
      lines << ''
      lines << provider_header(g)
      (g[:models] || []).each do |mod|
        lines << "  #{mod}#{mod == g[:active_model] ? ' [ACTIVE]' : ''}"
      end
    end
    lines.join("\n")
  end

  def provider_header(group)
    if group[:down]
      endpoint = group[:endpoint] ? " (#{group[:endpoint]} unreachable)" : ''
      "#{group[:provider]}: down#{endpoint}"
    elsif (group[:models] || []).empty?
      "#{group[:provider]}: no live models"
    else
      "#{group[:provider]} (#{group[:models].length}):"
    end
  end

  # One IRC line per provider, full model list.
  def inline_lines(nick, groups)
    groups.map do |g|
      models = g[:models] || []
      if g[:down] || models.empty?
        "#{nick}: #{provider_header(g)}"
      else
        display = models.map { |mod| mod == g[:active_model] ? "#{mod} [ACTIVE]" : mod }.join(' | ')
        "#{nick}: #{g[:provider]} models (#{models.length}): #{display}"
      end
    end
  end

  # One IRC line per provider, capped, with "+N more".
  def truncated_lines(nick, groups, filter = nil)
    cap = groups.length == 1 ? TRUNCATED_SCOPED : TRUNCATED_PER_PROVIDER
    groups.map do |g|
      models = g[:models] || []
      if g[:down] || models.empty?
        "#{nick}: #{provider_header(g)}"
      else
        display = models.take(cap).map { |mod| mod == g[:active_model] ? "#{mod} [ACTIVE]" : mod }.join(' | ')
        more = models.length > cap ? " (+#{models.length - cap} more#{filter ? '' : '; pass a provider or filter regex'})" : ''
        "#{nick}: #{g[:provider]} models (#{models.length}): #{display}#{more}"
      end
    end
  end

  # Compact one-line summary + paste link.
  def summary_line(nick, groups, paste_url, filter = nil)
    parts = groups.map do |g|
      if g[:down]
        endpoint = g[:endpoint] ? " #{g[:endpoint]}" : ''
        "#{g[:provider]} down#{endpoint}"
      else
        "#{g[:provider]} #{(g[:models] || []).length}"
      end
    end
    match = filter ? " matching '#{filter}'" : ''
    "#{nick}: models#{match} — #{parts.join(' | ')} — full list: #{paste_url}"
  end

  # Decision: given groups and a paste URL (nil if paste not attempted/failed),
  # return the IRC lines to reply with.
  def reply_lines(nick, groups, paste_url = nil, filter = nil)
    return inline_lines(nick, groups) unless needs_paste?(groups)
    return [summary_line(nick, groups, paste_url, filter)] if paste_url && !paste_url.empty?

    truncated_lines(nick, groups, filter)
  end
end

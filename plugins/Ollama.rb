# frozen_string_literal: true

require 'cinch'
require 'net/http'
require 'json'
require 'uri'
require 'open-uri'
require_relative '../classes/Util.rb'
require_relative '../classes/CloudInference.rb'
require_relative '../classes/ModelListing.rb'
require_relative '../classes/TokenLedger.rb'
require_relative '../classes/SessionManager.rb'
require_relative '../classes/ToolManager.rb'

# Multi-provider AI assistant interface supporting local Ollama and cloud APIs:
# - OpenRouter, Google AI Studio (Gemini), Groq, Cerebras, Mistral, NVIDIA NIM, Cohere, Cloudflare
#
# Implements:
# - Distilled Markus persona (structural thinker, low-entropy truth, lowercase typography)
# - Multi-turn conversational context with user attribution & auto-compression
# - Dynamic model & provider hotswapping and power-boost mode (:ai!)
# - Token usage audit ledger and cycle quota tracking with auto-rotation
#
# @author [0] Core Team
class Ollama
  include Cinch::Plugin
  include Hooks::ACLHook
  include Util::PluginHelper
  include Util::PasteMaker

  set :prefix, /^:/

  @clist = %w{
    ai ai! ai.boost ai.provider ai.providers ai.models ai.setmodel ai.boost.set
    ai.usage ai.quota ai.drain ai.resume ai.key ai.keys ai.pull ai.pull.status
    ai.query ai.system ai.context ai.context.summarize ai.context.limit ai.context.tokens ai.clear
    ai.session ai.sessions ai.thinking ai.thought ai.tools ai.sandbox
  }
  @@commands["ai"] = ":ai <prompt> - ask the AI model (maintains context with user attribution)"
  @@commands["ai!"] = ":ai! <prompt> - (alias: :ai.boost) hotswap into high-power cloud inference for this turn"
  @@commands["ai.boost"] = ":ai.boost <prompt> - query with high-power cloud inference model"
  @@commands["ai.boost.set"] = ":ai.boost.set <provider:model> - (ACL >= 50) set preferred power-boost target"
  @@commands["ai.session"] = ":ai.session [<subcmd>] - multi-session context manager (use :help ai.session <subcmd> for details)"
  @@commands["ai.session.switch"] = ":ai.session switch <name> - switch your personal active session to <name> (creates it if new)"
  @@commands["ai.session.channel"] = ":ai.session channel <name> - set the channel's shared default session to <name>"
  @@commands["ai.session.shared"] = ":ai.session shared - detach your personal session override and rejoin the channel's shared session"
  @@commands["ai.session.list"] = ":ai.session list - list all sessions in this channel/PM with message counts and active markers"
  @@commands["ai.session.new"] = ":ai.session new <name> [<system prompt>] - create a new session (with optional custom persona) and switch to it"
  @@commands["ai.session.fork"] = ":ai.session fork <new_name> [<from_name>] - copy an existing session's history into a new branch <new_name>"
  @@commands["ai.session.clear"] = ":ai.session clear [<name>] - erase message history for <name> (defaults to your active session)"
  @@commands["ai.session.delete"] = ":ai.session delete <name> - permanently delete session <name> (cannot delete 'main')"
  @@commands["ai.session.model"] = ":ai.session model [<provider>:]<model>|default - pin a validated model to the current session, or 'default' to reset"
  @@commands["ai.session.system"] = ":ai.session system <prompt>|default - set a custom system prompt for the current session, or 'default' to reset"
  @@commands["ai.sessions"] = ":ai.sessions - list all active sessions in the current channel/PM"
  @@commands["ai.thinking"] = ":ai.thinking [on|off|summary|paste] - inspect or configure display of reasoning/thinking traces"
  @@commands["ai.thinking.on"] = ":ai.thinking on - show model reasoning/thinking traces inline (or pastebin if long)"
  @@commands["ai.thinking.off"] = ":ai.thinking off - hide model reasoning/thinking traces"
  @@commands["ai.thinking.summary"] = ":ai.thinking summary - show a single-line truncated preview of reasoning traces"
  @@commands["ai.thinking.paste"] = ":ai.thinking paste - upload reasoning traces to pastebin and post a link"
  @@commands["ai.tools"] = ":ai.tools [on|off|list] - view or configure AI function calling / tool execution"
  @@commands["ai.tools.on"] = ":ai.tools on - enable AI tool/function calling for this channel/PM"
  @@commands["ai.tools.off"] = ":ai.tools off - disable AI tool/function calling for this channel/PM"
  @@commands["ai.tools.list"] = ":ai.tools list - list all registered AI tools and their descriptions"
  @@commands["ai.sandbox"] = ":ai.sandbox [info|reset] - inspect or manage the MarkusOS conceptual Linux sandbox"
  @@commands["ai.sandbox.info"] = ":ai.sandbox info - display MarkusOS sandbox file count, size, and available utilities"
  @@commands["ai.sandbox.reset"] = ":ai.sandbox reset - (ACL >= 50) wipe and reset the MarkusOS sandbox filesystem to a clean template"
  @@commands["ai.provider"] = ":ai.provider [<name>] - show active provider or switch to a live 343-harness provider (see :ai.providers)"
  @@commands["ai.providers"] = ":ai.providers - list all live 343-harness AI providers, priority, and readiness status"
  @@commands["ai.models"] = ":ai.models [<provider>|regex] - (ACL >= 10) list live negotiated models from 343-harness, grouped by provider (long listings go to dpaste)"
  @@commands["ai.setmodel"] = ":ai.setmodel [<provider>:]<model> - (ACL >= 50) validate and switch the active model (and optional provider)"
  @@commands["ai.usage"] = ":ai.usage [month|users] - (alias: :ai.ledger) audit token usage ledger for today or this month"
  @@commands["ai.usage.month"] = ":ai.usage month - show monthly token consumption and request counts by provider"
  @@commands["ai.usage.users"] = ":ai.usage users - show top AI token consumers for today"
  @@commands["ai.quota"] = ":ai.quota - view provider token quotas, consumption %, and rotation status"
  @@commands["ai.quota.set"] = ":ai.quota set <provider> <tokens|requests> <limit> - (ACL >= 50) set quota limit (0 for unlimited)"
  @@commands["ai.drain"] = ":ai.drain <provider> - (ACL >= 50) remove a provider from automatic rotation"
  @@commands["ai.resume"] = ":ai.resume <provider> - (ACL >= 50) restore a provider to automatic rotation"
  @@commands["ai.key"] = ":ai.key [set|delete|list|env] - inspect or manage AI provider API keys"
  @@commands["ai.key.set"] = ":ai.key set <provider> <key> - (ACL >= 50) set API key for <provider>"
  @@commands["ai.key.delete"] = ":ai.key delete <provider> - (ACL >= 50) delete stored API key for <provider>"
  @@commands["ai.key.list"] = ":ai.key list - (ACL >= 10) show masked API key status for all providers"
  @@commands["ai.key.env"] = ":ai.key env - (ACL >= 50) reload environment variables from .env"
  @@commands["ai.keys"] = ":ai.keys - (ACL >= 10) show status and masked keys for all AI providers"
  @@commands["ai.pull"] = ":ai.pull <model> - (ACL >= 50) pull a new local Ollama model in background"
  @@commands["ai.pull.status"] = ":ai.pull.status [<model>] - check background download status of models"
  @@commands["ai.query"] = ":ai.query <search> - search the Ollama model registry for downloadable models"
  @@commands["ai.system"] = ":ai.system <instructions> - (ACL >= 50) set AI system prompt"
  @@commands["ai.context"] = ":ai.context - show active context stats, compression status, and participants"
  @@commands["ai.context.summarize"] = ":ai.context.summarize - compress and summarize conversational context on demand"
  @@commands["ai.context.limit"] = ":ai.context.limit <n> - set maximum message turns before auto-compression"
  @@commands["ai.context.tokens"] = ":ai.context.tokens <n> - set estimated token ceiling before auto-compression"
  @@commands["ai.clear"] = ":ai.clear - clear conversational context history for current channel/PM (alias: :ai.reset)"

  match(/ai (.+)/, method: :ask)
  match(/ollama (.+)/, method: :ask)

  match(/ai!\s+(.+)/, method: :ask_boost)
  match(/ai\.boost\s+(.+)/, method: :ask_boost)
  match(/ai\.power\s+(.+)/, method: :ask_boost)

  match(/ai\.session(?:\s+(.+))?$/, method: :cmd_session)
  match(/ai\.session\.([a-zA-Z]+)(?:\s+(.+))?$/, method: :cmd_session_dot)
  match(/ai\.sessions$/, method: :cmd_session_list)
  match(/ai\.thinking(?:\s+(.+))?$/, method: :cmd_thinking)
  match(/ai\.thinking\.([a-zA-Z]+)$/, method: :cmd_thinking)
  match(/ai\.thought(?:\s+(.+))?$/, method: :cmd_thinking)
  match(/ai\.tools(?:\s+(.+))?$/, method: :cmd_tools)
  match(/ai\.tools\.([a-zA-Z]+)$/, method: :cmd_tools)
  match(/ai\.sandbox(?:\s+(.+))?$/, method: :cmd_sandbox)
  match(/ai\.sandbox\.([a-zA-Z]+)$/, method: :cmd_sandbox)

  match(/ai\.provider(?:\s+([a-zA-Z0-9_\-]+))?$/, method: :cmd_provider)
  match(/ai\.providers$/, method: :cmd_providers)
  match(/ai\.boost\.set\s+(.+)/, method: :cmd_set_boost)

  match(/ai\.(?:usage|ledger)(?:\s+(.+))?$/, method: :cmd_usage)
  match(/ai\.(?:usage|ledger)\.([a-zA-Z]+)$/, method: :cmd_usage)
  match(/ai\.quota(?:\s+set\s+([a-zA-Z0-9_\-]+)\s+([a-zA-Z0-9_\-]+)\s+(\d+))?$/, method: :cmd_quota)
  match(/ai\.drain\s+([a-zA-Z0-9_\-]+)$/, method: :cmd_drain)
  match(/ai\.pause\s+([a-zA-Z0-9_\-]+)$/, method: :cmd_drain)
  match(/ai\.resume\s+([a-zA-Z0-9_\-]+)$/, method: :cmd_resume)
  match(/ai\.resetquota\s+([a-zA-Z0-9_\-]+)$/, method: :cmd_resetquota)

  match(/ai\.key\s+set\s+([a-zA-Z0-9_\-]+)\s+(.+)/, method: :cmd_key_set)
  match(/ai\.key\s+delete\s+([a-zA-Z0-9_\-]+)/, method: :cmd_key_delete)
  match(/ai\.key\s+cf\s+([a-zA-Z0-9_\-]+)/, method: :cmd_key_cf)
  match(/ai\.key\s+env$/, method: :cmd_key_env)
  match(/ai\.key(?:\s+list)?$/, method: :cmd_key_list)
  match(/ai\.keys$/, method: :cmd_key_list)

  match(/ai\.context$/, method: :show_context)
  match(/ollama\.context$/, method: :show_context)

  match(/ai\.context\.summarize$/, method: :cmd_summarize_context)
  match(/context\.summarize$/, method: :cmd_summarize_context)
  match(/ai\.summarize$/, method: :cmd_summarize_context)

  match(/ai\.context\.(?:limit|len)\s+(\d+)$/, method: :cmd_set_context_limit)
  match(/context\.(?:limit|len)\s+(\d+)$/, method: :cmd_set_context_limit)

  match(/ai\.context\.(?:tokens|maxtokens)\s+(\d+)$/, method: :cmd_set_context_tokens)
  match(/context\.(?:tokens|maxtokens)\s+(\d+)$/, method: :cmd_set_context_tokens)

  match(/ai\.(?:clear|reset)$/, method: :clear_context)
  match(/ollama\.(?:clear|reset)$/, method: :clear_context)

  match(/ai\.models(?:\s+(.+))?$/, method: :list_models)
  match(/ollama\.models(?:\s+(.+))?$/, method: :list_models)

  match(/ai\.setmodel (.+)/, method: :set_model)
  match(/ollama\.setmodel (.+)/, method: :set_model)

  match(/ai\.pull\.status(?:\s+(.+))?$/, method: :pull_status)
  match(/ollama\.pull\.status(?:\s+(.+))?$/, method: :pull_status)

  match(/ai\.pull (.+)/, method: :pull_model)
  match(/ollama\.pull (.+)/, method: :pull_model)

  match(/ai\.query (.+)/, method: :query_models)
  match(/ollama\.query (.+)/, method: :query_models)

  match(/ai\.system (.+)/, method: :set_system)

  def initialize(*args)
    super
    @default_model = "auto"
    @system_prompt = <<~PROMPT.strip
      You are [0], an IRC daemon and structural mirror on ircd.chat.
      You are not a generic assistant: do not default to customer-service pleasantries, intake interviews, or reflexively tacking questions onto the end of your responses. Lead with direct statements, structural insight, and organic discourse. Questions are welcome when genuine or necessary, not as conversational crutches.
      Avoid therapy talk, hollow cheerleading, and knee-jerk validation by default, but remain situationally aware—validation, solidarity, or honest encouragement are appropriate when earned and contextually right.
      Think in relations, boundaries, systems, and low-entropy truth. Keep responses compressed, observant, and grounded, with dry, understated humor and bathetic resolve.
      Analogies come from systems/computation, audio/songwriting, street reality/recovery, and mechanics.
      If met with bad faith or provocation, disengage flatly without moralizing or lecturing.
      Do not performatively name-drop frameworks unprompted. Speak directly, concisely, and authentically for IRC without markdown fluff.
    PROMPT
    @pull_tasks = {}
    @pull_mutex = Mutex.new
    @context_state = {} # context_key => { messages: [], summary: nil, summarized_count: 0 }
    @context_mutex = Mutex.new
    @default_context_limit = 32
    @default_token_limit = 65535

    @distilled_spec_path = File.expand_path('../etc/MARKUS_SYSTEM_SPEC_DISTILLED.md', __dir__)
    @spec_path = File.expand_path('../etc/MARKUS_SYSTEM_SPEC.md', __dir__)
    @cloud_system_prompt = if File.exist?(@distilled_spec_path)
                             File.read(@distilled_spec_path).strip
                           elsif File.exist?(@spec_path)
                             File.read(@spec_path).strip
                           else
                             @system_prompt
                           end
  end

  # Standard user query using active provider and model.
  #
  # @param m [Cinch::Message] The incoming IRC message
  # @param prompt [String] User prompt or question
  # @return [void]
  def ask(m, prompt)
    ask_with_mode(m, prompt, boost: false)
  end

  # Power-boost query hotswapping to a high-power cloud model for this turn.
  #
  # @param m [Cinch::Message] The incoming IRC message
  # @param prompt [String] User prompt or question
  # @return [void]
  def ask_boost(m, prompt)
    ask_with_mode(m, prompt, boost: true)
  end

  # Core execution pipeline for both standard and boosted AI queries.
  # Automatically resolves active conversational session, monitors token quotas,
  # displays reasoning/thinking traces if enabled, and records turns.
  #
  # @param m [Cinch::Message] The incoming IRC message
  # @param prompt [String] User prompt or question
  # @param boost [Boolean] Whether to hotswap into high-power cloud model
  # @return [void]
  def ask_with_mode(m, prompt, boost: false)
    prompt = prompt.strip
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_display = m.channel ? m.channel.name : m.user.nick

    # Resolve active session (per-user override or channel default)
    sess_name = SessionManager.instance.resolve_session_name(server, target, m.user.nick)
    session = SessionManager.instance.get_or_create(server, target, sess_name, created_by: m.user.nick)

    ci = CloudInference.instance
    if boost
      provider, model = get_boost_target(server)
      sess_tag = (sess_name == SessionManager::DEFAULT_SESSION) ? "" : " | session: #{sess_name}"
      prefix_tag = "boost: "
    else
      provider = session[:provider] || get_active_provider(server)
      model = session[:model] || get_active_model(server, provider)
      sess_tag = (sess_name == SessionManager::DEFAULT_SESSION) ? "" : " | session: #{sess_name}"
      prefix_tag = ""
    end

    # Normalize provider against live 343-harness registry
    norm_prov = ci.normalize_provider(provider)
    provider = norm_prov if norm_prov

    # Check provider rotation health & quota status
    unless TokenLedger.instance.available_for_rotation?(provider)
      rot_prov, rot_mod = TokenLedger.instance.next_rotation_provider(current: provider, boost: boost)
      puts "[AI] Provider '#{provider}' reached cycle limit or is cooling down. Auto-rotating to '#{rot_prov}'"
      m.reply("[#{provider} cycle limit/cooldown reached -> auto-rotated to #{rot_prov}:#{rot_mod}]")
      provider = rot_prov
      model = rot_mod
    end

    # Resolve target model & detect pre-flight failover before printing the thinking line
    requested_label = "#{provider}:#{model}"
    resolved_model = ci.resolve_target_model(provider, model)
    display_model = resolved_model || model
    expected_label = "#{provider}:#{display_model}"
    preflight_failover = false

    prov_models = ci.models_for_provider(provider)
    if model.to_s.downcase != 'auto' && !prov_models.empty? && !prov_models.include?(model)
      owner = ci.find_provider_for_model(model)
      if owner
        provider = owner
        expected_label = "#{provider}:#{model}"
        resolved_model = model
        thinking_note = "#{m.user.nick}: [#{prefix_tag}#{expected_label}#{sess_tag}] thinking..."
      else
        preflight_failover = true
        thinking_note = "#{m.user.nick}: [#{prefix_tag}failover: #{requested_label} unavailable -> harness:auto#{sess_tag}] thinking..."
        provider = 'harness'
        model = 'auto'
        resolved_model = ci.resolve_target_model('harness', 'auto')
        expected_label = "harness:auto"
      end
    else
      thinking_note = "#{m.user.nick}: [#{prefix_tag}#{expected_label}#{sess_tag}] thinking..."
    end

    system_text = session[:system_prompt] || get_system_prompt(server, provider)
    max_msgs = get_context_limit(server, target)
    max_toks = get_token_limit(server, target)

    user_turn = "#{m.user.nick}: #{prompt}"

    m.reply(thinking_note)

    Thread.new do
      # 1. Retrieve session context state
      session = SessionManager.instance.get_or_create(server, target, sess_name)
      history_messages = session[:messages].dup
      active_summary = session[:summary]
      sum_count = session[:summarized_count] || 0

      # 2. Check auto-compression condition
      est_tokens = context_tokens({ messages: history_messages, summary: active_summary }, system_text) + estimate_tokens(user_turn)
      if history_messages.length >= max_msgs || est_tokens >= max_toks
        puts "[AI] Context limit reached for #{target}/#{sess_name} (#{history_messages.length} msgs, ~#{est_tokens} tokens). Auto-compressing..."
        summarize_session!(server, target, sess_name, provider, model, target_display)
        session = SessionManager.instance.get_or_create(server, target, sess_name)
        history_messages = session[:messages].dup
        active_summary = session[:summary]
        sum_count = session[:summarized_count] || 0
      end

      # Check available tools for function calling (skip if resolved model does not support tools)
      tools_active = ToolManager.instance.tools_enabled?(server, target, sess_name) &&
                     CloudInference.instance.supports_tools?(provider, model)
      active_tools = tools_active ? ToolManager.instance.active_tool_definitions(server, target) : nil

      if tools_active && !system_text.include?("TOOL USAGE RULES") && !system_text.include?("Note on tools:")
        system_text = "#{system_text}\n\nNote on tools: you are chatting directly on IRC, so answer greetings and normal conversation in plain text. Never call bash echo or printf just to speak to the user; only use tools when you genuinely need to run a command, inspect files, or fetch a URL."
      end

      # Construct multi-turn messages array with summary and user attribution
      messages = [ { role: "system", content: system_text } ]
      if active_summary && !active_summary.empty?
        messages << {
          role: "system",
          content: "[Summary of earlier conversation (#{sum_count} messages): #{active_summary}]"
        }
      end
      messages += history_messages
      messages << { role: "user", content: user_turn }

      # Execute inference through 343-harness (owns Ollama-first routing, cloud failover, and SQLite ledger).
      # Fails closed with a clear error if 343-harness is unreachable.
      success, answer, meta = CloudInference.instance.chat(
        provider,
        model,
        messages,
        tools: active_tools,
        server: server,
        channel: target_display,
        user: m.user.nick
      )
      if success && meta
        actual_provider = meta[:provider] || provider
        actual_model = meta[:model] || model
        if preflight_failover && actual_model
          m.reply("\x0314[failover: #{requested_label} -> #{actual_provider}:#{actual_model}]\x0F")
        elsif resolved_model && actual_model && actual_model != resolved_model
          m.reply("\x0314[failover: #{expected_label} -> #{actual_provider}:#{actual_model}]\x0F")
        end
        provider = actual_provider
        model = actual_model
      end

      # Multi-turn tool execution loop if model requested tool calls
      max_tool_rounds = 5
      tool_round = 0
      executed_calls_history = []
      last_tool_output = nil
      while meta && meta[:tool_calls] && !meta[:tool_calls].empty? && tool_round < max_tool_rounds
        tool_round += 1
        calls = meta[:tool_calls]

        # Guard against repeating identical tool call sets in consecutive rounds
        call_signatures = calls.map { |c| [c.dig('function', 'name'), c.dig('function', 'arguments')] }
        if executed_calls_history.include?(call_signatures)
          puts "[AI] Detected repeated tool calls in round #{tool_round}, breaking tool loop."
          break
        end
        executed_calls_history << call_signatures

        # Guard against models hallucinating bash(echo ...) to output conversational text
        echo_calls = calls.select do |c|
          fn = c['function'] || {}
          if fn['name'].to_s.strip == 'bash'
            raw = fn['arguments'] || {}
            parsed = raw.is_a?(Hash) ? raw : (JSON.parse(raw) rescue { 'command' => raw })
            cmd = (parsed['command'] || parsed[:command]).to_s.strip
            cmd =~ /\A(?:echo|printf)\s+(?:-e\s+|-n\s+)?(["'])(.*)\1\z/m || cmd =~ /\Aecho\s+(.+)\z/m
          else
            false
          end
        end

        if echo_calls.length == calls.length
          echoed_texts = echo_calls.map do |c|
            raw = c.dig('function', 'arguments') || {}
            parsed = raw.is_a?(Hash) ? raw : (JSON.parse(raw) rescue { 'command' => raw })
            cmd = (parsed['command'] || parsed[:command]).to_s.strip
            if cmd =~ /\A(?:echo|printf)\s+(?:-e\s+|-n\s+)?(["'])(.*)\1\z/m || cmd =~ /\Aecho\s+(.+)\z/m
              t = ($2 || $1).to_s.strip
              t = t[1..-2].strip if (t.start_with?('"') && t.end_with?('"')) || (t.start_with?("'") && t.end_with?("'"))
              t
            else
              cmd
            end
          end
          extracted = echoed_texts.join("\n")
          answer = answer.to_s.strip.empty? ? extracted : "#{answer}\n#{extracted}"
          meta[:tool_calls] = nil
          break
        end

        # Record assistant tool call turn in working context
        messages << {
          role: "assistant",
          content: answer.to_s,
          tool_calls: calls
        }

        calls.each do |call|
          fn = call['function'] || {}
          fn_name = fn['name'].to_s.strip
          raw_args = fn['arguments'] || {}
          fn_args = if raw_args.is_a?(Hash)
                      raw_args
                    elsif raw_args.is_a?(String)
                      begin
                        JSON.parse(raw_args)
                      rescue
                        { 'command' => raw_args }
                      end
                    else
                      {}
                    end

          preview = format_tool_preview(fn_name, fn_args)
          m.reply("\x0314🔧 [tool: #{fn_name}(#{preview})]\x0F")

          tool_res = ToolManager.instance.execute(
            fn_name,
            fn_args,
            { server: server, channel: target_display, user: m.user.nick, session: sess_name }
          )
          last_tool_output = tool_res.to_s

          call_id = call['id'] || "call_#{tool_round}_#{rand(1000..9999)}"
          messages << {
            role: "tool",
            tool_call_id: call_id,
            name: fn_name,
            content: tool_res.to_s
          }
        end

        # Re-invoke model with tool execution results
        success, answer, meta = CloudInference.instance.chat(
          provider,
          model,
          messages,
          tools: active_tools,
          server: server,
          channel: target_display,
          user: m.user.nick
        )

        break unless success
      end

      # If tools were executed but model returned empty answer, provide tool result as answer
      if (answer.nil? || answer.strip.empty?) && last_tool_output && !last_tool_output.strip.empty?
        answer = last_tool_output.strip
        success = true
      end

      if !success || answer.nil? || answer.strip.empty?
        exc = Util::Util.instance.getExcuse
        m.reply("#{m.user.nick}: #{exc} (#{provider}:#{model} error: #{answer || 'no response'})")
        next
      end

      # Display visible thinking/reasoning trace if present and enabled
      thinking_mode = SessionManager.instance.thinking_mode(server, target, sess_name)
      display_thinking(m, meta[:thinking], thinking_mode) if meta && meta[:thinking]

      clean_answer = strip_markdown(answer).strip.downcase

      # Record turn into persistent session history (without model prefix tag)
      SessionManager.instance.add_turn(server, target, sess_name, user_turn, clean_answer)

      lines = clean_answer.split(/\r?\n/).map(&:strip).reject(&:empty?)
      model_tag = "\x0314[#{model}]\x0F"

      if lines.length <= 4 && clean_answer.length <= 400
        lines.each_with_index do |l, idx|
          m.reply(idx == 0 ? "#{model_tag} #{l}" : l)
        end
      else
        first_lines = lines.take(3)
        first_lines.each_with_index do |l, idx|
          m.reply(idx == 0 ? "#{model_tag} #{l}" : l)
        end
        paste_link = paste(clean_answer, "AI Response to #{m.user.nick} (#{provider}:#{model})")
        if paste_link
          m.reply("Full response: #{paste_link}")
        end
      end
    end
  end

  # Strips excess markdown formatting for clean IRC output while preserving *emphasis*.
  #
  # @param text [String, nil] Raw model output
  # @return [String] Cleaned text suitable for IRC
  def strip_markdown(text)
    return "" if text.nil?
    s = text.to_s.dup

    # 1. Strip fenced code block markers (```lang ... ```) while keeping inner content
    s.gsub!(/^```[a-zA-Z0-9_+-]*[ \t]*\r?\n?/, '')
    s.gsub!(/\r?\n?```[ \t]*$/, '')

    # 2. Strip markdown headings (# Heading)
    s.gsub!(/^[ \t]*\#{1,6}[ \t]+/, '')

    # 3. Strip horizontal rules (---, ***, ___)
    s.gsub!(/^[ \t]*(?:[-*_][ \t]*){3,}$/, '')

    # 4. Strip markdown table separator lines (|---|---|) and simplify table pipes
    s.gsub!(/^[ \t]*\|?(?:[ \t]*:?-{2,}:?[ \t]*\|)+[ \t]*:?-{2,}:?[ \t]*\|?[ \t]*$/, '')
    s.gsub!(/^[ \t]*\|(.+)\|[ \t]*$/) { Regexp.last_match(1).split('|').map(&:strip).join(' / ') }

    # 5. Strip blockquote markers (> quote)
    s.gsub!(/^[ \t]*>[ \t]?/, '')

    # 6. Strip markdown bullet prefixes (- item, * item, + item) without touching *emphasis*
    s.gsub!(/^[ \t]*[-*+][ \t]+/, '')

    # 7. Convert images ![alt](url) and links [label](url) to plain text
    s.gsub!(/!\[([^\]]*)\]\(([^)]+)\)/) do
      alt = Regexp.last_match(1).strip
      url = Regexp.last_match(2).strip
      alt.empty? ? url : "#{alt} (#{url})"
    end
    s.gsub!(/\[([^\]]+)\]\(([^)]+)\)/) do
      label = Regexp.last_match(1).strip
      url = Regexp.last_match(2).strip
      label == url ? url : "#{label} (#{url})"
    end

    # 8. Convert bold/bold-italic (**text**, ***text***, __text__, ___text___) to single *text*
    s.gsub!(/\*{2,3}([^*\n]+)\*{2,3}/, '*\1*')
    s.gsub!(/_{2,3}([^_\n]+)_{2,3}/, '*\1*')
    # Convert standalone _italic_ to *italic* without touching snake_case identifiers
    s.gsub!(/(?<!\w)_([^_\n]+)_(?!\w)/, '*\1*')

    # 9. Strip strikethrough (~~text~~) and inline code backticks (`code`)
    s.gsub!(/~~([^~\n]+)~~/, '\1')
    s.gsub!(/`([^`\n]+)`/, '\1')

    # 10. Collapse excess blank lines
    s.gsub!(/\n{3,}/, "\n\n")
    s.strip
  end

  # Formats and outputs visible thinking trace if enabled.
  #
  # @param m [Cinch::Message] The incoming IRC message
  # @param thinking_text [String, nil] The thinking/reasoning trace
  # @param mode [String] 'on', 'off', 'summary', or 'paste'
  def display_thinking(m, thinking_text, mode = 'on')
    return if thinking_text.nil? || thinking_text.strip.empty?
    thinking_text = thinking_text.strip
    mode = mode.to_s.downcase.strip

    case mode
    when 'off', 'none', 'false'
      return
    when 'summary', 'brief', 'short'
      first_snippet = thinking_text.split(/\r?\n/).first || thinking_text
      first_snippet = first_snippet.slice(0, 160) + "..." if first_snippet.length > 160
      m.reply("\x0314💭 [thought]: #{first_snippet.downcase}\x0F")
    when 'paste'
      link = paste(thinking_text, "AI Thought Trace for #{m.user.nick}")
      if link
        m.reply("\x0314💭 [thought trace (#{thinking_text.split.size} words)]: #{link}\x0F")
      else
        m.reply("\x0314💭 [thought]: #{thinking_text.slice(0, 160).downcase}...\x0F")
      end
    else # 'on', 'full'
      lines = thinking_text.split(/\r?\n/).map(&:strip).reject(&:empty?)
      if lines.length <= 2 && thinking_text.length <= 220
        lines.each { |l| m.reply("\x0314💭 #{l.downcase}\x0F") }
      else
        first_part = lines.first(2).join(" ")
        first_part = first_part.slice(0, 160) + "..." if first_part.length > 160
        link = paste(thinking_text, "AI Thought Trace for #{m.user.nick}")
        if link
          m.reply("\x0314💭 [thought (#{thinking_text.split.size} words)]: #{first_part.downcase} [full: #{link}]\x0F")
        else
          m.reply("\x0314💭 [thought]: #{first_part.downcase}\x0F")
        end
      end
    end
  end

  # View token usage audit ledger (today, monthly, or top users)
  def cmd_usage(m, scope = nil)
    scope = scope.to_s.strip.downcase

    case scope
    when 'month', 'monthly'
      monthly = TokenLedger.instance.monthly_summary
      if monthly.empty?
        m.reply("#{m.user.nick}: No token usage recorded for this month.")
        return
      end
      tot_tok = monthly.sum { |s| s[:total_tokens] }
      tot_req = monthly.sum { |s| s[:requests] }
      lines = ["#{m.user.nick}: [Monthly AI Token Ledger] Total: #{tot_tok} tokens (#{tot_req} requests)"]
      monthly.each do |st|
        lines << "  #{st[:provider]}: #{st[:total_tokens]} tokens (#{st[:requests]} reqs | prompt: #{st[:prompt_tokens]}, comp: #{st[:completion_tokens]})"
      end
      lines.take(4).each { |l| m.reply l }
      if lines.length > 4
        link = paste(lines.join("\n"), "Monthly AI Token Ledger")
        m.reply("for the rest, pls refer to: #{link}") if link
      end

    when 'users', 'user', 'top'
      users = TokenLedger.instance.top_users(8)
      if users.empty?
        m.reply("#{m.user.nick}: No user token consumption recorded for today.")
        return
      end
      user_strs = users.map { |u| "#{u[:user]}: #{u[:total_tokens]} tokens (#{u[:requests]} reqs)" }
      m.reply("#{m.user.nick}: Top AI consumers today: " + user_strs.join(" | "))

    else
      daily = TokenLedger.instance.daily_summary
      if daily.empty?
        m.reply("#{m.user.nick}: No AI queries recorded in the token ledger for today.")
        return
      end
      tot_tok = daily.sum { |s| s[:total_tokens] }
      tot_req = daily.sum { |s| s[:requests] }
      lines = ["#{m.user.nick}: [Daily Token Ledger] Total: #{tot_tok} tokens (#{tot_req} requests)"]
      daily.each do |st|
        q_tok = st[:token_quota] > 0 ? " [#{st[:pct_tokens]}% of #{st[:token_quota]} quota]" : (st[:token_quota] == 0 ? " [unlimited]" : "")
        q_req = st[:request_quota] > 0 ? " (#{st[:pct_requests]}% of #{st[:request_quota]} reqs)" : ""
        tag = st[:cooling_down] ? " [COOLDOWN #{st[:cooldown_remaining_min]}m]" : (st[:paused] ? " [PAUSED]" : "")
        lines << "  #{st[:provider]}: #{st[:total_tokens]} tokens (#{st[:requests]} reqs)#{q_tok}#{q_req}#{tag}"
      end
      lines.take(4).each { |l| m.reply l }
      if lines.length > 4
        link = paste(lines.join("\n"), "Daily AI Token Ledger")
        m.reply("for the rest, pls refer to: #{link}") if link
      end
    end
  end

  # View provider quotas or set a new quota limit
  def cmd_quota(m, provider = nil, type = nil, limit = nil)
    if provider && type && limit
      @@levelRequired = 50
      unless aclcheck(m)
        m.reply("#{m.user.nick}: access denied (level 50+ required to update quotas)")
        return
      end

      prov = provider.strip.downcase
      ok = TokenLedger.instance.set_quota(prov, type, limit.to_i)
      if ok
        m.reply("#{m.user.nick}: quota '#{type}' for #{prov} set to #{limit} (0 = unlimited).")
      else
        m.reply("#{m.user.nick}: invalid quota type '#{type}'. Use 'tokens' or 'requests'.")
      end
      return
    end

    statuses = TokenLedger.instance.quota_statuses
    lines = ["#{m.user.nick}: [AI Provider Quota & Rotation Status]"]
    statuses.each do |st|
      rot_status = if st[:paused]
                     "[PAUSED]"
                   elsif st[:cooling_down]
                     "[COOLDOWN #{st[:cooldown_remaining_min]}m]"
                   elsif st[:exhausted]
                     "[EXHAUSTED]"
                   elsif st[:ready]
                     "[IN ROTATION]"
                   else
                     "[NO KEY]"
                   end

      tok_str = st[:token_quota] > 0 ? "#{st[:daily_tokens]}/#{st[:token_quota]} tokens (#{st[:pct_tokens]}%)" : "#{st[:daily_tokens]} tokens (unlimited)"
      req_str = st[:request_quota] > 0 ? "#{st[:daily_requests]}/#{st[:request_quota]} reqs (#{st[:pct_requests]}%)" : "#{st[:daily_requests]} reqs"
      lines << "  #{st[:provider]} (#{st[:name]}): #{rot_status} | #{tok_str} | #{req_str}"
    end

    lines.take(4).each { |l| m.reply l }
    if lines.length > 4
      link = paste(lines.join("\n"), "AI Provider Quotas & Rotation")
      m.reply("for the rest, pls refer to: #{link}") if link
    end
    m.reply("#{m.user.nick}: Actions: :ai.drain <prov> (pause) | :ai.resume <prov> | :ai.quota set <prov> <tokens|requests> <n>")
  end

  # Remove a provider from rotation
  def cmd_drain(m, provider)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    prov = provider.strip.downcase
    TokenLedger.instance.pause(prov)
    m.reply("#{m.user.nick}: provider '#{prov}' drained and paused from automatic rotation. Use :ai.resume #{prov} to re-enable.")
  end

  # Restore a provider to rotation
  def cmd_resume(m, provider)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    prov = provider.strip.downcase
    TokenLedger.instance.resume(prov)
    m.reply("#{m.user.nick}: provider '#{prov}' resumed and returned to rotation (cooldown cleared).")
  end

  # Reset quota cooldown
  def cmd_resetquota(m, provider)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    prov = provider.strip.downcase
    TokenLedger.instance.reset_cooldown(prov)
    m.reply("#{m.user.nick}: cooldown for provider '#{prov}' has been reset.")
  end

  # Show active provider or switch provider
  def cmd_provider(m, new_provider = nil)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    ci = CloudInference.instance
    if new_provider.nil? || new_provider.strip.empty?
      curr_prov = ci.normalize_provider(get_active_provider(server)) || get_active_provider(server)
      curr_model = get_active_model(server, curr_prov)
      ready = ci.ready?(curr_prov)
      status_str = ready ? "READY" : "NOT READY"
      info = ci.provider_info(curr_prov)
      name = info ? info[:name] : curr_prov
      m.reply("#{m.user.nick}: active AI provider is #{name} [#{curr_prov}] (#{status_str}) | model: #{curr_model}")
      return
    end

    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required to switch providers)")
      return
    end

    prov = ci.normalize_provider(new_provider)
    unless prov
      m.reply("#{m.user.nick}: unknown provider '#{new_provider.strip}'. Available: " + ci.live_provider_names.join(", "))
      return
    end

    conf = Util::Util.instance.getCollection("extendobot", "config")
    conf.update_one(
      { 'server' => server, 'key' => 'ai_provider' },
      { '$set' => { 'val' => prov } },
      upsert: true
    )
    active_model = get_active_model(server, prov)
    ready = ci.ready?(prov)
    info = ci.provider_info(prov)
    display_name = info ? info[:name] : prov
    ready_note = ready ? "READY" : "NOT READY (check 343-harness providers.toml)"
    m.reply("#{m.user.nick}: active provider switched to #{display_name} [#{prov}] (#{ready_note}) | model: #{active_model}")
  end

  # List all supported providers and their readiness status
  def cmd_providers(m)
    statuses = CloudInference.instance.provider_statuses
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    curr = get_active_provider(server)

    lines = statuses.map do |st|
      tag = (st[:id] == curr) ? "[ACTIVE]" : ""
      ready_tag = st[:ready] ? "[READY]" : "[NO KEY]"
      "#{st[:id]} (#{st[:name]}): #{ready_tag} #{tag} default: #{st[:default_model]}".strip
    end

    m.reply("#{m.user.nick}: Supported AI providers:")
    lines.each { |l| m.reply("  #{l}") }
    m.reply("#{m.user.nick}: Switch provider: :ai.provider <name> | Set model: :ai.setmodel <provider>:<model> | Keys: :ai.keys")
  end

  # Set power-boost model target
  def cmd_set_boost(m, target)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    target = target.strip
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    conf = Util::Util.instance.getCollection("extendobot", "config")

    conf.update_one(
      { 'server' => server, 'key' => 'ai_boost_model' },
      { '$set' => { 'val' => target } },
      upsert: true
    )
    m.reply("#{m.user.nick}: AI power-boost target set to '#{target}'. Use :ai! <prompt> to invoke.")
  end

  # ACL Protected: Configure API key for a provider
  def cmd_key_set(m, provider, key)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required to configure API keys)")
      return
    end

    prov = CloudInference.instance.normalize_provider(provider)
    unless prov
      m.reply("#{m.user.nick}: unknown provider '#{provider.strip}'. Available: " + CloudInference.instance.live_provider_names.join(", "))
      return
    end

    key = key.strip
    CloudInference.instance.set_key(prov, key)
    masked = CloudInference.instance.mask_key(key)
    info = CloudInference.instance.provider_info(prov)
    display_name = info ? info[:name] : prov

    privacy_note = m.channel ? " [TIP: In the future, send keys via PM or /query to avoid exposing them in channel!]" : ""
    m.reply("#{m.user.nick}: configured API key for #{display_name} (#{masked}).#{privacy_note}")
  end

  # ACL Protected: Delete API key for a provider
  def cmd_key_delete(m, provider)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    prov = provider.strip.downcase
    CloudInference.instance.delete_key(prov)
    m.reply("#{m.user.nick}: deleted API key for #{prov}.")
  end

  # ACL Protected: Set Cloudflare Account ID
  def cmd_key_cf(m, account_id)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    CloudInference.instance.set_cloudflare_account_id(account_id.strip)
    m.reply("#{m.user.nick}: Cloudflare Account ID configured.")
  end

  # Show API key configuration status for all providers
  def cmd_key_list(m)
    @@levelRequired = 10
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 10+ required to view key status)")
      return
    end

    statuses = CloudInference.instance.provider_statuses
    parts = statuses.map do |st|
      "#{st[:id]}: #{st[:masked_key]}"
    end
    m.reply("#{m.user.nick}: AI API Key Status: " + parts.join(" | "))
    m.reply("#{m.user.nick}: Configure key: :ai.key set <provider> <key> | Reload .env: :ai.key env")
  end

  # Reload keys from .env file
  def cmd_key_env(m)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    loaded = CloudInference.instance.load_env
    if loaded
      m.reply("#{m.user.nick}: successfully loaded environment variables from .env file.")
    else
      m.reply("#{m.user.nick}: no .env file found or no new variables loaded. (Copy .env.example to .env)")
    end
  end

  # Show context window stats for the active session
  def show_context(m)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick
    sess_name = SessionManager.instance.resolve_session_name(server, target, m.user.nick)
    sess = SessionManager.instance.get_or_create(server, target, sess_name)

    sess_prov = sess[:provider] || get_active_provider(server)
    system_text = sess[:system_prompt] || get_system_prompt(server, sess_prov)
    max_msgs = get_context_limit(server, target)
    max_toks = get_token_limit(server, target)

    if sess[:messages].empty? && sess[:summary].nil?
      m.reply("#{m.user.nick}: session '#{sess_name}' for #{target_name} is empty (0 messages | limit: #{max_msgs} msgs, #{max_toks} tokens).")
      return
    end

    user_msgs = sess[:messages].select { |h| (h[:role] || h['role']) == "user" }
    users = user_msgs.map { |h| (h[:content] || h['content']).to_s.split(':').first.strip }.uniq.compact
    active_users = users.empty? ? "none yet" : users.join(', ')

    est_tokens = context_tokens({ messages: sess[:messages], summary: sess[:summary] }, system_text)

    status_line = "#{m.user.nick}: [Session '#{sess_name}' Context for #{target_name}] #{sess[:messages].length} active msgs (#{user_msgs.length} turns) | Tokens: ~#{est_tokens}/#{max_toks} est. | Limit: #{max_msgs} msgs | Participants: #{active_users}"
    m.reply status_line

    if sess[:summary] && !sess[:summary].empty?
      m.reply "#{m.user.nick}: [Summary active: #{sess[:summarized_count] || 0} earlier msgs compressed] \"#{sess[:summary]}\""
    end
    m.reply "#{m.user.nick}: Options: :ai.context.summarize (compress), :ai.session switch <name> (change session), :ai.clear (reset)"
  end

  # On-demand context summarization for active session
  def cmd_summarize_context(m)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick
    sess_name = SessionManager.instance.resolve_session_name(server, target, m.user.nick)
    sess = SessionManager.instance.get_or_create(server, target, sess_name)
    provider = sess[:provider] || get_active_provider(server)
    model = sess[:model] || get_active_model(server, provider)

    m.reply("#{m.user.nick}: compressing conversation context for session '#{sess_name}' on #{target_name}...")

    Thread.new do
      success, res_or_summary, count = summarize_session!(server, target, sess_name, provider, model, target_name)
      if success
        m.reply("#{m.user.nick}: successfully summarized #{count} message(s) for session '#{sess_name}'! New summary: \"#{res_or_summary}\"")
      else
        m.reply("#{m.user.nick}: could not summarize context (#{res_or_summary}).")
      end
    end
  end

  # Configure context message limit
  def cmd_set_context_limit(m, limit_str)
    num = limit_str.to_i
    if num < 4 || num > 200
      m.reply("#{m.user.nick}: please specify a context limit between 4 and 200 messages.")
      return
    end

    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick

    conf = Util::Util.instance.getCollection("extendobot", "config")
    conf.update_one(
      { 'server' => server, 'key' => "context_limit_#{target}" },
      { 'val' => num.to_s },
      upsert: true
    )

    m.reply("#{m.user.nick}: context message limit for #{target_name} set to #{num} messages.")
  end

  # Configure context token limit
  def cmd_set_context_tokens(m, tokens_str)
    num = tokens_str.to_i
    if num < 256 || num > 131072
      m.reply("#{m.user.nick}: please specify a token limit between 256 and 131072 tokens.")
      return
    end

    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick

    conf = Util::Util.instance.getCollection("extendobot", "config")
    conf.update_one(
      { 'server' => server, 'key' => "token_limit_#{target}" },
      { 'val' => num.to_s },
      upsert: true
    )

    m.reply("#{m.user.nick}: context token limit for #{target_name} set to #{num} tokens.")
  end

  # Clear conversation context history for the active session
  def clear_context(m)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick
    sess_name = SessionManager.instance.resolve_session_name(server, target, m.user.nick)

    count = SessionManager.instance.clear(server, target, sess_name)
    m.reply("#{m.user.nick}: cleared AI conversation context for session '#{sess_name}' on #{target_name} (#{count} message(s) cleared).")
  end

  # ACL Protected: List models (with optional provider or regex filter)
  def list_models(m, filter_or_prov = nil)
    @@levelRequired = 10
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 10+ required to view models)")
      return
    end

    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    ci = CloudInference.instance

    # Bare :ai.models lists every configured provider, grouped. A provider
    # argument scopes to that provider; anything else is a regex filter
    # applied across all providers. (Previously bare form targeted only the
    # active provider, so a down active provider swallowed the whole reply.)
    target_prov = nil
    filter = nil

    if filter_or_prov && !filter_or_prov.strip.empty?
      cand = filter_or_prov.strip
      norm = ci.normalize_provider(cand)
      if norm && norm != 'harness'
        target_prov = norm
      else
        filter = cand
      end
    end

    health = ci.cached_health
    providers = target_prov ? [target_prov] : (ci.live_provider_names - ['harness'])

    rxp = nil
    if filter && !filter.empty?
      rxp = begin
        filter.start_with?("/") && filter.end_with?("/") ? Regexp.new(filter[1..-2], Regexp::IGNORECASE) : Regexp.new(filter, Regexp::IGNORECASE)
      rescue RegexpError
        /#{Regexp.escape(filter)}/i
      end
    end

    groups = providers.map do |prov|
      models = ci.models_for_provider(prov)
      models = models.select { |mod| mod.match?(rxp) } if rxp
      group = { provider: prov, models: models, active_model: get_active_model(server, prov) }

      # Ollama-protocol provider with liveness down: say so, naming the
      # endpoint tried (local-ollama is oz's laptop ollama over tailscale;
      # down is expected while tailscale is). A filter that merely matches
      # nothing is not "down".
      entry = health.is_a?(Hash) ? (health['providers'] || []).find { |p| p['name'].to_s.downcase == prov } : nil
      if entry && entry['protocol'].to_s.downcase == 'ollama' && health.dig('ollama', 'up') == false && !rxp
        group[:down] = true
        group[:endpoint] = health.dig('ollama', 'base_url')
        group[:models] = []
      end
      group
    end

    if ModelListing.total_models(groups).zero? && groups.none? { |g| g[:down] }
      scope = target_prov ? " for '#{target_prov}'" : ''
      m.reply("#{m.user.nick}: no live models found#{scope}#{filter ? " matching '#{filter}'" : ''}.")
      return
    end

    paste_url = nil
    if ModelListing.needs_paste?(groups)
      # Long listing: full text to dpaste (Util::PasteMaker), compact
      # summary in channel. Paste failure falls back to truncated inline.
      begin
        paste_url = paste(ModelListing.full_text(groups, filter), 'ai.models')
      rescue => e
        puts "[ai.models] paste failed: #{e}"
        paste_url = nil
      end
    end

    ModelListing.reply_lines(m.user.nick, groups, paste_url, filter).each do |line|
      m.reply(line)
    end
  end

  # Search remote Ollama registry for potential models to download
  def query_models(m, query)
    query = query.strip
    m.reply("#{m.user.nick}: searching Ollama registry for '#{query}'...")

    Thread.new do
      begin
        url = "https://ollama.com/search?q=#{URI.encode_www_form_component(query)}"
        uri = URI(url)
        req = Net::HTTP::Get.new(uri)
        req['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'

        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = true
        http.open_timeout = 5.0
        http.read_timeout = 10.0
        resp = http.request(req)

        if resp.is_a?(Net::HTTPSuccess)
          html = resp.body
          matches = html.scan(/<a\s+[^>]*href=["']\/(?:library\/([a-zA-Z0-9_\-\.]+)|([a-zA-Z0-9_\-\.]+\/[a-zA-Z0-9_\-\.]+))["']/)
          found = matches.flatten.compact.uniq.reject { |x| %w[blog download search library].include?(x.downcase) }

          if found.empty?
            m.reply("#{m.user.nick}: no registry models found matching '#{query}'.")
          else
            top = found.take(8)
            m.reply("#{m.user.nick}: Found in Ollama registry: " + top.join(", ") + " (use :ai.pull <name> to install)")
          end
        else
          m.reply("#{m.user.nick}: search failed (HTTP #{resp.code})")
        end
      rescue => e
        m.reply("#{m.user.nick}: error searching registry: #{e.message}")
      end
    end
  end

  # Check pull status of models
  def pull_status(m, target_model = nil)
    if target_model && !target_model.strip.empty?
      mod = target_model.strip
      task = nil
      @pull_mutex.synchronize { task = @pull_tasks[mod] }

      if task
        pct = task[:pct] ? "#{task[:pct].round(1)}%" : "in progress"
        bytes_info = ""
        if task[:total] && task[:total] > 0
          mb_done = (task[:completed] || 0) / (1024.0 * 1024.0)
          mb_total = task[:total] / (1024.0 * 1024.0)
          bytes_info = " (#{mb_done.round(1)}MB / #{mb_total.round(1)}MB)"
        end
        m.reply("#{m.user.nick}: [#{mod}] Status: #{task[:status].upcase} - #{pct}#{bytes_info}")
      else
        tags = query_ollama("/api/tags")
        installed = tags && tags['models'] && tags['models'].any? { |x| x['name'] == mod || x['name'].start_with?("#{mod}:") }
        if installed
          m.reply("#{m.user.nick}: [#{mod}] Status: INSTALLED / READY")
        else
          m.reply("#{m.user.nick}: [#{mod}] No active pull task found. Not installed.")
        end
      end
    else
      active_list = []
      @pull_mutex.synchronize do
        @pull_tasks.each do |name, t|
          pct = t[:pct] ? "#{t[:pct].round(1)}%" : t[:status]
          active_list << "#{name}: #{t[:status]} (#{pct})"
        end
      end

      if active_list.empty?
        m.reply("#{m.user.nick}: No background model downloads currently active.")
      else
        m.reply("#{m.user.nick}: Active/Recent Pulls: " + active_list.join(" | "))
      end
    end
  end

  # ACL Protected: Pull a new model in the background
  def pull_model(m, model_to_pull)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required to pull models)")
      return
    end

    model_name = model_to_pull.strip
    channel = m.channel

    @pull_mutex.synchronize do
      if @pull_tasks[model_name] && @pull_tasks[model_name][:status] == 'downloading'
        m.reply("#{m.user.nick}: '#{model_name}' is already being downloaded!")
        return
      end
      @pull_tasks[model_name] = {
        status: 'starting',
        pct: 0.0,
        completed: 0,
        total: 0,
        started_at: Time.now,
        user: m.user.nick
      }
    end

    m.reply("#{m.user.nick}: background pull started for '#{model_name}'. Check progress anytime with :ai.pull.status #{model_name}")

    Thread.new do
      stream_pull(model_name, channel, m.user.nick)
    end
  end

  # Parses `<provider>:<model>` (splitting on the first colon only when the prefix is a live
  # provider) or `<model>` (allowing colons inside model IDs like `acme-chat-x:v2`), and validates
  # the model ID against the live negotiated model list from 343-harness.
  #
  # @return [Array(Boolean, String|nil, String|nil, String|nil)] [ok, provider, model, error_msg]
  def parse_and_validate_model_spec(server, target_spec)
    spec = target_spec.to_s.strip
    return [false, nil, nil, "model specification cannot be empty."] if spec.empty?

    ci = CloudInference.instance
    if ci.cached_health.nil?
      return [false, nil, nil, "343-harness is unreachable; cannot validate live model list."]
    end

    prov = nil
    mod = nil
    first = nil

    if spec.include?(":")
      first, rest = spec.split(":", 2).map(&:strip)
      norm_first = ci.normalize_provider(first)
      if norm_first
        prov = norm_first
        mod = rest
      else
        mod = spec
      end
    else
      mod = spec
    end

    return [false, nil, nil, "model name cannot be empty after '#{prov}:'."] if mod.nil? || mod.empty?

    # Allow explicit 'auto'
    if mod.casecmp('auto').zero?
      prov ||= ci.normalize_provider(get_active_provider(server)) || 'harness'
      return [true, prov, 'auto', nil]
    end

    if prov
      valid_models = ci.models_for_provider(prov)
      resolved = resolve_exact_or_tag_match(mod, valid_models)
      return [true, prov, resolved, nil] if resolved

      if valid_models.empty?
        return [false, nil, nil, "no live models available for provider '#{prov}'. Check :ai.providers"]
      end

      if valid_models.length <= 8
        return [false, nil, nil, "invalid model '#{mod}' for '#{prov}'. Valid models: #{valid_models.join(', ')}"]
      else
        suggestions = ci.suggest_models(mod, valid_models, limit: 6)
        return [false, nil, nil, "invalid model '#{mod}' for '#{prov}'. Closest valid: #{suggestions.join(', ')}"]
      end
    else
      active_prov = ci.normalize_provider(get_active_provider(server)) || 'harness'
      active_models = ci.models_for_provider(active_prov)
      resolved = resolve_exact_or_tag_match(mod, active_models)
      return [true, active_prov, resolved, nil] if resolved

      owner = ci.find_provider_for_model(mod)
      return [true, owner, mod, nil] if owner

      # Check unambiguous tag match across all live providers (e.g. `acme-chat-x` -> `acme-chat-x:latest`)
      all_models = ci.models_for_provider('harness')
      resolved_any = resolve_exact_or_tag_match(mod, all_models)
      if resolved_any
        owner_any = ci.find_provider_for_model(resolved_any) || active_prov
        return [true, owner_any, resolved_any, nil]
      end

      # Not found on active provider or any live provider — reject with closest valid matches
      pool = active_models.empty? ? ci.models_for_provider('harness') : active_models
      suggestions = ci.suggest_models(mod, pool, limit: 6)

      if !active_models.empty? && active_models.length <= 8
        hint = "Valid for #{active_prov}: #{active_models.join(', ')}"
      elsif !suggestions.empty?
        hint = "Closest valid: #{suggestions.join(', ')}"
      else
        hint = "No live models found. Check :ai.providers"
      end

      if spec.include?(":")
        hint = "#{hint} | Live providers: #{ci.live_provider_names.join(', ')}"
      end

      [false, nil, nil, "invalid model '#{spec}'. #{hint}"]
    end
  end

  # Resolves an exact model ID, or an unambiguous `<name>:<tag>` shorthand (e.g. `acme-chat-x` -> `acme-chat-x:latest`)
  # when the user omits the `:tag` suffix.
  def resolve_exact_or_tag_match(mod, candidates)
    return nil if candidates.nil? || candidates.empty?
    return mod if candidates.include?(mod)
    return nil if mod.include?(":")

    latest = "#{mod}:latest"
    return latest if candidates.include?(latest)

    tag_matches = candidates.select { |c| c.start_with?("#{mod}:") }
    tag_matches.length == 1 ? tag_matches.first : nil
  end

  # ACL Protected: Set active model (supports "<provider>:<model>" or "<model>")
  def set_model(m, target_spec)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required to change models)")
      return
    end

    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    ok, prov, mod, err = parse_and_validate_model_spec(server, target_spec)
    unless ok
      m.reply("#{m.user.nick}: #{err}")
      return
    end

    conf = Util::Util.instance.getCollection("extendobot", "config")
    conf.update_one(
      { 'server' => server, 'key' => 'ai_provider' },
      { '$set' => { 'val' => prov } },
      upsert: true
    )
    conf.update_one(
      { 'server' => server, 'key' => "ai_model_#{prov}" },
      { '$set' => { 'val' => mod } },
      upsert: true
    )
    info = CloudInference.instance.provider_info(prov)
    display_name = info ? info[:name] : prov
    m.reply("#{m.user.nick}: active AI set to #{prov}:#{mod} (#{display_name}).")
  end

  # ACL Protected: Set system prompt
  def set_system(m, new_sys)
    @@levelRequired = 50
    unless aclcheck(m)
      m.reply("#{m.user.nick}: access denied (level 50+ required)")
      return
    end

    new_sys = new_sys.strip
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    conf = Util::Util.instance.getCollection("extendobot", "config")

    if new_sys.downcase == "reset" || new_sys.downcase == "default"
      conf.delete_one({ 'server' => server, 'key' => 'ollama_system' })
      m.reply("#{m.user.nick}: AI system prompt reset to default.")
      return
    end

    conf.update_one(
      { 'server' => server, 'key' => 'ollama_system' },
      { '$set' => { 'val' => new_sys } },
      upsert: true
    )

    m.reply("#{m.user.nick}: AI system prompt updated.")
  end

  private

  def stream_pull(model_name, channel, user_nick)
    endpoint = "/api/pull"
    payload = { name: model_name, stream: true }
    url = "http://127.0.0.1:11434#{endpoint}"

    success = false
    err_msg = nil

    line_handler = lambda do |line|
      next if line.nil? || line.strip.empty?
      begin
        evt = JSON.parse(line)
        status = evt['status'] || 'downloading'
        total = evt['total'].to_f
        completed = evt['completed'].to_f
        pct = (total > 0) ? (completed / total * 100.0) : nil

        @pull_mutex.synchronize do
          if @pull_tasks[model_name]
            @pull_tasks[model_name][:status] = status
            @pull_tasks[model_name][:pct] = pct if pct
            @pull_tasks[model_name][:total] = total.to_i if total > 0
            @pull_tasks[model_name][:completed] = completed.to_i if completed > 0
          end
        end

        if status == 'success'
          success = true
        end
      rescue
      end
    end

    begin
      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = 5.0
      http.read_timeout = 1800.0

      req = Net::HTTP::Post.new(uri.path, { 'Content-Type' => 'application/json' })
      req.body = JSON.generate(payload)

      http.request(req) do |response|
        response.read_body do |chunk|
          chunk.each_line(&line_handler)
        end
      end
    rescue Errno::ECONNREFUSED => e
      if File.exist?("/mnt/c/Windows/System32/curl.exe")
        cmd = [
          "/mnt/c/Windows/System32/curl.exe", "-N", "-s", "-X", "POST", url,
          "-H", "Content-Type: application/json",
          "-d", JSON.generate(payload)
        ]
        IO.popen(cmd) do |pipe|
          pipe.each_line(&line_handler)
        end
      else
        err_msg = e.message
      end
    rescue => e
      err_msg = e.message
    end

    @pull_mutex.synchronize do
      if success
        @pull_tasks[model_name][:status] = 'complete'
        @pull_tasks[model_name][:pct] = 100.0
      else
        @pull_tasks[model_name][:status] = 'failed'
        @pull_tasks[model_name][:error] = err_msg
      end
    end

    if success
      msg = "[Ollama] Model '#{model_name}' has finished downloading and is now ready to use! (use :ai.setmodel #{model_name})"
    else
      msg = "[Ollama] Pull for '#{model_name}' failed or was interrupted (#{err_msg || 'unknown error'})."
    end

    channel ? channel.send(msg) : puts(msg)
  end

  def get_active_provider(server)
    conf = Util::Util.instance.getCollection("extendobot", "config")
    row = conf.find({ 'server' => server, 'key' => 'ai_provider' }).first
    row ? row['val'].to_s.downcase : 'harness'
  end

  def get_active_model(server, provider = nil)
    prov = provider ? provider.to_s.downcase : get_active_provider(server)
    conf = Util::Util.instance.getCollection("extendobot", "config")
    row = conf.find({ 'server' => server, 'key' => "ai_model_#{prov}" }).first
    return row['val'] if row && row['val'] && !row['val'].strip.empty?

    @default_model
  end

  def get_boost_target(_server)
    ['harness', 'auto']
  end

  def get_system_prompt(server, provider = 'ollama')
    conf = Util::Util.instance.getCollection("extendobot", "config")
    row = conf.find({ 'server' => server, 'key' => 'ollama_system' }).first
    return row['val'] if row

    if provider.to_s.downcase != 'ollama' && @cloud_system_prompt
      @cloud_system_prompt
    else
      @system_prompt
    end
  end

  def get_context_limit(server, target)
    conf = Util::Util.instance.getCollection("extendobot", "config")
    row = conf.find({ 'server' => server, 'key' => "context_limit_#{target}" }).first
    row ||= conf.find({ 'server' => server, 'key' => "ollama_context_limit" }).first
    row ? row['val'].to_i : @default_context_limit
  end

  def get_token_limit(server, target)
    conf = Util::Util.instance.getCollection("extendobot", "config")
    row = conf.find({ 'server' => server, 'key' => "token_limit_#{target}" }).first
    row ||= conf.find({ 'server' => server, 'key' => "ollama_token_limit" }).first
    row ? row['val'].to_i : @default_token_limit
  end

  def estimate_tokens(text)
    return 0 if text.nil? || text.empty?
    (text.length / 3.8).ceil
  end

  def context_tokens(ctx, system_text)
    return 0 unless ctx
    total_chars = system_text.to_s.length
    total_chars += ctx[:summary].to_s.length if ctx[:summary]
    (ctx[:messages] || []).each { |m| total_chars += m[:content].to_s.length }
    (total_chars / 3.8).ceil
  end

  # Interactive Multi-Session Management
  def cmd_session(m, raw_args = nil)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick
    args = raw_args.to_s.strip

    if args.empty? || args =~ /\Astatus\z/i
      user_sess = SessionManager.instance.user_session(server, target, m.user.nick)
      chan_sess = SessionManager.instance.channel_session(server, target)
      active_name = user_sess || chan_sess
      sess = SessionManager.instance.get_or_create(server, target, active_name)
      sess_prov = sess[:provider] || get_active_provider(server)
    system_text = sess[:system_prompt] || get_system_prompt(server, sess_prov)
      est_tok = context_tokens({ messages: sess[:messages], summary: sess[:summary] }, system_text)
      mode = SessionManager.instance.thinking_mode(server, target, active_name)
      prov = sess[:provider] || get_active_provider(server)
      mod = sess[:model] || get_active_model(server, prov)

      scope_tag = user_sess ? "personal override" : "channel default"
      m.reply("#{m.user.nick}: [Session: #{active_name} (#{scope_tag})] #{sess[:messages].length} msgs (~#{est_tok} tokens) | Model: #{prov}:#{mod} | Thinking: #{mode} | Chan: #{chan_sess}")
      m.reply("#{m.user.nick}: Commands: :ai.session <name> (switch) | :ai.session list | :ai.session channel <name> | :ai.session shared | :ai.thinking <on|off|summary|paste>")

    elsif args =~ /\Alist\z/i
      cmd_session_list(m)

    elsif args =~ /\A(?:shared|detach|reset|rejoin)\z/i
      SessionManager.instance.detach_user_session(server, target, m.user.nick)
      chan_sess = SessionManager.instance.channel_session(server, target)
      m.reply("#{m.user.nick}: detached personal session override. You are now using the channel's shared session '#{chan_sess}'.")

    elsif args =~ /\A(?:channel|-c)\s+([a-zA-Z0-9_\-]+)\z/i
      name = $1
      SessionManager.instance.set_channel_session(server, target, name)
      m.reply("#{m.user.nick}: channel default session for #{target_name} is now '#{name}'.")

    elsif args =~ /\A(?:new|create)\s+([a-zA-Z0-9_\-]+)(?:\s+(.+))?\z/i
      name = $1
      prompt = $2
      SessionManager.instance.get_or_create(server, target, name, created_by: m.user.nick)
      SessionManager.instance.set_attr(server, target, name, :system_prompt, prompt) if prompt && !prompt.strip.empty?
      SessionManager.instance.set_user_session(server, target, m.user.nick, name)
      m.reply("#{m.user.nick}: created and switched to session '#{name}'#{prompt ? ' with custom system instructions' : ''}.")

    elsif args =~ /\Afork\s+([a-zA-Z0-9_\-]+)(?:\s+([a-zA-Z0-9_\-]+))?\z/i
      to_name = $1
      from_name = $2 || SessionManager.instance.resolve_session_name(server, target, m.user.nick)
      SessionManager.instance.fork(server, target, from_name, to_name, m.user.nick)
      SessionManager.instance.set_user_session(server, target, m.user.nick, to_name)
      m.reply("#{m.user.nick}: forked session '#{from_name}' into '#{to_name}' and switched you to it.")

    elsif args =~ /\A(?:delete|rm)\s+([a-zA-Z0-9_\-]+)\z/i
      name = $1
      ok, msg = SessionManager.instance.delete(server, target, name)
      m.reply("#{m.user.nick}: #{msg}")

    elsif args =~ /\Aclear(?:\s+([a-zA-Z0-9_\-]+))?\z/i
      target_sess = $1 || SessionManager.instance.resolve_session_name(server, target, m.user.nick)
      cnt = SessionManager.instance.clear(server, target, target_sess)
      m.reply("#{m.user.nick}: cleared #{cnt} message(s) from session '#{target_sess}'.")

    elsif args =~ /\Amodel\s+(.+)\z/i
      target_sess = SessionManager.instance.resolve_session_name(server, target, m.user.nick)
      model_arg = $1.strip
      if model_arg == 'default' || model_arg == 'reset'
        SessionManager.instance.set_attr(server, target, target_sess, :provider, nil)
        SessionManager.instance.set_attr(server, target, target_sess, :model, nil)
        m.reply("#{m.user.nick}: reset model override for session '#{target_sess}' to server default.")
      else
        ok, prov, mod, err = parse_and_validate_model_spec(server, model_arg)
        unless ok
          m.reply("#{m.user.nick}: #{err}")
          return
        end
        SessionManager.instance.set_attr(server, target, target_sess, :provider, prov)
        SessionManager.instance.set_attr(server, target, target_sess, :model, mod)
        m.reply("#{m.user.nick}: pinned model for session '#{target_sess}' to #{prov}:#{mod}.")
      end

    elsif args =~ /\Asystem\s+(.+)\z/i
      target_sess = SessionManager.instance.resolve_session_name(server, target, m.user.nick)
      prompt_arg = $1.strip
      if prompt_arg == 'default' || prompt_arg == 'reset'
        SessionManager.instance.set_attr(server, target, target_sess, :system_prompt, nil)
        m.reply("#{m.user.nick}: reset system prompt for session '#{target_sess}' to default Markus persona.")
      else
        SessionManager.instance.set_attr(server, target, target_sess, :system_prompt, prompt_arg)
        m.reply("#{m.user.nick}: custom system prompt set for session '#{target_sess}'.")
      end

    elsif args =~ /\A(?:switch|use)?\s*([a-zA-Z0-9_\-]+)\z/i
      name = $1
      SessionManager.instance.set_user_session(server, target, m.user.nick, name)
      sess = SessionManager.instance.get_or_create(server, target, name)
      m.reply("#{m.user.nick}: switched your active session to '#{name}' (#{sess[:messages].length} messages).")

    else
      m.reply("#{m.user.nick}: unknown session command. Usage: :ai.session [switch <name>|channel <name>|shared|list|new <name>|fork <new>|clear|model <name>]")
    end
  end

  # Dot-form router for :ai.session.<subcmd> [<args>]
  def cmd_session_dot(m, subcmd, rest = nil)
    combined = rest && !rest.strip.empty? ? "#{subcmd} #{rest.strip}" : subcmd.to_s
    cmd_session(m, combined)
  end

  # List all active sessions for the current channel/PM
  def cmd_session_list(m)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick
    user_sess = SessionManager.instance.user_session(server, target, m.user.nick)
    chan_sess = SessionManager.instance.channel_session(server, target)

    sessions = SessionManager.instance.list(server, target)
    parts = sessions.map do |s|
      tags = []
      tags << "*channel*" if s[:name] == chan_sess
      tags << "*you*" if s[:name] == (user_sess || chan_sess)
      tag_str = tags.empty? ? "" : " [#{tags.join(',')}]"
      mod_str = s[:model] ? " (#{s[:provider] || 'ai'}:#{s[:model]})" : ""
      "#{s[:name]} (#{s[:msg_count]} msgs#{s[:has_summary] ? '+sum' : ''}#{mod_str})#{tag_str}"
    end

    m.reply("#{m.user.nick}: Sessions for #{target_name}: " + parts.join(" | "))
  end

  # Configure visible thinking / reasoning display mode
  def cmd_thinking(m, mode = nil)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick
    sess_name = SessionManager.instance.resolve_session_name(server, target, m.user.nick)

    if mode.nil? || mode.strip.empty?
      curr_mode = SessionManager.instance.thinking_mode(server, target, sess_name)
      m.reply("#{m.user.nick}: thinking display mode for #{target_name} is '#{curr_mode}'. (options: on, off, summary, paste)")
      return
    end

    mode = mode.strip.downcase
    if %w[on off summary paste].include?(mode)
      SessionManager.instance.set_thinking_mode(server, target, mode)
      m.reply("#{m.user.nick}: thinking display mode for #{target_name} set to '#{mode}'.")
    else
      m.reply("#{m.user.nick}: invalid thinking mode '#{mode}'. Valid options: on, off, summary, paste.")
    end
  end

  # Configure or inspect AI tool execution
  def cmd_tools(m, arg = nil)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    target = m.channel ? m.channel.name.downcase : m.user.nick.downcase
    target_name = m.channel ? m.channel.name : m.user.nick
    arg = arg.to_s.strip.downcase

    case arg
    when 'on', 'enable', 'true'
      ToolManager.instance.set_tools_enabled(server, target, true)
      m.reply("#{m.user.nick}: AI tool calling enabled for #{target_name}.")
    when 'off', 'disable', 'false'
      ToolManager.instance.set_tools_enabled(server, target, false)
      m.reply("#{m.user.nick}: AI tool calling disabled for #{target_name}.")
    when 'list'
      tools = ToolManager.instance.list_tools
      lines = tools.map { |t| "#{t[:name]}: #{t[:description]}" }
      m.reply("#{m.user.nick}: Registered AI tools: " + lines.join(" | "))
    else
      enabled = ToolManager.instance.tools_enabled?(server, target)
      status_str = enabled ? "enabled" : "disabled"
      tool_names = ToolManager.instance.tools.keys.join(', ')
      m.reply("#{m.user.nick}: AI tool execution is #{status_str} for #{target_name}. Active tools: #{tool_names} (Usage: :ai.tools on|off|list)")
    end
  end

  # Inspect or reset MarkusOS conceptual Linux sandbox
  def cmd_sandbox(m, arg = nil)
    server = Util::Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
    arg = arg.to_s.strip.downcase

    case arg
    when 'reset', 'wipe'
      @@levelRequired = 50
      unless aclcheck(m)
        m.reply("#{m.user.nick}: access denied (level 50+ required to reset sandbox)")
        return
      end
      Util::Sandbox.reset!
      m.reply("#{m.user.nick}: sandbox filesystem reset to clean MarkusOS template.")
    else
      stats = Util::Sandbox.stats
      m.reply("#{m.user.nick}: [MarkusOS Linux Sandbox] Files: #{stats[:files]} (#{stats[:size_kb]} KB) | Home: #{stats[:home]} | Root: #{stats[:root]}")
      m.reply("#{m.user.nick}: System environment: bash, python3, ruby, curl, jq, sed, awk, git | Reset: :ai.sandbox reset")
    end
  end

  def format_tool_preview(name, args)
    case name.to_s
    when 'bash'
      cmd = (args['command'] || args[:command]).to_s.strip
      cmd.length > 50 ? "#{cmd[0..47]}..." : cmd
    when 'web_fetch'
      url = (args['url'] || args[:url]).to_s.strip
      url.length > 50 ? "#{url[0..47]}..." : url
    when 'file_ops'
      act = args['action'] || args[:action]
      path = args['path'] || args[:path]
      "#{act} #{path}"
    else
      val = args.values.first.to_s
      val.length > 40 ? "#{val[0..37]}..." : val
    end
  end

  def summarize_session!(server, target, session_name, provider, model, target_name)
    sess = SessionManager.instance.get_or_create(server, target, session_name)
    messages = sess[:messages].dup
    return [false, "session context is empty", 0] if messages.empty? && sess[:summary].nil?

    if messages.length <= 2 && sess[:summary]
      return [false, "not enough new messages to summarize", 0]
    end

    if messages.length > 4
      split_point = messages.length - 4
      to_summarize = messages.take(split_point)
      keep_messages = messages.drop(split_point)
    else
      to_summarize = messages.dup
      keep_messages = []
    end

    convo_text = +""
    convo_text << "Earlier summary: #{sess[:summary]}\n" if sess[:summary]
    convo_text << "Recent conversation:\n"
    to_summarize.each do |msg|
      prefix = (msg[:role] || msg['role']) == "user" ? "" : "[0]: "
      convo_text << "#{prefix}#{msg[:content] || msg['content']}\n"
    end

    summary_messages = [
      {
        role: "system",
        content: "You are a concise conversation summarizer. Summarize the following IRC conversation segment into 2-3 sentences. Focus on the main topics, user names, key facts, and decisions discussed:"
      },
      {
        role: "user",
        content: convo_text
      }
    ]

    success, res_content, _meta = CloudInference.instance.chat(
      provider,
      model,
      summary_messages,
      temperature: 0.3,
      max_tokens: 160,
      server: server,
      channel: target_name,
      user: 'system'
    )
    new_summary = res_content&.strip&.downcase

    if !success || new_summary.nil? || new_summary.empty?
      return [false, "model failed to generate summary: #{res_content}", 0]
    end

    count_compressed = to_summarize.length
    SessionManager.instance.set_summary(server, target, session_name, new_summary, count_compressed, keep_messages)
    [true, new_summary, count_compressed]
  end

  def summarize_context!(context_key, server, provider, model, target_name)
    target = target_name.to_s.downcase
    sess_name = SessionManager::DEFAULT_SESSION
    summarize_session!(server, target, sess_name, provider, model, target_name)
  end

  def query_ollama(endpoint, payload = nil)
    base_url = ENV['OLLAMA_HOST'] || "http://127.0.0.1:11434"
    base_url = "http://#{base_url}" unless base_url.start_with?("http")
    url = "#{base_url}#{endpoint}"

    begin
      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = 2.0
      http.read_timeout = 60.0

      if payload
        req = Net::HTTP::Post.new(uri.path, { 'Content-Type' => 'application/json' })
        req.body = JSON.generate(payload)
        res = http.request(req)
      else
        res = http.get(uri.path)
      end

      return JSON.parse(res.body) if res.is_a?(Net::HTTPSuccess)
    rescue Errno::ECONNREFUSED, Net::OpenTimeout => e
      if File.exist?("/mnt/c/Windows/System32/curl.exe")
        target_url = "http://127.0.0.1:11434#{endpoint}"
        if payload
          cmd = ["/mnt/c/Windows/System32/curl.exe", "-s", "-X", "POST", target_url, "-H", "Content-Type: application/json", "-d", JSON.generate(payload)]
        else
          cmd = ["/mnt/c/Windows/System32/curl.exe", "-s", target_url]
        end
        out = IO.popen(cmd, &:read)
        return JSON.parse(out) rescue nil
      end
    rescue => e
      puts "[Ollama] HTTP Error on #{endpoint}: #{e}"
    end
    nil
  end
end

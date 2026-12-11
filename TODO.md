# [0] Roadmap & TODOs

## 1. LLM Tool Calling Architecture (Ollama / Local Models)
- **Goal:** Give [0] the ability to invoke tools and bots commands dynamically during conversation via Ollama models.
- **Model Support:** While small/local models (whatever the local Ollama daemon currently serves) may vary in native tool-calling support, we can instruct the model via system prompt injection:
  ```json
  You have access to the following tools:
  - toilet(text: string, font: string, rainbow: bool): Render ANSI/ASCII banner text
  - art_search(query: string): Search ANSI art database
  - url_search(query: string): Search saved URL database
  - eval_ruby(code: string): Execute a safe, sandboxed Ruby snippet
  - irc_status(): Get current bot channels, server, and status

  To call a tool, respond with a JSON block:
  <tool_call>
  {"tool": "toilet", "args": {"text": "hello", "font": "slant", "rainbow": true}}
  </tool_call>
  ```
- **Sandbox Requirement:** 
  - All tool executions (especially code execution or shell commands) **MUST** run through `classes/Sandbox.rb`.
  - Process group timeouts (watchdog `SIGKILL`), memory/CPU limits, and catastrophic command blocklists (`rm -rf`, `mkfs`, forkbombs, sensitive file access).
  - Prevent untrusted or hallucinated LLM tool executions from compromising the host or crashing the bot.
- **Execution Loop:**
  1. Capture LLM response for `<tool_call>...</tool_call>` tags.
  2. Parse JSON tool specification and arguments.
  3. Dispatch to sandboxed handler (`Sandbox.run_shell` or `Sandbox.run_ruby`).
  4. Feed tool result back into context history: `{ role: "tool", content: tool_output }`.
  5. Request final response from Ollama incorporating the tool results.

## 2. Completed Milestones
- [x] Modernized storage to SQLite (`etc/art.sqlite3`, `etc/extendobot.sqlite3`).
- [x] Pure Ruby TOIlet implementation (`classes/Toilet.rb`) with 403 bundled fonts (`etc/fonts/`).
- [x] Subprocess code execution sandbox (`classes/Sandbox.rb`) with timeout watchdog and blocklists.
- [x] Art capture provenance with NickServ auth tracking (`:art.listen`, `:art.done`, `:art.mine`, `:art.user`).
- [x] Hierarchical `:(plugin)[.sub]` command architecture with alias preservation.
- [x] Paginated output with `dpaste.org` pastebin integration for long lists.
- [x] Multi-turn conversational context with per-user attribution (`:ai`, `:ai.context`, `:ai.clear`).
- [x] Configurable context length & token thresholds (`:ai.context.limit`, `:ai.context.tokens`).
- [x] Intelligent on-demand & auto-compression with Ollama context summarization (`:ai.context.summarize`).
- [x] Renamed bot identity from Extendobot to `[0]` across all configs, outputs, and system prompts.
- [x] Deprecated/removed `classes/Mooks.rb` and cleaned up `plugins/SocialEyes.rb`.
- [x] Flood-safe throttled streaming for long art and TOIlet banners.

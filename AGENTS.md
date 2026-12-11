# tcpbot (extendobot) — Workspace Rules

## 1. Inference & 343-Harness Client Contract
- **Single Live Provider Registry:** Never hardcode model names or maintain a separate provider table in plugins. All commands (`:ai.providers`, `:ai.provider`, `:ai.models`, `:ai.setmodel`, `:ai.session model`) must read live providers and models from `CloudInference` (`343-harness` `/health` and `/v1/models`).
- **Validate Models at Set Time:** Never accept a model ID blindly. Validate against the provider's live negotiated model list when set, and reject invalid IDs immediately with valid models or closest matches.
- **Colon-Safe Model Parsing:** Model IDs contain colons (`acme-chat-x:v2`, `acme-chat-x:latest`, `vendor/model:free`). Split `<provider>:<model>` on the **first colon only**, and only treat the prefix as a provider if it exists in the live registry. Support unambiguous omitted-tag shorthand (`acme-chat-x` -> `acme-chat-x:latest`).
- **Capability-Gated Tools:** Never pass `tools` or tool-usage prompt instructions to a model that does not support tool calling (for local Ollama models, verify against Ollama `/api/tags` `capabilities`). Keep tool-usage instructions in plain prose — avoid bracketed headers like `[TOOL USAGE RULES]` that small models close or mistake for speakers.
- **Honest Status & Failover Reporting:** Thinking lines and reply tags must reflect the model that actually answers. If `343-harness` fails over to another provider/model, announce the failover explicitly instead of naming a model that didn't answer.

## 2. Cinch, SQLite & HotReloader Guardrails
- **SQLite Row Keys Are Strings:** `SQLiteCollection` and `SQLite3::Database` return string-keyed hashes (`row['level']`, never `row[:level]`). Always read string keys (or `row['k'] || row[:k]`).
- **Cinch Prefix Regexes:** `set :prefix, /^:/` prepends the prefix to every `match /.../`. Never put a leading `^` inside a `match` regex when a prefix is set (`match /^foo/` compiles to `/^:^foo/` and never matches).
- **Reload-Safe Patching:** Never monkey-patch core classes with `alias_method` — `HotReloader` re-evaluates files and causes infinite recursion (`SystemStackError`). Use `Module.prepend` with `super`, and deduplicate Cinch matchers on reload.

## 3. IRC Output & Command UX Conventions
- **IRC Formatting:** Keep bot responses concise and lowercase. Strip excess markdown programmatically from AI replies (headings, fences, backticks, tables, bullets, links) while preserving `*this*` for emphasis.
- **Hierarchical `:help` Docs:** Multi-option commands must register individual subcommand entries in `@@commands` (e.g. `ai.session.new`) so `:help <cmd>` lists subcommands and `:help <cmd> <subcmd>` returns targeted documentation.
- **Dynamic Flavor Text:** Pass the `Cinch::Message` (`m`) into `Util#getExcuse(m)` and `Util#getSuccess(m)` so template variables (`{nick}`, `{someone}`, `{channel}`, `{err}`, `{pct}`, etc.) expand properly.

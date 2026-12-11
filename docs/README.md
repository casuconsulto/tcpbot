# [0] Documentation Index & Knowledge Base

Welcome to the technical documentation for **[0]** (formerly *extendobot*). This knowledge base is structured into modular reference manuals designed both for human developers and for feeding to external LLMs (Claude, ChatGPT, Gemini, local Ollama) as authoritative context briefs.

---

## Documentation Library

```
docs/
├── README.md                  # This index and documentation roadmap
├── PLUGIN_DEVELOPMENT.md      # Plugin authoring guide, PluginBase DSL & LLM primer
├── ARCHITECTURE_INVENTORY.md  # Complete catalog of core runtime & all 28 plugins
├── DATABASE_AND_STORAGE.md    # SQLite3 layer, Mongo collection API, schemas & setup_db.py
├── AI_AND_OLLAMA.md           # Ollama integration, Markus persona, context compression
├── AUTH_AND_SECURITY.md       # SASL, NickServ account validation, ACL & sandboxing
├── FLOOD_AND_THROTTLING.md    # Group throttling, ThrottleManager & pastebin fallback
├── HOT_RELOAD_AND_OPERATIONS.md # Deployment, zero-downtime hot-reloader & verify.rb
├── TOILET_FILTERS.md          # Banner filter + palette registry, making up your own, the 5ive collection
└── api/
    ├── CORE_API.md            # Detailed class-by-class, method-by-method Core API reference
    └── PLUGINS_API.md         # Complete method-by-method reference for all 28 active plugins

---

## Auto-Generated HTML Documentation (YARD)

In addition to Markdown manuals, source code methods and classes include **YARD docstrings** (`@param`, `@return`, `@example`).

To build or view the browsable interactive HTML documentation:
```bash
# Generate the full HTML documentation website in doc/
bundle exec rake docs:build

# Start live documentation server (http://localhost:8808)
bundle exec rake docs:serve
```
```

---

## Guide Summaries

### 1. [Plugin Development Guide & LLM Primer](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/docs/PLUGIN_DEVELOPMENT.md)
*The essential developer handbook.*
- Lowest-friction plugin creation using `PluginBase`.
- Declarative `cmd` and `subcmd` DSL (automatic `@clist` and `@@commands` registration).
- Threading rules (`async(m) { ... }`), flood safety (`reply_or_paste`, `throttle_stream`).
- 4 copy-pasteable production templates (API client, SQLite CRUD, ASCII banner, simple utility).

### 2. [Architecture & Plugin Inventory](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/docs/ARCHITECTURE_INVENTORY.md)
*The complete system inventory.*
- Overview of core runner `./extendobot`, multi-server manager `Util::BotFamily`, and core classes.
- Comprehensive inventory cards for all **28 active plugins** detailing commands, subcommands, ACL levels, and database dependencies.

### 3. [Database & Storage Architecture](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/docs/DATABASE_AND_STORAGE.md)
*The persistence reference.*
- SQLite3 migration details (`etc/extendobot.sqlite3` and `etc/art.sqlite3`).
- Document collection API emulation (`Util::SQLiteCollection` / `Util::SQLiteCursor`).
- Table schemas and administrative CLI commands (`setup_db.py`).

### 4. [AI & Ollama Subsystem Reference](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/docs/AI_AND_OLLAMA.md)
*The intelligence engine.*
- Integration with local Ollama daemon via 343-harness (model negotiated live).
- The distilled **Markus** persona (calm, observant structural mirror).
- Multi-turn conversation context with username attribution (`<nick>: <prompt>`), token ceiling tracking, and automatic summarization.
- Strictly lowercase typography enforcement.

### 5. [Authentication & Security Architecture](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/docs/AUTH_AND_SECURITY.md)
*Security, identity, and access control.*
- SASL PLAIN IRC registration and automated NickServ identification.
- NickServ account verification (`Hooks::ACLHook`) to prevent nick-spoofing.
- 5-tier ACL hierarchy (0=Public, 10=User, 50=Mod, 100=Admin, 9001=Superadmin).
- Isolated subprocess command evaluation in `plugins/RawDog.rb` and `classes/Sandbox.rb`.

### 6. [Flood Prevention & Throttling System](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/docs/FLOOD_AND_THROTTLING.md)
*IRC rate limiting & stability.*
- Dual-interval group throttling strategy (`group_size`, `line_delay`, `group_delay`).
- Dynamic runtime configuration via `:throttle` commands.
- Multi-line overflow fallback with automated pastebin uploads (`dpaste.org`, `ix.io`, `sprunge.us`).

### 7. [Operations, Deployment & Hot-Reloading](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/docs/HOT_RELOAD_AND_OPERATIONS.md)
*Running the bot in production.*
- Supervision with tmux or systemd.
- Zero-downtime hot-reloading with debounced file watching and pre-flight syntax checks (`classes/HotReloader.rb`).
- In-chat plugin reloads (`:plug.reload <name>`, `:plug.hotswap`).
- Automated verification test suite (`verify.rb`).

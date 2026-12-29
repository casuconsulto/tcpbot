# [0] Architecture & Plugin Inventory Reference

This document provides a comprehensive inventory and architectural reference of **[0]** (formerly *extendobot*). It is intended as an onboarding manual for developers and a contextual system brief to provide to an LLM so it understands every existing module, convention, database table, and plugin in the bot before creating new features.

---

## 1. System Architecture Overview

```
                      +-----------------------------+
                      |         ./extendobot        |
                      |   (Launcher & CLI Entry)    |
                      +--------------+--------------+
                                     |
              +----------------------+----------------------+
              |                                             |
   +----------v-----------+                      +----------v-----------+
   |   Util::HotReloader  |                      |    Util::BotFamily   |
   | (Watcher & SIGHUP)   |                      | (Multi-Server Mgr)   |
   +----------------------+                      +----------+-----------+
                                                            |
                                        +-------------------+-------------------+
                                        |                                       |
                             +----------v-----------+                +----------v-----------+
                             |     Bot: ircd.chat   |                |     Bot: Server B    |
                             |   (Cinch::Bot Loop)  |                |   (Cinch::Bot Loop)  |
                             +----------+-----------+                +----------+-----------+
                                        |
                 +----------------------+----------------------+
                 |                                             |
      +----------v-----------+                      +----------v-----------+
      |  etc/extendobot.db   |                      |    etc/art.sqlite3   |
      | (Config, ACL, State) |                      | (56,443 Art Entries) |
      +----------------------+                      +----------------------+
```

### Core Execution Flow
1. **Entry Point (`./extendobot`):**
   - Bootstraps the environment and initializes `Util::HotReloader` (debounced file watcher and `SIGHUP` trap).
   - Reads configured IRC servers from `etc/extendobot.sqlite3` (`servers` collection).
   - Connects active servers using `Util::BotFamily` and enters the non-blocking main loop (`utils.MainLoop`).
2. **Server Connection Lifecycle (`classes/Util.rb#Bot`):**
   - Establishes TLS/SSL connection (default port 6697).
   - Authenticates via SASL PLAIN (if password configured).
   - Sets nickname (`[0]`), user, and realname (`[0] (SQLite edition)`).
   - On connection `:connect`, verifies authentication and automatically issues NickServ `IDENTIFY <password>`.
   - Listens for notice NickServ prompts and raw numeric `477` (channel requires registration) to auto-identify and retry autojoining channels.
   - Loads all plugins dynamically from `plugins/*.rb`.

---

## 2. Core Libraries & Classes (`classes/`)

| File | Class / Module | Purpose |
|---|---|---|
| **`classes/PluginBase.rb`** | `PluginBase` | Standard base class for all modern plugins. Provides declarative command DSL (`cmd`, `subcmd`), automatic registry into `@@commands`, NickServ ACL gating, SQLite helper (`db`), async runner (`async`), pastebin fallback (`reply_or_paste`), and flood throttling (`throttle_stream`). |
| **`classes/Util.rb`** | `Util::Util` | Central singleton managing SQLite database connections, excuses/success generators, paste makers, server name normalization (`hton`), and collections. |
| **`classes/Util.rb`** | `Util::SQLiteCollection` | Mongo-compatible wrapper providing `.find()`, `.insert_one()`, `.update_one()`, `.delete_one()`. |
| **`classes/Util.rb`** | `Util::SQLiteCursor` | Chainable Enumerable cursor supporting `.sort()`, `.limit()`, `.skip()`, `.to_a`, `.count`, and indifferent key access (`:key` or `'key'`). |
| **`classes/Util.rb`** | `Util::BotFamily` | Multi-server manager. Spawns, monitors, and stops isolated bot instances across different IRC networks. |
| **`classes/Util.rb`** | `Util::ThrottleManager` | In-memory and SQLite-backed flood throttle manager. Allows per-command, per-server configuration of output rates. |
| **`classes/Util.rb`** | `Util::PluginHelper` | Manages global command registry (`@@commands`) and `send_throttled_lines`. |
| **`classes/Util.rb`** | `Util::PasteMaker` | Uploads long output via the paste provider dispatch table (`classes/PasteProviders.rb`: casu/dpaste/ix adapters, config order `paste_providers`, default `dpaste,ix` until casu paste promotion). Fallback-served links are labeled `(via dpaste)` / `(via ix)`; casu-served links stay bare. |
| **`classes/HotReloader.rb`** | `Util::HotReloader` | Debounced file watcher and hot-reloader. Syntax-checks modified files before reloading them live across active bots with zero downtime. |
| **`classes/Hooks.rb`** | `Hooks::ACLHook`, `Hooks::AuthHook` | Enforces NickServ account identification before granting ACL privileges, preventing nickname spoofing. |
| **`classes/Toilet.rb`** | `Toilet::Toilet` | Pure Ruby rendering engine for TOIlet and FIGlet text banners. Binary-safe UTF-8 font loading. |
| **`classes/Markov.rb`** | `Markov::Markov` | Text generation and chainsaw web scraper for markov chain text synthesis. |
| **`classes/Sandbox.rb`** | `Sandbox::Sandbox` | Subprocess isolation wrapper for evaluating shell commands and Ruby snippets safely. |
| **`classes/CinchPatch.rb`** | Monkey-patches | Fixes Cinch IRC library for modern Ruby 3.4+ compatibility, TLS Server Name Indication (SNI), and IRC formatting helpers. |

---

## 3. Database Architecture & Schemas

The bot uses two SQLite databases located in `etc/`:

### A. Primary State Database: `etc/extendobot.sqlite3`
Managed through Mongo-like collections with format `database_name:collection_name`.

| Collection / Table | Purpose & Key Schema Fields |
|---|---|
| `acl:users` | User permissions. Fields: `user` (NickServ account), `server`, `level` (0-9001). |
| `extendobot:servers` | IRC networks. Fields: `name`, `host`, `port`, `ssl`, `autoconnect`. |
| `extendobot:config` | Bot configuration key-value store. Fields: `server`, `key`, `val`. Keys include `nick`, `pass`, `ollama_model`, `ollama_system`, `context_limit_*`, `token_limit_*`. |
| `chans:channels` | Channel autojoin list. Fields: `channel`, `server`, `autojoin`. |
| `extendobot:throttles` | Flood throttle configurations. Fields: `server`, `command`, `group_size`, `line_delay`, `group_delay`, `enabled`. |
| `extendobot:reminders` | User reminders. Fields: `user`, `server`, `timestamp`, `content`. |
| `extendobot:urls` | Sniffed in-channel URLs. Fields: `url`, `user`, `channel`, `server`, `timestamp`, `title`. |
| `extendobot:say` | Stored text snippets and echoes. Fields: `key`, `val`, `user`, `server`. |
| `extendobot:barf` | Sarcastic text snippets. Fields: `text`, `user`, `server`. |
| `extendobot:votes` | In-channel polls and votes. Fields: `topic`, `options`, `votes`, `server`, `active`. |

### B. ANSI & ASCII Art Database: `etc/art.sqlite3`
Holds **56,443** indexed ASCII, ANSI, and text art files.
- **Table `art`:** Fields: `name` (indexed primary key), `content` (raw ANSI text), `author`, `tags`, `added_by`, `timestamp`.

---

## 4. Complete Inventory of Active Plugins (28 Total)

### 1. Access Control & Admin
- **`plugins/ACL.rb` (`ACL`):**
  - Manages permissions for NickServ accounts.
  - Commands: `:acl`, `:acl.ls`, `:acl.get <user>`, `:acl.add <user> <level>`, `:acl.rm <user>`, `:acl.mod <user> <level>`.
- **`plugins/BotTools.rb` (`BotTools`):**
  - Bot lifecycle, channel joins/parts, autojoin persistence, and NickServ identification.
  - Commands: `:bot`, `:bot.join <chan>`, `:bot.part <chan>`, `:bot.stay <chan>`, `:bot.ident`, `:bot.setpass <password>` (PM only, Superadmin).
- **`plugins/DynPlug.rb` (`DynPlug`):**
  - Dynamic plugin loader and hot reloader.
  - Commands: `:plug.load <name>`, `:plug.unload <name>`, `:plug.reload <name>|all`, `:plug.hotswap`, `:plug.dynload <name> <url>`.
- **`plugins/PlugTool.rb` (`PlugTool`):**
  - Command discovery and hierarchical command browser.
  - Commands: `:commands [<cmd>]` (shows top-level commands with `*` for subcommands), `:plug`, `:plug.list`, `:plug.commands`.
- **`plugins/Help.rb` (`Help`):**
  - Topic-based and keyword-based help lookup.
  - Commands: `:help [<cmd>|<category>]`.
- **`plugins/Throttle.rb` (`Throttle`):**
  - Per-command flood throttle configuration.
  - Commands: `:throttle [<target>]`, `:throttle.get`, `:throttle.set <target> <param> <val>`, `:throttle.toggle <target>`, `:throttle.reset <target>`.
- **`plugins/RawCmd.rb` (`RawCmd`):**
  - Raw IRC protocol injector (ACL 9001).
  - Commands: `:rawcmd <raw_irc_line>`.
- **`plugins/RawDog.rb` (`RawDog`):**
  - Sandboxed terminal shell and isolated Ruby evaluator (ACL 9001).
  - Commands: `:raw <cmd>`, `:raw.exec <cmd>`, `:raw.eval <code>`.
- **`plugins/CodeView.rb` (`CodeView`):**
  - Inspects plugin source code in real time and uploads to pastebin.
  - Commands: `:paste <plugin_name>`.

### 2. AI & Natural Language
- **`plugins/Ollama.rb` (`Ollama`):**
  - Local AI model interface connecting to Ollama via 343-harness (model negotiated live, `auto` by default).
  - Markus persona distillation (calm, observant structural mirror; strictly lowercase typography).
  - Multi-turn context memory with username attribution (`<nick>: <prompt>`), token ceiling limits, and on-demand compression.
  - Commands: `:ai <prompt>`, `:ai.context`, `:ai.context.summarize`, `:ai.context.limit <n>`, `:ai.context.tokens <n>`, `:ai.models`, `:ai.setmodel <mod>`, `:ai.pull <mod>`, `:ai.system <sys>`, `:ai.clear`.
- **`plugins/Markovian.rb` (`Markovian`):**
  - Generates Markov chain text trained on channel history or scraped URLs.
  - Commands: `:markov [<length>] [<seed>]`, `:markov.chainsaw <url>`.

### 3. Art & Visual Tools
- **`plugins/Artism.rb` (`Artism`):**
  - Search, display, and interactive capturing of 56k+ ANSI/ASCII art files.
  - Flood-safe streaming with configurable rate limits.
  - Search results display a small selection and upload overflow to pastebin.
  - Commands: `:art <name>`, `:art.list [<query>]` (aliases: `:art.search`, `:art.query`), `:art.listen <name>`, `:art.done`, `:art.cancel`, `:art.status`, `:art.info <name>`, `:art.throttle`.
- **`plugins/Unixfun.rb` (`Unixfun`):**
  - Terminal fun utilities: FIGlet/TOIlet banner rendering with multi-line flood throttling, cowsay, fortune.
  - Commands: `:toilet [-f <font>] [--rainbow] <text>`, `:toilet.fonts [<search>]`, `:cowsay <text>`, `:fortune`.

### 4. Utility & Channel Management
- **`plugins/URLThief.rb` (`URLThief`):**
  - Automatically sniffs URLs posted in channels, retrieves titles, and records them to SQLite.
  - Commands: `:url`, `:url.rand`, `:url.find <query>`, `:url.list`.
- **`plugins/URLInfo.rb` (`URLInfo`):**
  - Fetches and displays page title and content-type metadata for posted web links.
- **`plugins/Reminder.rb` (`Reminder`):**
  - Personal and channel reminder management.
  - Commands: `:remind <text>`, `:remind.list`, `:remind.rm /<regex>/[g]`.
- **`plugins/Pastebin.rb` (`Pastebin`):**
  - Uploads plugin source through the paste provider layer (language ruby).
  - Commands: `:paste <plugname>`.
- **`plugins/Regices.rb` (`Regices`):**
  - Interactive sed-style regex substitution across recent channel messages.
  - Syntax: `s/<search>/<replace>/[g]` and `m/<search>/`.
- **`plugins/Replace.rb` (`Replace`):**
  - String manipulation and text replacement.
- **`plugins/Voteage.rb` (`Voteage`):**
  - In-channel voting, polling, and results calculation.
  - Commands: `:vote <topic>`, `:vote.opt <options>`, `:vote.tally`.
- **`plugins/Loggr.rb` (`Loggr`):**
  - Background logging of channel activity into structured logs.

### 5. Social & Fun
- **`plugins/Circumstantial.rb` (`Circumstantial`):**
  - Procedural excuse and success message generator.
  - Commands: `:excuse`, `:excuse.add <text>`, `:success`, `:success.add <text>`, `:bot.github`.
- **`plugins/SocialEyes.rb` (`SocialEyes`):**
  - User social interactions, karma tracking (`nick++` / `nick--`), and statistics.
- **`plugins/HHH.rb` (`HHH`):**
  - Humorous reactive trigger listener with safe cooldowns.
- **`plugins/Barf.rb` (`Barf`):**
  - Silly text reaction.
  - Commands: `:barf <user>`.
- **`plugins/Say.rb` (`Say`):**
  - Echo and message speaking tool.
  - Commands: `:say <text>`, `:say.to <target> <text>`.
- **`plugins/Helo.rb` (`Helo`):**
  - Simple greeting test plugin.
  - Commands: `:helo`.
- **`plugins/FuckMyLife.rb` (`FuckMyLife`):**
  - FML story feed reader.

---

## 5. Development Conventions & Invariants

1. **Prefix Convention:** All commands must start with `:`.
2. **Command Hierarchy:** Top-level commands (e.g. `:ai`, `:art`, `:throttle`) handle primary actions; subcommands use dots (e.g. `:ai.context`, `:art.list`, `:throttle.set`).
3. **No Event-Loop Blocking:** Any operation exceeding 100ms (HTTP, SQLite large traversals, subprocesses) must be placed inside `async(m) { ... }` or `Thread.new`.
4. **Flood Safety:** Never send more than 4 lines of output at once without using `reply_or_paste` or `throttle_stream`.
5. **NickServ Authorization:** Privileged commands must check NickServ identification via `check_acl!(m, level)` rather than trusting raw `m.user.nick`.
6. **Class Naming:** The Ruby class name inside `plugins/<Name>.rb` must exactly match `<Name>`.

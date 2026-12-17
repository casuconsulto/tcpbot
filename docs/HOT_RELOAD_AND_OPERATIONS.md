# [0] Operations, Deployment & Hot-Reloading Guide

This document describes how to deploy, run, supervise, and dynamically hot-reload **[0]** without dropping IRC connections.

provenance (audit dec 16 2026): a=oz exact words+date, b=tacitus framing oz approved whole, c=tacitus inference unratified, d=unknown. untagged=descriptive/code fact, not an oz rule.

sections 1-5: [prov: d — pre-existing, no oz attribution in doc]. section 6 tagged inline.

---

## 1. Environment & Prerequisites

### Recommended Platform
- **OS:** Linux or Windows Subsystem for Linux (WSL 2 / Arch Linux / Ubuntu).
- **Ruby:** 3.4.x (or 3.2+).
- **SQLite:** 3.40+ (embedded via `sqlite3` gem 2.x).
- **Bundler:** 2.6+.

### Installing Dependencies
```bash
bundle install
```

---

## 2. Running the Bot

### Starting in Foreground
```bash
./extendobot
```

### Starting in Background (tmux / screen)
For persistent production runs:
```bash
tmux new -s zero
cd "/path/to/extendobot"
./extendobot
# Detach with Ctrl+B then D
```

### Systemd Service Template (`/etc/systemd/system/extendobot.service`)
```ini
[Unit]
Description=[0] IRC Daemon
After=network.target

[Service]
Type=simple
User=oz
WorkingDirectory=/home/oz/extendobot
ExecStart=/usr/bin/bundle exec ./extendobot
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
```

---

## 3. Intelligent Hot-Reloading (`Util::HotReloader`)

`[0]` features a zero-downtime hot-reload engine in [classes/HotReloader.rb](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/classes/HotReloader.rb). You can edit core files or plugins on disk while the bot is active in channels; the bot automatically picks up the modifications without dropping IRC connections.

### Safety Invariants
1. **Debounce Timer:** Waits 2.0 seconds after the last file write before triggering, preventing partial-write reloads during multi-file edits.
2. **Pre-Flight Syntax Validation:** Tests `ruby -c <file>` in a separate process before loading. If you introduce a syntax error, the reloader **rejects the reload and logs the error**, keeping the currently running plugin intact in memory.
3. **Cinch Matcher Re-Registration:** Re-registers Cinch matchers, hooks, and executors across all active bot instances in `BotFamily`.

---

## 4. In-Chat Dynamic Plugin Management (`plugins/DynPlug.rb`)

Administrators (ACL >= 100) can control plugins directly from IRC:

| Command | Description |
|---|---|
| `:plug.reload <name>` | Syntax-checks and reloads `<name>` plugin live. |
| `:plug.reload all` | Full system reload of all 28 plugins across all connected bots. |
| `:plug.hotswap` | Syntax-checks and reloads both core files (`classes/`) and all plugins. |
| `:plug.load <name>` | Loads a newly placed plugin from disk without restarting. |
| `:plug.unload <name>` | Unloads a plugin from all running bot instances. |
| `:plug.dynload <name> <url>` | Downloads a Ruby plugin from `<url>` into `plugins/` and loads it immediately. |

---

## 5. Pre-Deployment Verification (`verify.rb`)

Before committing changes or deploying to production, run the automated verification harness:
```bash
bundle exec ruby verify.rb
```

### Verification Checks Performed:
1. **Core Database Connection:** Verifies SQLite3 connectivity to `etc/extendobot.sqlite3`.
2. **Excuses & Success Subsystems:** Verifies procedural string generators.
3. **Art Database:** Tests `etc/art.sqlite3` and verifies the 56,443 indexed entries.
4. **All 28 Plugins:** Sequentially loads and instantiates every active plugin in `plugins/` to ensure zero syntax errors, missing dependencies, or unhandled variable collisions.

---

## 6. Deploy Rule: Hot-Reload, Do Not Restart [prov: a core — oz dec 16 2026 21:16 cst tcpbot-on-bownser/hot-reload quote; procedure/exceptions below: c]

Standing rule after the imgansi deploys (77b3414, f9de8e1) restarted tcpbot twice for no reason: the journal shows `[HotReloader] Successfully hot-reloaded...` in the same second systemd stopped the unit, both times. The watcher had already done the deploy; the restart was worker habit, and it cost a disconnect/reconnect in #tcpdirect each time. Restart is not the deploy mechanism. Hot-reload is. [prov: a core; "standing rule" framing + incident account: c]

### Normal deploy (classes/ or plugins/ changes, including brand-new plugin files) [prov: c procedure]
1. Sync the changed files into the live checkout (ec2: `/srv/projects/tcpbot`, not a git checkout — scp/rsync the files).
2. Wait ~5s. The watcher polls every 0.5s, debounces 2s, syntax-checks, reloads all core files, then `reload_plugins` re-globs `plugins/*.rb`, unregisters, loads, and re-registers — new plugin files are picked up with no extra step (unknown mtime counts as changed).
3. Verify in the journal, do not assume:
   ```bash
   journalctl -u tcpbot.service --since "-1min" | grep HotReloader
   ```
   Expect `Change detected in: <file>`, then `Successfully hot-reloaded N core files and plugins across 1 active bot(s)`. Confirm the pid is unchanged (`systemctl show tcpbot.service -p MainPID`) — same pid = no quit/join happened.
4. Prove the command by DM to [0] (test/dm only, never unprompted #tcpdirect posts). [prov: c]

### Fallback if the watcher misses it
`kill -HUP <pid>` (or SIGUSR1) triggers the same `reload_all`. In-chat: `:plug.hotswap` / `:plug.reload <name>` (ACL >= 100). A restart is still not the fallback.

### Restart ONLY for these, with the reason named in the deploy report [prov: c — exception list is tacitus's, no oz quote found]
- Gemfile/gem changes needing `bundle install` (a new native gem the running process cannot load — note: a gem already in the bundle, required lazily by a plugin, needs no restart; rmagick was already bundled before imgansi and did not justify one).
- `extendobot` entrypoint changes (watcher/signal setup, boot sequence).
- Environment, config, or systemd unit changes.
- Ruby version change.
- Wedged process (watcher and SIGHUP both unresponsive).

Any other restart is a bug in the deploy, not a step in it. If you restart, the deploy report names which of the above forced it.

### Proof (dec 16 2026 ~21:19 cst)
`touch plugins/ImgAnsi.rb` on ec2 at 03:19:27 utc → watcher reload complete 03:19:31 utc (18/18 core files, 30 plugins re-registered), MainPID 1216404 before and after, no systemd stop/start, no quit/join.

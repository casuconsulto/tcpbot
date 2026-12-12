# TCPBot ([0])

[![License: WTFPL](https://img.shields.io/badge/License-WTFPL-brightgreen.svg)](LICENSE)
[![Ruby](https://img.shields.io/badge/Ruby-3.x-red.svg)]()
[![Cinch](https://img.shields.io/badge/Framework-Cinch-orange.svg)]()
[![SQLite](https://img.shields.io/badge/Database-SQLite3-blue.svg)]()

A modern, extensible IRC bot written in Ruby (Cinch framework) with embedded SQLite3 persistence, multi-server support, zero-downtime hot reloading, flood throttling, and local Ollama AI integration.

---

## Documentation

Full technical documentation and developer guides are available in the [`docs/`](docs/README.md) directory:

- **[Documentation Index & Roadmap](docs/README.md)**
- **[Plugin Developer Guide & LLM Primer](docs/PLUGIN_DEVELOPMENT.md)** - Low-friction plugin creation using `PluginBase`, Cinch conventions, and copy-pasteable templates.
- **[Architecture & Complete Plugin Inventory](docs/ARCHITECTURE_INVENTORY.md)** - Full reference of all 28 plugins, core libraries, and system invariants.
- **[Database & Storage Architecture](docs/DATABASE_AND_STORAGE.md)** - SQLite3 collections (`extendobot.sqlite3` & `art.sqlite3`), query API, and `setup_db.py`.
- **[AI & Ollama Subsystem Reference](docs/AI_AND_OLLAMA.md)** - Local model integration, Markus persona distillation, context compression, and lowercase typography.
- **[Authentication & Security Architecture](docs/AUTH_AND_SECURITY.md)** - SASL, NickServ account validation, ACL hierarchy, and execution sandboxing.
- **[Flood Prevention & Throttling System](docs/FLOOD_AND_THROTTLING.md)** - Dual-interval group rate limits and pastebin overflow.
- **[Operations, Deployment & Hot-Reloading](docs/HOT_RELOAD_AND_OPERATIONS.md)** - Production running, systemd, live hot reloader, and `verify.rb`.
- **[Toilet Filters & Palettes](docs/TOILET_FILTERS.md)** - The banner filter + palette registry: 25 palettes, palette modes, chaining, making up your own, and the 5ive collection.

---

## Banners: 5ive + the toilet registry

Say `5` (or `55555`) in channel and the bot answers with a random
banner from `etc/5ive/` — 31 ansi-art riffs on five. `:toilet` renders
figlet/toilet banners from the 403-font corpus in `etc/fonts/` through
a filter + palette registry: 25 colour palettes (rainbow, metal, neon,
synthwave, the casuconsulto.click site themes, ...), palette modes
(`column`/`wide`/`line`/`diag`), `glitch` and `halftone` transforms,
colon chaining with `=args` (`:toilet --crop:synthwave=diag:border
5ive`), and runtime registration for inventing your own. `:toilet.filters`
lists everything. Full guide: [docs/TOILET_FILTERS.md](docs/TOILET_FILTERS.md);
tests: `test_toilet_filters.rb`.

---

## Quick Start

```bash
# 1. Install dependencies
bundle install

# 2. Run verification test suite
bundle exec ruby verify.rb

# 3. Launch the bot
./extendobot
```

---

## License

This project is licensed under the **WTFPL** (Do What The Fuck You Want To Public License) - see the [LICENSE](LICENSE) file for details.




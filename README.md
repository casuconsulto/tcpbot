# tcpbot ([0])

[![License: WTFPL](https://img.shields.io/badge/License-WTFPL-brightgreen.svg)](LICENSE)
[![Ruby](https://img.shields.io/badge/Ruby-3.x-red.svg)]()
[![Cinch](https://img.shields.io/badge/Framework-Cinch-orange.svg)]()
[![SQLite](https://img.shields.io/badge/Database-SQLite3-blue.svg)]()

an irc bot, written in Ruby on the Cinch framework, because apparently the correct response to a chat protocol from 1988 is to keep bolting new organs onto it. it is modern and extensible, with embedded SQLite3 persistence, multi-server support, zero-downtime hot reloading, flood throttling, and local Ollama ai integration — a small daemon with a filing cabinet, a spare set of lungs, and strong opinions about not shouting.

---

## documentation

the full technical documentation and developer guides live in the [`docs/`](docs/README.md) directory, where the bot explains itself at a length irc would never tolerate:

- **[Documentation Index & Roadmap](docs/README.md)**
- **[Plugin Developer Guide & LLM Primer](docs/PLUGIN_DEVELOPMENT.md)** - low-friction plugin creation using `PluginBase`, Cinch conventions, and copy-pasteable templates, for when you want a new trick without first wrestling the whole circus tent.
- **[Architecture & Complete Plugin Inventory](docs/ARCHITECTURE_INVENTORY.md)** - the full reference of all 28 plugins, core libraries, and system invariants; the census, the anatomy chart, and the list of things that must not quietly become other things.
- **[Database & Storage Architecture](docs/DATABASE_AND_STORAGE.md)** - the SQLite3 collections (`extendobot.sqlite3` & `art.sqlite3`), the query api, and `setup_db.py`; where the memories go when the channel scrolls away and pretends nothing happened.
- **[AI & Ollama Subsystem Reference](docs/AI_AND_OLLAMA.md)** - local model integration, Markus persona distillation, context compression, and lowercase typography, which is less a style choice here than a house law with a keyboard.
- **[Authentication & Security Architecture](docs/AUTH_AND_SECURITY.md)** - SASL, NickServ account validation, the ACL hierarchy, and execution sandboxing, because a bot that can do things needs to know exactly who told it to.
- **[Flood Prevention & Throttling System](docs/FLOOD_AND_THROTTLING.md)** - dual-interval group rate limits and pastebin overflow, so enthusiasm arrives at a survivable rate.
- **[Operations, Deployment & Hot-Reloading](docs/HOT_RELOAD_AND_OPERATIONS.md)** - production running, systemd, the live hot reloader, and `verify.rb`; how to keep the creature running and swap its parts without stopping its heart.

---

## quick start

three commands between you and a bot in the channel, looking pleased with itself:

```bash
# 1. Install dependencies
bundle install

# 2. Run verification test suite
bundle exec ruby verify.rb

# 3. Launch the bot
./extendobot
```

---

## license

this project is licensed under the **WTFPL** (Do What The Fuck You Want To Public License) - see the [LICENSE](LICENSE) file for details. the license, mercifully, is exactly as complicated as its name suggests.

# tcpbot ([0])

[![License: WTFPL](https://img.shields.io/badge/License-WTFPL-brightgreen.svg)](LICENSE)
[![Ruby](https://img.shields.io/badge/Ruby-3.x-red.svg)]()
[![Cinch](https://img.shields.io/badge/Framework-Cinch-orange.svg)]()
[![SQLite](https://img.shields.io/badge/Database-SQLite3-blue.svg)]()

an irc bot — nick `[0]`, formerly extendobot — written in Ruby on
the Cinch framework, because apparently the correct response to a
chat protocol from 1988 is to keep bolting new organs onto it. it
connects to multiple irc servers at once, persists everything in
embedded SQLite3, hot-reloads its plugins without disconnecting,
throttles its own output so it never floods a channel, and talks to
local and cloud ai models — a small daemon with a filing cabinet, a
spare set of lungs, and strong opinions about not shouting.

## what it does

28 active plugins in `plugins/` (plus `disabled/` and `wip/`
shelves), covering roughly:

- **channel utilities** — help/command listing, reminders, votes,
  url title fetching, pastebin overflow for long output, logging.
- **toys and text games** — markov chatter, arithmetic/language
  games, art and ascii rendering, assorted one-joke plugins that
  refused to stay one joke.
- **ai** — chat and tool use against a local Ollama instance by
  default, with cloud providers as failover (keys in `.env`, see
  below); a distilled persona, context compression, and lowercase
  typography, which is less a style choice here than a house law
  with a keyboard.
- **operations** — an ACL (access-control list) hierarchy with NickServ/SASL-aware auth,
  sandboxed execution for the dangerous toys, dual-interval flood
  throttling, and a hot reloader: edit a plugin, the running bot
  swaps it in without dropping its connections.

core machinery lives in `classes/` (plugin base, hot reloader,
throttle, sandbox, ai inference, storage); state lives in
`etc/extendobot.sqlite3` (servers, channels, config, acl, plugin
data) and `etc/art.sqlite3` (the indexed art collection).

## quick start

prerequisites: Ruby 3.x with bundler, and Python 3 for the database
setup tool.

```bash
# 1. install dependencies
bundle install

# 2. configure ai providers (optional; local Ollama works keyless)
cp .env.example .env   # then fill in any keys you want

# 3. tell it where to connect (stored in etc/extendobot.sqlite3)
python3 setup_db.py add libera irc.libera.chat:6697 mybot yournick '#chat,#bots'
python3 setup_db.py set-pass libera   # if the nick is registered
python3 setup_db.py list              # inspect what's configured

# 4. run the verification suite (db, art index, plugin loading)
bundle exec ruby verify.rb

# 5. launch the bot
./extendobot
```

`setup_db.py` also does `remove <name>` and `del-pass <name>`
(clear a stored password); run it with no arguments for usage.
there is no init step — the schema auto-creates on first use.
servers marked autoconnect are joined at startup, one bot
instance per server.

## documentation

the full technical documentation and developer guides live in
[`docs/`](docs/README.md):

- **[documentation index & roadmap](docs/README.md)**
- **[plugin developer guide & llm primer](docs/PLUGIN_DEVELOPMENT.md)** — plugin creation using `PluginBase`, Cinch conventions, and copy-pasteable templates.
- **[architecture & complete plugin inventory](docs/ARCHITECTURE_INVENTORY.md)** — all 28 plugins, core libraries, and system invariants.
- **[database & storage architecture](docs/DATABASE_AND_STORAGE.md)** — the SQLite3 collections (`extendobot.sqlite3` & `art.sqlite3`), the query api, and `setup_db.py`.
- **[ai & Ollama subsystem reference](docs/AI_AND_OLLAMA.md)** — local model integration, persona distillation, context compression, and lowercase typography.
- **[authentication & security architecture](docs/AUTH_AND_SECURITY.md)** — SASL, NickServ account validation, the ACL hierarchy, and execution sandboxing.
- **[flood prevention & throttling system](docs/FLOOD_AND_THROTTLING.md)** — dual-interval group rate limits and pastebin overflow.
- **[operations, deployment & hot-reloading](docs/HOT_RELOAD_AND_OPERATIONS.md)** — production running, systemd, the live hot reloader, and `verify.rb`.

## structure

- `extendobot` — main executable: builds a bot per configured
  server, starts the hot reloader.
- `plugins/` — the 28 active plugins, one file each, hot-reloadable.
- `classes/` — core: `Util` (db/config/servers), `PluginBase`,
  `HotReloader`, `Throttle` (in plugins), `Sandbox`,
  `CloudInference`, `Markov`, and friends.
- `etc/` — sqlite databases and bundled data. `setup_db.py` —
  server/config administration without launching the bot.
- `verify.rb`, `test_*.rb` — verification and unit test scripts.
- `docs/` — the manuals above. `Ideas/`, `TODO.md`, `manifest.md` —
  the idea shelf and project notes.

## license

this project is licensed under the **WTFPL** (Do What The Fuck You
Want To Public License) — see the [LICENSE](LICENSE) file.

# [0] Database & Storage Architecture

This document describes the persistence and data storage layer in **[0]**, detailing the SQLite3 migration from legacy MongoDB, the collection emulation layer, table schemas, query semantics, and administrative CLI tools.

---

## 1. Storage Overview

The bot stores all persistent data in two independent SQLite3 databases located in the `etc/` directory:

```
etc/
├── extendobot.sqlite3   # Main bot database: config, servers, channels, ACL, reminders, URLs, state
└── art.sqlite3          # Dedicated ANSI/ASCII art database (56,443 indexed entries)
```

### Why SQLite3?
- **Zero-Dependency Footprint:** No external MongoDB server daemon required; the bot starts instantly in isolated containers, WSL, or bare-metal servers.
- **Embedded Performance:** Direct in-process file access with WAL (Write-Ahead Logging) mode, providing microsecond query response times without TCP network round-trips.
- **ACID Transactions:** Full crash safety and transactional integrity for state updates.

---

## 2. Mongo-Compatible Collection Abstraction (`Util::SQLiteCollection`)

To maintain backwards compatibility with existing plugins while using SQLite3, the core runtime implements a collection adapter layer in [classes/Util.rb](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/classes/Util.rb).

### The Emulation Model
Plugins interact with collections using familiar document methods:
```ruby
collection = Util::Util.instance.getCollection("extendobot", "reminders")
# Or inside any PluginBase:
collection = db("reminders")
```

### Supported API Methods

#### `find(query_hash = {})`
Returns a `Util::SQLiteCursor` that can be chained:
```ruby
cursor = db("urls").find({ "user" => "oz" })
cursor.sort({ "timestamp" => -1 }) # Sort descending
cursor.skip(10)                    # Offset
cursor.limit(5)                    # Limit
rows = cursor.to_a                 # Convert to Array of IndifferentRow hashes
```
- **Regex Querying:** Passing a Ruby Regexp matches fields case-insensitively:
  ```ruby
  db("quotes").find({ "text" => /ruby/i })
  ```
- **Indifferent Access:** Rows returned can be indexed by String or Symbol (`row['content']` or `row[:content]`).

#### `insert_one(document)` / `insert(document)`
Inserts a new record into the collection table:
```ruby
db("reminders").insert_one({
  "user" => "oz",
  "server" => "ircd_chat_6697",
  "content" => "check backups",
  "timestamp" => Time.now.to_i
})
```

#### `update_one(filter, update, upsert: false)`
Updates documents matching `filter`:
```ruby
# Supports MongoDB $set operator or plain hash replacement
db("config").update_one(
  { "server" => "ircd_chat_6697", "key" => "ollama_model" },
  { "$set" => { "val" => "auto" } },
  upsert: true
)
```

#### `delete_one(filter)` / `delete_many(filter)`
Removes records safely using subqueries compatible with SQLite limitations:
```ruby
db("reminders").delete_one({ "user" => "oz", "timestamp" => 1629837123 })
```

---

## 3. Database Schemas & Collections

### A. Primary Database: `etc/extendobot.sqlite3`

| Collection Table | Key Columns / JSON Fields | Purpose |
|---|---|---|
| **`acl:users`** | `user`, `server`, `level` | User access control. `user` matches NickServ account name. |
| **`extendobot:servers`** | `name`, `host`, `port`, `ssl`, `autoconnect` | IRC servers to connect on startup. |
| **`chans:channels`** | `channel`, `server`, `autojoin` | Channel list with autojoin flags. |
| **`extendobot:config`** | `server`, `key`, `val` | Global and per-server settings (`nick`, `pass`, `ollama_model`, context ceilings). |
| **`extendobot:throttles`** | `server`, `command`, `group_size`, `line_delay`, `group_delay`, `enabled` | Dynamic flood rate limits per command tag. |
| **`extendobot:reminders`** | `user`, `server`, `content`, `timestamp` | Stored user reminders. |
| **`extendobot:urls`** | `url`, `user`, `channel`, `server`, `timestamp`, `title` | Channel URL sniffer archive. |
| **`extendobot:say`** | `key`, `val`, `user`, `server` | Custom text snippet bank for `:say`. |
| **`extendobot:barf`** | `text`, `user`, `server` | Sarcastic retort bank. |
| **`extendobot:votes`** | `topic`, `options`, `votes`, `server`, `active` | In-channel poll states and tallies. |

### B. Art Database: `etc/art.sqlite3`
Dedicated database containing **56,443** indexed ASCII and ANSI artwork files.

```sql
CREATE TABLE IF NOT EXISTS art (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT UNIQUE NOT NULL,
  content TEXT NOT NULL,
  author TEXT,
  tags TEXT,
  added_by TEXT,
  timestamp INTEGER
);
CREATE INDEX IF NOT EXISTS idx_art_name ON art(name);
CREATE INDEX IF NOT EXISTS idx_art_tags ON art(tags);
```

---

## 4. Administrative Database CLI Tool: `setup_db.py`

Located in the project root, `setup_db.py` configures IRC servers, autojoin channels, bot nicknames, passwords, and ACLs in `etc/extendobot.sqlite3` without needing to launch the IRC bot.

There is no separate initialization step: the schema auto-creates (`CREATE TABLE IF NOT EXISTS`) on any `setup_db.py` command, and likewise when the bot itself opens the database. A fresh checkout only needs a server added (below) before first launch.

### Commands

#### 1. List Configuration (default)
```bash
python3 setup_db.py
# or explicitly:
python3 setup_db.py list
```
Prints the configured servers, channels, config keys (password values masked), and ACL users, followed by usage text.

#### 2. Add / Replace a Server
```bash
python3 setup_db.py add <name> <host:port> <nick> [admin] [channels]
# Example:
python3 setup_db.py add libera irc.libera.chat:6697 mybot oz '#chat,#bots'
```
- `<host:port>` — the port may be omitted, defaulting to `6667`; port `6697` enables SSL.
- `<nick>` is stored as the server's `nick` config value.
- `[admin]` (optional) is granted ACL level `100` on that server.
- `[channels]` (optional) is a comma-separated autojoin list; a leading `#` is added to any channel missing one.
- Re-running `add` with an existing `<name>` replaces that server's row and the values given.

#### 3. Set / Update NickServ Password
```bash
python3 setup_db.py set-pass <name> [password]
# Example (prompts for the password, keeping it out of shell history):
python3 setup_db.py set-pass ircd
```
Aliases: `pass`, `setpass`, `password`. Stores the password in the `config` table under key `pass` for the specified server (matched by server name or host prefix). If `[password]` is omitted, it is read via a hidden prompt.

#### 4. Remove a Stored Password
```bash
python3 setup_db.py del-pass <name>
```
Aliases: `clear-pass`, `rm-pass`. Deletes the `pass` config value for the specified server.

#### 5. Remove a Server
```bash
python3 setup_db.py remove <name>
```
Alias: `rm`. Deletes the server along with its associated channels, config, and ACL entries.

To inspect raw table contents beyond what `list` shows, query the database directly with the `sqlite3` CLI (see §5), e.g. `sqlite3 etc/extendobot.sqlite3 "SELECT * FROM acl;"`.

---

## 5. Maintenance & Backup Recommendations

- **Live Backups:** SQLite databases can be safely backed up while the bot is running using SQLite's online backup API or CLI:
  ```bash
  sqlite3 etc/extendobot.sqlite3 ".backup etc/extendobot.backup.sqlite3"
  ```
- **Integrity Check:**
  ```bash
  sqlite3 etc/extendobot.sqlite3 "PRAGMA integrity_check;"
  ```

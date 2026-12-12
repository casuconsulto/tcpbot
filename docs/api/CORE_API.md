# [0] Core Ruby API Reference

This document provides a class-by-class, method-by-method technical reference for all core modules, classes, and utilities in **[0]** (`classes/`).

---

## Table of Contents
1. [PluginBase](#1-pluginbase)
2. [Util::Util](#2-utilutil-singleton)
3. [Util::SQLiteCollection](#3-utilsqlitecollection)
4. [Util::SQLiteCursor & IndifferentRow](#4-utilsqlitecursor--indifferentrow)
5. [Util::BotFamily](#5-utilbotfamily)
6. [Util::Bot](#6-utilbot)
7. [Util::ThrottleManager](#7-utilthrottlemanager)
8. [Util::PluginHelper](#8-utilpluginhelper)
9. [Util::PasteMaker](#9-utilpastemaker)
10. [Util::HotReloader](#10-utilhotreloader)
11. [Hooks::ACLHook & Hooks::AuthHook](#11-hooksaclhook--hooksauthhook)
12. [Toilet::Toilet & Toilet::Font](#12-toilettoilet--toiletfont)
13. [Sandbox::Sandbox](#13-sandboxsandbox)
14. [Markov::Markov](#14-markovmarkov)

---

## 1. `PluginBase`
*Source: `classes/PluginBase.rb`*  
The standard base class for modern bot plugins, inheriting from `Cinch::Plugin`.

### Class Methods (DSL)

#### `cmd(pattern_or_str, desc: nil, method: nil, name: nil, acl: 0)`
Registers a primary command.
- **`pattern_or_str`** (`String` | `Regexp`): Command string (e.g. `"echo <text>"`) or regex.
- **`desc`** (`String`, optional): Description for `:help` and `:commands`. Defaults to `":<name>"`.
- **`method`** (`Symbol`, optional): Method to invoke. Defaults to the command root sanitized to an underscore symbol.
- **`name`** (`String`, optional): Explicit name for the command registry.
- **`acl`** (`Integer`, optional): Minimum NickServ permission level required (default: 0). If > 0, automatically wraps the execution in a permission check.
- **Example:**
  ```ruby
  cmd "remind <text>", desc: ":remind <text> - store reminder", method: :add_remind
  cmd "nuke", desc: ":nuke - admin action", acl: 100, method: :nuke_channel
  ```

#### `subcmd(root, sub_pattern, desc: nil, method: nil, acl: 0)`
Registers a hierarchical subcommand under `root`.
- **`root`** (`String`): Top-level namespace (e.g. `"art"` or `"todo"`).
- **`sub_pattern`** (`String`): Subcommand pattern (e.g. `"list"` or `"add <item>"`).
- **Example:**
  ```ruby
  subcmd "art", "list [<query>]", desc: ":art.list - list available art", method: :list_art
  ```

### Instance Methods

#### `db(table, db_name = "extendobot") -> Util::SQLiteCollection`
Returns a Mongo-compatible collection wrapper over the target SQLite table.
- **Example:** `todos = db("todos")`

#### `server_id(m) -> String`
Returns normalized server identifier in `host_port` format (e.g. `"ircd_chat_6697"`).

#### `target_name(m) -> String`
Returns channel name (`#tcpdirect`) if message originated in a channel, or sender's nick if sent via PM.

#### `target_recipient(m) -> Cinch::Channel | Cinch::User`
Returns destination target suitable for direct messaging or file transfers.

#### `check_acl!(m, required_level = 0, silent: false) -> Boolean`
Validates user's NickServ account against required ACL level. Sends access denied reply if false (unless `silent: true`).

#### `async(m = nil, &block) -> Thread`
Executes `block` in an isolated background thread. Catches all exceptions, prints backtraces to logs, and replies to user with a random excuse if an unhandled crash occurs.

#### `reply_or_paste(m, lines, max_lines: 4, title: nil)`
Sends up to `max_lines - 1` lines directly to IRC. If output exceeds threshold, uploads entire content to pastebin and posts the URL.

#### `throttle_stream(m, lines, tag = nil, header: nil)`
Streams lines using `ThrottleManager` dual-interval rate limiting in a non-blocking thread.

#### `excuse -> String`
Generates a random humorous excuse string (e.g. `"quantum decoherence in the server rack"`).

#### `success_msg -> String`
Generates a random success celebration string (e.g. `"smooth like butter"`).

---

## 2. `Util::Util` (Singleton)
*Source: `classes/Util.rb`*  
Core runtime manager and SQLite database gateway.

### Methods

#### `Util::Util.instance -> Util::Util`
Returns the global singleton instance.

#### `getCollection(dbn, col) -> Util::SQLiteCollection`
Fetches or instantiates a table wrapper for database `dbn` and collection `col`.
- **Example:** `Util::Util.instance.getCollection("extendobot", "config")`

#### `hton(host) -> String`
Normalizes a host/port string into a database-safe table key (e.g. `"ircd.chat:6697"` -> `"ircd_chat_6697"`).

#### `getExcuse -> String`
Returns a random excuse string.

#### `getSuccess -> String`
Returns a random success string.

#### `addExcuse(exc) -> Boolean`
Appends a new excuse to the database.

#### `addSuccess(suc) -> Boolean`
Appends a new success message to the database.

#### `getServers -> Array<Hash>`
Retrieves all configured IRC server records from `extendobot:servers`.

#### `addautojoin(server, chan) -> Boolean`
Adds `chan` to the autojoin list for `server` in `chans:channels`.

#### `MainLoop`
Enters the main thread wait loop to prevent interpreter exit while bot threads run.

---

## 3. `Util::SQLiteCollection`
*Source: `classes/Util.rb`*  
Mongo-compatible collection abstraction over SQLite3.

### Methods

#### `initialize(db, table_name)`
Connects to SQLite database and ensures required table and indices exist.

#### `find(filter = {}) -> Util::SQLiteCursor`
Queries documents matching key-value pairs in `filter`. Supports string equality, integers, and `Regexp` values.
- **Example:** `col.find({ "user" => "oz", "active" => 1 })`

#### `insert_one(doc) -> Boolean`
Inserts a single document hash into the table. Generates an auto-incrementing ID.

#### `update_one(filter, update, options = {}) -> Integer`
Updates matching rows. Supports MongoDB `$set` operator or flat replacement hash. Supports `upsert: true`.
- **Example:** `col.update_one({ "key" => "k" }, { "$set" => { "val" => "v" } }, upsert: true)`

#### `delete_one(filter = {}) -> Integer`
Deletes the first row matching `filter`. Uses a subquery for SQLite compatibility.

#### `delete_many(filter = {}) -> Integer`
Deletes all rows matching `filter`.

#### `count -> Integer`
Returns total number of rows in the collection.

---

## 4. `Util::SQLiteCursor` & `IndifferentRow`
*Source: `classes/Util.rb`*  
Chainable Enumerable cursor and hash wrapper.

### `Util::SQLiteCursor` Methods
- **`sort(sort_spec) -> self`**: Sorts rows. Example: `.sort({ "time" => -1 })` or `.sort({ :timestamp => 1 })`.
- **`skip(n) -> self`**: Skips the first `n` rows.
- **`limit(n) -> self`**: Caps results to `n` rows.
- **`results -> Array<Util::IndifferentRow>`**: Returns modified array of results.
- **`each(&block)`**: Enumerable iterator over result rows.
- **`to_a -> Array<Util::IndifferentRow>`**: Materializes results into an array.
- **`count -> Integer`**: Number of results matching criteria.
- **`empty? -> Boolean`**: Whether the cursor yielded zero rows.
- **`first -> Util::IndifferentRow | nil`**: Retrieves first document.

### `Util::IndifferentRow` Methods
Subclasses Ruby `Hash` allowing key access via both strings and symbols: `row['user'] == row[:user]`.

---

## 5. `Util::BotFamily`
*Source: `classes/Util.rb`*  
Multi-server manager overseeing multiple concurrent IRC connections.

### Methods
- **`Util::BotFamily.instance -> Util::BotFamily`**: Singleton accessor.
- **`get(name) -> Util::Bot`**: Retrieves active bot instance by network name.
- **`all -> Array<Util::Bot>`**: Returns all active bot instances.
- **`names -> Array<String>`**: Returns names of all registered bots.
- **`add(opts) -> Util::Bot`**: Creates and registers a new bot configuration.
- **`spawn(opts)`**: Registers and immediately starts a new bot in a dedicated thread.
- **`start(name)`**: Starts the bot identified by `name`.
- **`startAll`**: Concurrently starts all registered bots.
- **`stop(name)`**: Stops the bot identified by `name` and terminates its worker thread.
- **`stopAll`**: Disconnects and terminates all bots.

---

## 6. `Util::Bot`
*Source: `classes/Util.rb`*  
Wraps a single `Cinch::Bot` instance.

### Methods
- **`initialize(opts)`**: Configures TLS, SASL, nickname, autojoin channels, and dynamically loads all plugins from `plugins/*.rb`.
- **`start`**: Connects to the IRC server and enters event processing.
- **`stop`**: Gracefully disconnects from the IRC server.
- **`reload_plugins`**: Dynamically reloads all plugin classes in `c.plugins.plugins`.

---

## 7. `Util::ThrottleManager`
*Source: `classes/Util.rb`*  
Dynamic flood rate limiting engine.

### Methods
- **`self.get(server, target = 'default') -> Hash`**: Retrieves active settings (`group_size`, `line_delay`, `group_delay`, `enabled`) for `target`.
- **`self.set(server, target, key, val) -> Hash`**: Modifies a throttle parameter in memory and persists to SQLite.
- **`self.toggle(server, target) -> Boolean`**: Toggles rate limiting on/off for `target`.
- **`self.reset(server, target) -> Hash`**: Restores factory defaults.
- **`self.all(server) -> Hash`**: Returns all configured profiles for `server`.

---

## 8. `Util::PluginHelper`
*Source: `classes/Util.rb`*  
Mixin module included into plugins.

### Methods
- **`commands -> Array<String>`**: Returns array of all registered command keys in `@@commands`.
- **`send_throttled_lines(m, lines, command_tag = 'default', header: nil, group_size: nil, line_delay: nil, group_delay: nil)`**:
  Slices `lines` into groups and streams them using background delays to prevent `Excess Flood` disconnects.

---

## 9. `Util::PasteMaker`
*Source: `classes/Util.rb`*  
Pastebin upload helper with multi-tier fallback.

### Methods
- **`paste(post, title = nil, language = nil) -> String | nil`**:
  Uploads `post` string to pastebin. Automatically tries `dpaste.org` -> `ix.io` -> `sprunge.us`. Returns the resulting URL or `nil` if all fail.

---

## 10. `Util::HotReloader`
*Source: `classes/HotReloader.rb`*  
Intelligent file watcher and hot-reloader.

### Methods
- **`self.instance -> Util::HotReloader`**: Singleton accessor.
- **`setup_signals`**: Binds `SIGHUP` trap to trigger full reload.
- **`start_watcher(debounce: 2.0)`**: Starts non-blocking background file monitor watching `classes/` and `plugins/`.
- **`check_syntax(path) -> Boolean`**: Executes `ruby -c <path>` to validate syntax before loading.
- **`reload_all(trigger = "manual") -> Hash`**: Validates and hot-reloads core files and plugins across all connected bots.

---

## 11. `Hooks::ACLHook` & `Hooks::AuthHook`
*Source: `classes/Hooks.rb`*  
Cinch hooks for access control.

### Methods
- **`Hooks::ACLHook#aclcheck(m) -> Boolean`**: Resolves `m.user.authname` with NickServ. Compares authenticated account's level against `@@levelRequired`. Returns true if granted.
- **`Hooks::AuthHook#is_authed(m) -> Boolean`**: Checks if user is authenticated with NickServ.

---

## 12. `Toilet::Toilet` & `Toilet::Font`
*Source: `classes/Toilet.rb`*  
Binary-safe UTF-8 TOIlet and FIGlet text banner renderer.

### `Toilet::Toilet` Methods
- **`initialize(fonts_dir = nil)`**: Scans for `.flf` and `.tlf` fonts.
- **`available_fonts -> Array<String>`**: Returns list of all installed font names.
- **`render(text, font_name: 'standard', filters: [], format: :irc, rng: nil) -> Array<String>`**:
  Renders input text into an array of banner lines, applying registry filters
  (specs like `"border"`, `"glitch:3"`, `"neon:line"`) in stage order
  transform → decorate → colorize. Unknown filter names raise `ArgumentError`.
- **`Toilet.register_palette(name, colors)` / `Toilet.register_filter(name, stage:) { |rows, arg, ctx| ... }`**:
  Add a palette (IRC color codes 0-15; the name becomes a filter) or a filter
  at runtime. See `docs/TOILET_FILTERS.md`.
- **`available_filters` / `available_palettes` / `Toilet.known_filter?(spec)`**:
  Registry introspection; palettes are included in the filter list.

---

## 13. `Sandbox::Sandbox`
*Source: `classes/Sandbox.rb`*  
Subprocess isolation runner for shell and Ruby execution.

### Methods
- **`self.exec_command(command, timeout_sec: 5.0, max_lines: 12, max_bytes: 2048) -> Hash`**:
  Executes shell command in isolated child process with timeout and line/byte capping.
- **`self.eval_ruby(code, timeout_sec: 5.0, max_bytes: 2048) -> Hash`**:
  Executes Ruby code snippet in a separate Ruby subprocess.

---

## 14. `Markov::Markov`
*Source: `classes/Markov.rb`*  
Markov chain text synthesis engine.

### Methods
- **`initialize(arity = 2)`**: Initializes order of the chain.
- **`addText(txt)`**: Trains chain with input string.
- **`chain(txt = nil) -> String`**: Generates procedural sentence.
- **`mongoize(chains = nil) -> Hash`**: Serializes Markov dictionary for database persistence.

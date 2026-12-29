# [0] IRC Bot - Plugin Developer Guide & LLM Primer

This document is the definitive developer guide for building plugins for **[0]** (formerly *extendobot*). It is designed to be completely self-contained so it can be read by human developers or pasted directly into any LLM (Claude, ChatGPT, Gemini, local Ollama) as a complete specification for writing new bot features.

---

## 1. Quick Start: The Modern Plugin Pattern (`PluginBase`)

Plugins live in the `plugins/` directory as single Ruby files (`plugins/YourPluginName.rb`). When the bot boots (or when a file changes and hot-reloads), any `.rb` file in `plugins/` that defines a class matching its filename is automatically loaded.

The recommended, lowest-friction way to create a plugin is by inheriting from `PluginBase`.

### Minimal Working Example
```ruby
# frozen_string_literal: true
require_relative '../classes/Util'

class Coinflip < PluginBase
  cmd "coinflip", desc: ":coinflip - flips a random coin (heads or tails)"

  def coinflip(m)
    outcome = rand(2) == 0 ? "heads" : "tails"
    m.reply("#{m.user.nick}: #{outcome}")
  end
end
```

### What `PluginBase` Automates For You
1. **Command Prefix:** Automatically sets `:prefix, /^:/` (all bot commands start with `:`).
2. **Registry:** Automatically registers commands into `@@commands` (for `:help` and `:commands <cmd>`) and `@clist`.
3. **Cinch Plumbing:** Automatically includes `Cinch::Plugin`, `Util::PluginHelper`, `Util::PasteMaker`, and `Hooks::ACLHook`.
4. **Subcommands:** Supports declarative `subcmd` declarations (e.g., `:todo.add`, `:todo.list`).
5. **ACL Protection:** Automatically gates commands behind NickServ authentication levels with `acl: <level>`.
6. **Built-in Helpers:** Gives you instant access to `db()`, `server_id(m)`, `target_name(m)`, `async(m) { ... }`, `reply_or_paste(m, lines)`, and `throttle_stream(m, lines)`.

---

## 2. Command & Subcommand Declarations

### Syntax
```ruby
# Simple command with no arguments
cmd "ping", desc: ":ping - health check", method: :ping

# Command expecting arguments (<text>)
cmd "echo <text>", desc: ":echo <text> - echoes text back", method: :echo

# Subcommand attached to a root namespace
subcmd "todo", "add <item>", desc: ":todo.add <item> - store a todo item", method: :add_todo
subcmd "todo", "list", desc: ":todo.list - list all your todo items", method: :list_todos

# Protected command (requires NickServ ACL level >= 50)
cmd "kick <user>", desc: ":kick <user> - kick user from channel", acl: 50, method: :kick_user

# Custom Regex command
cmd /roll\s+(\d+)d(\d+)$/, name: "roll", desc: ":roll <n>d<sides> - roll dice", method: :roll_dice
```

### Routing Rules
- If no `method:` is specified, the method name is derived from the command name (dots and dashes replaced by underscores). For example, `cmd "hello"` routes to `def hello(m)`, and `subcmd "art", "play"` routes to `def art_play(m)`.
- Arguments in commands:
  - `cmd "foo <bar>"` captures everything after `:foo ` as the second parameter to your method: `def foo(m, bar)`.
  - Custom regex capture groups are passed as sequential arguments: `def roll_dice(m, count, sides)`.

---

## 3. NickServ Authentication & ACL System

Access control in `[0]` is cryptographically tied to **NickServ-authenticated accounts**, preventing nickname-spoofing attacks.

### ACL Levels
| Level | Role | Description |
|---|---|---|
| **0** | Public | Default for everyone. General commands. |
| **10** | Registered / Regular | Trusted users identified with NickServ. |
| **50** | Moderator / Operator | Channel operations, bot configuration, model switching. |
| **100** | Administrator | Full administrative capabilities, server join/part, core reload. |
| **9001** | Superadmin | Owner only. Arbitrary code execution (`:raw.eval`), password management. |

### Enforcing ACL
#### Method A: Declarative (Recommended)
```ruby
cmd "wipe", desc: ":wipe - admin wipe", acl: 50, method: :wipe_all
```
If an unauthenticated user or someone below level 50 attempts `:wipe`, `PluginBase` automatically blocks the execution and replies: `<nick>: access denied (level 50+ required)`.

#### Method B: In-Method Check
```ruby
def custom_action(m)
  return unless check_acl!(m, 50)
  # action continues here...
end
```

---

## 4. SQLite Database Persistence (`db`)

`[0]` provides a MongoDB-compatible collection wrapper over SQLite3 (`Util::SQLiteCollection`). You do not need to write raw SQL strings or manage connections.

### Accessing Collections
Inside any `PluginBase` method, call `db(table_name)`:
```ruby
todos = db("todos")
```
*(By default, tables are placed in `etc/extendobot.sqlite3` under the `extendobot` database namespace).*

### Common Database Operations
```ruby
server = server_id(m)  # Normalized server identifier, e.g. "ircd_chat_6697"

# 1. Insert a document (returns true on success)
todos.insert_one({
  "user" => m.user.nick,
  "server" => server,
  "content" => item,
  "created_at" => Time.now.to_i
})

# 2. Find matching records (returns an Enumerable cursor)
results = todos.find({ "user" => m.user.nick, "server" => server })

# Cursor modifiers:
results.sort({ "created_at" => -1 }) # Sort descending
results.limit(5)                     # Take top 5
results.skip(10)                     # Skip first 10

# Iteration:
results.each do |row|
  # Indifferent access: row['content'] or row[:content]
  puts row['content']
end

# Check count or emptiness:
count = results.count
if results.empty?
  m.reply("#{m.user.nick}: no items found")
end

# 3. Update records (returns number of updated rows)
todos.update_one(
  { "user" => m.user.nick, "server" => server, "content" => item },
  { "$set" => { "completed" => 1 } }
)

# 4. Delete records (returns number of deleted rows)
deleted_count = todos.delete_one({ "user" => m.user.nick, "content" => item })
```

---

## 5. Threading & Asynchronous Operations (`async`)

### The #1 Golden Rule of IRC Bot Development
> **NEVER perform blocking network I/O, external API requests, large database queries, or long computations directly in the command handler thread.**

If you block the main thread, the bot cannot reply to IRC `PING` requests from the daemon and will disconnect with `Ping timeout`.

### Safe Async Execution
Use the `async(m) { ... }` helper. It dispatches a background Ruby thread, catches unhandled exceptions, logs backtraces, and gracefully replies with a randomized excuse if an unhandled crash occurs:

```ruby
def check_price(m, symbol)
  m.reply("#{m.user.nick}: fetching market data...")
  
  async(m) do
    # Heavy network call or HTTP query
    data = Net::HTTP.get(URI("https://api.example.com/price?s=#{symbol}"))
    price = JSON.parse(data)['price']
    m.reply("#{m.user.nick}: #{symbol.upcase} is $#{price}")
  end
end
```

---

## 6. Safe Output & Flood Prevention

IRC servers disconnect bots for `Excess Flood` if they send too many lines in quick succession. `PluginBase` provides two built-in solutions:

### Solution A: Auto-Pastebin Fallback (`reply_or_paste`)
For commands that usually produce 1-3 lines but might occasionally return 20 lines (e.g. search results, status listings, logs):
```ruby
def list_items(m)
  items = db("items").find({ "server" => server_id(m) }).map { |r| r['title'] }
  
  # Sends up to 3 lines directly to IRC.
  # If items exceed 4 lines, sends the first 3 lines, uploads the full output
  # via the paste provider layer, and sends: "for the rest, pls refer to: https://dpaste.org/xyz (via dpaste)"
  reply_or_paste(m, items, max_lines: 4, title: "Item List")
end
```

### Solution B: Group Throttled Streaming (`throttle_stream`)
For ANSI/ASCII art, banners, or intentional multi-line output that the user wants displayed directly in the channel:
```ruby
def banner(m, text)
  banner_lines = generate_ascii(text)
  
  # Uses the bot's dynamic Flood Throttling Manager (ThrottleManager):
  # Sends in slices (default: 4 lines at 0.35s delay, with 1.2s delay between groups).
  throttle_stream(m, banner_lines, 'banner', header: "Rendering banner for #{m.user.nick}:")
end
```

---

## 7. Style & Conventions

1. **Lowercase Typography for AI:** All outputs generated from LLMs or conversational engines must be converted with `.downcase`.
2. **Clean IRC Formatting:** Avoid heavy markdown tables or dense markdown headings (`#`). Plain text with minimal formatting reads best on IRC.
3. **Excuses & Success Messages:** `PluginBase` provides `excuse` and `success_msg` methods for organic responses:
   ```ruby
   m.reply("#{m.user.nick}: #{success_msg}") # e.g. "smooth like butter"
   m.reply("#{m.user.nick}: #{excuse}")      # e.g. "something broke in the matrix"
   ```
4. **Hierarchical Command Naming:**
   - Group related tools under a root command with subcommands: `:remind` and `:remind.list`; `:ai` and `:ai.context`; `:throttle` and `:throttle.set`.
   - Never create flat, disjointed command names when they belong to a category.

---

## 8. Complete Production Templates

### Template 1: External API Plugin with Async & Error Handling
```ruby
# frozen_string_literal: true
require 'net/http'
require 'json'
require 'uri'
require_relative '../classes/Util'

class CryptoTicker < PluginBase
  cmd "crypto <symbol>", desc: ":crypto <symbol> - get current price for a cryptocurrency", method: :price

  def price(m, symbol)
    sym = symbol.strip.downcase
    m.reply("#{m.user.nick}: querying exchange...")

    async(m) do
      url = URI("https://api.coingecko.com/api/v3/simple/price?ids=#{sym}&vs_currencies=usd")
      req = Net::HTTP::Get.new(url)
      req['User-Agent'] = '[0] IRC Bot'
      
      res = Net::HTTP.start(url.host, url.port, use_ssl: true, open_timeout: 3.0, read_timeout: 5.0) do |http|
        http.request(req)
      end

      if res.is_a?(Net::HTTPSuccess)
        data = JSON.parse(res.body)
        if data[sym] && data[sym]['usd']
          m.reply("#{m.user.nick}: #{sym.upcase} is currently $#{data[sym]['usd']} USD")
        else
          m.reply("#{m.user.nick}: symbol '#{sym}' not found.")
        end
      else
        m.reply("#{m.user.nick}: api error (#{res.code} #{res.message})")
      end
    end
  end
end
```

### Template 2: Database CRUD Plugin
```ruby
# frozen_string_literal: true
require_relative '../classes/Util'

class Quotes < PluginBase
  cmd "quote", desc: ":quote - get a random quote from this channel", method: :random_quote
  subcmd "quote", "add <text>", desc: ":quote.add <text> - save a new quote", method: :add_quote
  subcmd "quote", "find <query>", desc: ":quote.find <query> - search quotes", method: :find_quote
  subcmd "quote", "rm <id>", desc: ":quote.rm <id> - (Mod) delete quote", acl: 50, method: :rm_quote

  def random_quote(m)
    quotes = db("quotes").find({ "server" => server_id(m), "channel" => target_name(m) }).to_a
    if quotes.empty?
      m.reply("#{m.user.nick}: no quotes saved for this channel yet.")
    else
      q = quotes.sample
      m.reply("[#{q['id']}] \"#{q['text']}\" — #{q['author']}")
    end
  end

  def add_quote(m, text)
    quote_id = (Time.now.to_f * 1000).to_i.to_s(36)
    db("quotes").insert_one({
      "id" => quote_id,
      "server" => server_id(m),
      "channel" => target_name(m),
      "author" => m.user.nick,
      "text" => text.strip,
      "time" => Time.now.to_i
    })
    m.reply("#{m.user.nick}: quote saved as ##{quote_id}!")
  end

  def find_quote(m, query)
    rxp = Regexp.new(Regexp.escape(query.strip), Regexp::IGNORECASE)
    matches = db("quotes").find({ "server" => server_id(m), "channel" => target_name(m), "text" => rxp }).to_a
    
    if matches.empty?
      m.reply("#{m.user.nick}: no quotes matched '#{query}'.")
    else
      lines = matches.map { |q| "[#{q['id']}] \"#{q['text']}\" — #{q['author']}" }
      reply_or_paste(m, lines, max_lines: 4, title: "Quotes matching #{query}")
    end
  end

  def rm_quote(m, id)
    deleted = db("quotes").delete_one({ "server" => server_id(m), "id" => id.strip })
    if deleted > 0
      m.reply("#{m.user.nick}: quote ##{id} deleted.")
    else
      m.reply("#{m.user.nick}: quote ##{id} not found.")
    end
  end
end
```

---

## 9. Verification & Testing Checklist

Before deploying or running a new plugin:
1. Run syntax verification:
   ```bash
   bundle exec ruby verify.rb
   ```
2. Verify that your class name exactly matches the file basename (`plugins/MyPlugin.rb` -> `class MyPlugin`).
3. Verify that all network requests run inside `async(m) { ... }`.
4. Run live hot reload:
   - In chat, an admin can run `:plug.reload <plugin_name>` or `:plug.hotswap` to load changes live without restarting the bot.

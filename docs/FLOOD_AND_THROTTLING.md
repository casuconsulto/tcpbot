# [0] Flood Prevention & Throttling System

This document outlines the flood prevention and rate-limiting architecture in **[0]**, implemented across [classes/Util.rb](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/classes/Util.rb) (`ThrottleManager` and `send_throttled_lines`) and [plugins/Throttle.rb](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/plugins/Throttle.rb).

---

## 1. Problem Definition: The Excess Flood Trap

IRC daemons enforce strict message burst limits. When an IRC client sends messages too quickly, the daemon's internal queue overflows, resulting in an immediate kill:
```text
*** Disconnected: Excess Flood
```
In `[0]`, features such as the 56k+ ANSI/ASCII art database (`:art <name>`) and multi-line FIGlet/TOIlet banners (`:toilet <text>`) routinely generate between 20 and 150 lines of formatted text. Sending these synchronously floods the daemon.

---

## 2. Multi-Layered Throttling Architecture

Instead of arbitrary pauses, `[0]` employs a **grouped, dual-interval throttling strategy**:

```
      Total Lines: [ L1, L2, L3, L4 ]   --- (Group Delay: 1.2s) --->   [ L5, L6, L7, L8 ]
                         |
           (Line Delay: 0.35s)
                         v
                    Send to IRC
```

### Rate Limiting Parameters
1. **`group_size` (Integer):** Number of lines sent per burst (default: 4 lines).
2. **`line_delay` (Float):** Millisecond delay between lines within the same burst (default: 0.35s).
3. **`group_delay` (Float):** Cooldown pause between successive groups (default: 1.2s).
4. **`enabled` (Boolean):** Master switch allowing instant bypassing if throttling is disabled.

### Non-Blocking Background Threading
All throttled streaming operations run inside isolated `Thread.new` workers. This ensures that while a 100-line art file is being streamed over 30 seconds, **the bot's main Cinch loop remains 100% responsive** to ping/pong requests and commands from other users.

---

## 3. Per-Command Profiles & Persistence

Throttling settings can be customized independently for different commands and are stored persistently in `etc/extendobot.sqlite3` (`throttles` collection):

- **`art`:** Tuned for wide ANSI color blocks.
- **`toilet`:** Tuned for FIGlet text banners.
- **`default`:** Fallback profile applied to all other multi-line plugins.

---

## 4. IRC Control Commands

Configuring throttles requires Moderator permissions (ACL >= 50):

### General Commands (`:throttle`)
```text
:throttle                  - Display current throttle settings for all targets
:throttle <target>         - Display throttle settings for specific command (e.g. :throttle art)
:throttle.set <target> <param> <val> - Configure parameter:
                              :throttle.set art group_size 5
                              :throttle.set art line_delay 0.4
                              :throttle.set art group_delay 1.5
:throttle.toggle <target>  - Toggle throttling on or off
:throttle.reset <target>   - Reset target to factory default values
```

### Dedicated Shortcuts
- **`:art.throttle [<param> <val>]`:** Direct shortcut to view or tune art streaming.
- **`:toilet.throttle [<param> <val>]`:** Direct shortcut for banner throttling.

---

## 5. Automatic Pastebin Overflow (`reply_or_paste`)

For informational commands (such as `:art.list`, search queries, or `:ai` long replies) that should not flood chat, `PluginBase` provides `reply_or_paste`:
- Outputs up to **3 lines** directly in the channel.
- Uploads any remaining output to an external pastebin service.
- Provides a clean fallback link in chat:
  ```text
  [0]: Results (3 shown):
  [0]:   1. ascii_skull.ans
  [0]:   2. dragon_dance.ans
  [0]:   3. cyberpunk_city.ans
  [0]: for the rest, pls refer to: https://dpaste.org/xyz
  ```
- **Provider Dispatch:** `classes/PasteProviders.rb` walks the configured order (`paste_providers` config / `PASTE_PROVIDERS` env; default `dpaste,ix`, casu first at promotion), first success wins, 5s timeouts, https only, host-allowlisted urls. Fallback-served links say so: `for the rest, pls refer to: <url> (via dpaste)`.

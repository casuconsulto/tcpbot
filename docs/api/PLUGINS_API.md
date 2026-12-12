# [0] Plugins Method & API Reference

This document provides a comprehensive, method-by-method technical reference for all 28 active plugins in `plugins/`. For each plugin, this reference documents its class hierarchy, command routing, methods, parameters, ACL requirements, and database collections accessed.

---

## Table of Contents
1. [ACL (`plugins/ACL.rb`)](#1-acl)
2. [Artism (`plugins/Artism.rb`)](#2-artism)
3. [Barf (`plugins/Barf.rb`)](#3-barf)
4. [BotTools (`plugins/BotTools.rb`)](#4-bottools)
5. [Circumstantial (`plugins/Circumstantial.rb`)](#5-circumstantial)
6. [CodeView (`plugins/CodeView.rb`)](#6-codeview)
7. [DynPlug (`plugins/DynPlug.rb`)](#7-dynplug)
8. [FuckMyLife (`plugins/FuckMyLife.rb`)](#8-fuckmylife)
9. [HHH (`plugins/HHH.rb`)](#9-hhh)
10. [Helo (`plugins/Helo.rb`)](#10-helo)
11. [Help (`plugins/Help.rb`)](#11-help)
12. [Loggr (`plugins/Loggr.rb`)](#12-loggr)
13. [Markovian (`plugins/Markovian.rb`)](#13-markovian)
14. [Ollama (`plugins/Ollama.rb`)](#14-ollama)
15. [Pastebin (`plugins/Pastebin.rb`)](#15-pastebin)
16. [PlugTool (`plugins/PlugTool.rb`)](#16-plugtool)
17. [RawCmd (`plugins/RawCmd.rb`)](#17-rawcmd)
18. [RawDog (`plugins/RawDog.rb`)](#18-rawdog)
19. [Regices (`plugins/Regices.rb`)](#19-regices)
20. [Reminder (`plugins/Reminder.rb`)](#20-reminder)
21. [Replace (`plugins/Replace.rb`)](#21-replace)
22. [Say (`plugins/Say.rb`)](#22-say)
23. [SocialEyes (`plugins/SocialEyes.rb`)](#23-socialeyes)
24. [Throttle (`plugins/Throttle.rb`)](#24-throttle)
25. [URLInfo (`plugins/URLInfo.rb`)](#25-urlinfo)
26. [URLThief (`plugins/URLThief.rb`)](#26-urlthief)
27. [Unixfun (`plugins/Unixfun.rb`)](#27-unixfun)
28. [Voteage (`plugins/Voteage.rb`)](#28-voteage)

---

## 1. ACL
- **File:** `plugins/ACL.rb`
- **Class:** `ACL`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Util::ACLHelper`, `Hooks::ACLHook`
- **Database:** `acl:users`
- **Purpose:** Manages user permission levels tied to NickServ-authenticated accounts.

### Methods
- `execute(m)`: Lists all ACL entries for the current server. (Commands: `:acl`, `:acl.ls`).
- `get(m, user)`: Displays the permission level for `user`. (Command: `:acl.get <user>`).
- `add(m, user, level)`: Adds a new user with `level` (ACL >= 100 required). (Command: `:acl.add <user> <level>`).
- `rm(m, user)`: Revokes ACL access for `user` (ACL >= 100 required). (Command: `:acl.rm <user>`).
- `mod(m, user, level)`: Modifies existing user's ACL level (ACL >= 100 required). (Command: `:acl.mod <user> <level>`).

---

## 2. Artism
- **File:** `plugins/Artism.rb`
- **Class:** `Artism`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Util::PasteMaker`, `Hooks::ACLHook`
- **Database:** `etc/art.sqlite3` (`art` table)
- **Purpose:** Searches, streams, and captures 56,443+ ANSI/ASCII art files with flood throttling.

### Methods
- `play(m, name)`: Streams ANSI/ASCII art `name` to IRC using `send_throttled_lines`. (Command: `:art <name>`).
- `list(m, query = nil)`: Searches art filenames. Prints small selection inline and pastes remainder to pastebin. (Commands: `:art.list`, `:art.search`, `:art.query`).
- `listen(m, name)`: Begins capturing pasted art under `name` (ACL >= 10 required). (Command: `:art.listen <name>`).
- `done(m)`: Finalizes active capture and saves to SQLite with provenance. (Command: `:art.done`).
- `cancel(m)`: Aborts the active capture session. (Command: `:art.cancel`).
- `status(m)`: Displays buffer length and elapsed time for active capture. (Command: `:art.status`).
- `user(m, nick = nil)`: Lists art files saved by `nick`. (Commands: `:art.user`, `:art.mine`).
- `info(m, name)`: Displays provenance, author, dimensions, and date for art `name`. (Command: `:art.info <name>`).
- `cmd_throttle(m, param = nil, val = nil)`: Configures flood rate limits for art streaming. (Command: `:art.throttle`).

---

## 3. Barf
- **File:** `plugins/Barf.rb`
- **Class:** `Barf`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** `extendobot:barf`
- **Purpose:** Playful IRC reaction tool.

### Methods
- `barf(m, user)`: Sends a humorous vomiting reaction targeted at `user`. (Command: `:barf <user>`).

---

## 4. BotTools
- **File:** `plugins/BotTools.rb`
- **Class:** `BotTools`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Hooks::ACLHook`
- **Database:** `chans:channels`, `extendobot:config`
- **Purpose:** Bot operational controls, channel joins/parts, autojoin persistence, and NickServ identification.

### Methods
- `bot_info(m)`: Displays bot version, uptime, current server, and joined channels. (Command: `:bot`).
- `join(m, channel)`: Joins target IRC channel (ACL >= 100 required). (Commands: `:bot.join`, `:join`).
- `part(m, channel)`: Parts target IRC channel (ACL >= 100 required). (Commands: `:bot.part`, `:part`).
- `stay(m, channel)`: Joins channel and saves to autojoin database (ACL >= 100 required). (Commands: `:bot.stay`, `:stay`).
- `ident(m)`: Manually triggers NickServ identification using stored password (ACL >= 100 required). (Command: `:bot.ident`).
- `setpass(m, password)`: Sets NickServ password and identifies immediately (PM only, ACL 9001). (Command: `:bot.setpass <password>`).
- `on_connect(m)`: Event listener on `:connect` that automatically identifies with NickServ.
- `on_notice(m)`: Event listener on `:notice` that auto-identifies when NickServ prompts for identification.
- `on_numeric_477(m)`: Event listener on IRC numeric `477` (need registration) that auto-identifies and retries channel joins.

---

## 5. Circumstantial
- **File:** `plugins/Circumstantial.rb`
- **Class:** `Circumstantial`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** `extendobot:excuses`, `extendobot:success`
- **Purpose:** Procedural excuses and celebration phrases.

### Methods
- `excuse(m)`: Returns a random excuse. (Command: `:excuse`).
- `add_excuse(m, text)`: Stores a new excuse into the database. (Commands: `:excuse.add`, `:add-excuse`).
- `success(m)`: Returns a random success celebration. (Command: `:success`).
- `add_success(m, text)`: Stores a new success message into the database. (Commands: `:success.add`, `:add-success`).
- `github(m)`: Returns the official source code GitHub URL for `[0]`. (Commands: `:bot.github`, `:github`).

---

## 6. CodeView
- **File:** `plugins/CodeView.rb`
- **Class:** `CodeView`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Util::PasteMaker`
- **Database:** None
- **Purpose:** Inspects plugin source code live in chat and uploads to pastebin.

### Methods
- `paste(m, plugname)`: Reads source code of `plugins/<plugname>.rb` and uploads to pastebin. (Command: `:paste <plugname>`).

---

## 7. DynPlug
- **File:** `plugins/DynPlug.rb`
- **Class:** `DynPlug`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Hooks::ACLHook`
- **Database:** None
- **Purpose:** In-chat dynamic loading, unloading, and hot reloading of plugins.

### Methods
- `load_plugin(m, plugname)`: Loads plugin from `plugins/<plugname>.rb` (ACL >= 100). (Commands: `:plug.load`, `:load`).
- `unload_plugin(m, plugname)`: Unloads plugin class (ACL >= 100). (Commands: `:plug.unload`, `:unload`).
- `reload_plugin(m, plugname)`: Pre-flight syntax checks and reloads plugin (or 'all' for full reload) (ACL >= 100). (Commands: `:plug.reload`, `:reload`).
- `dynload_plugin(m, plugname, url)`: Downloads remote Ruby code from `url` into `plugins/` and loads it (ACL >= 100). (Commands: `:plug.dynload`, `:dynload`).
- `hotswap(m)`: Triggers complete core and plugin reload across all active bots (ACL >= 100). (Commands: `:plug.hotswap`, `:plug.coreload`, `:hotswap`, `:coreload`).

---

## 8. FuckMyLife
- **File:** `plugins/FuckMyLife.rb`
- **Class:** `FuckMyLife`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** None
- **Purpose:** Fetches random stories from the FMyLife feed.

### Methods
- `fml(m)`: Queries FML feed and replies with a story. (Command: `:fml`).

---

## 9. HHH
- **File:** `plugins/HHH.rb`
- **Class:** `HHH`
- **Mixins:** `Cinch::Plugin`
- **Database:** None
- **Purpose:** Reactive conversational listener with cooldown controls.

### Methods
- `listen(m)`: Listens to incoming chat messages and replies when specific humor triggers are matched without flooding.

---

## 10. Helo
- **File:** `plugins/Helo.rb`
- **Class:** `Helo`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** None
- **Purpose:** Basic health and greeting test.

### Methods
- `execute(m)`: Replies with greeting to the user. (Command: `:helo`).

---

## 11. Help
- **File:** `plugins/Help.rb`
- **Class:** `Help`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** In-memory `@@commands`
- **Purpose:** Hierarchical topic and keyword help browser.

### Methods
- `gethelp(m, topic = nil)`: Looks up exact command, category prefix, or keyword description. (Command: `:help [<topic>]`).

---

## 12. Loggr
- **File:** `plugins/Loggr.rb`
- **Class:** `Loggr`
- **Mixins:** `Cinch::Plugin`
- **Database:** File-based logs (`logs/<channel>.log`)
- **Purpose:** Structured channel message logging.

### Methods
- `listen(m)`: Records incoming message timestamps, nicks, and content.

---

## 13. Markovian
- **File:** `plugins/Markovian.rb`
- **Class:** `Markovian`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** `Markov::Markov` engine
- **Purpose:** Procedural sentence synthesis using Markov chains.

### Methods
- `markov(m, length = nil, seed = nil)`: Generates procedural text of optional word count and seed. (Command: `:markov`).
- `chainsaw(m, url)`: Scrapes website at `url` and trains Markov dictionary. (Command: `:markov.chainsaw <url>`).

---

## 14. Ollama
- **File:** `plugins/Ollama.rb`
- **Class:** `Ollama`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Util::PasteMaker`, `Hooks::ACLHook`
- **Database:** `extendobot:config`
- **Purpose:** Local AI integration, Markus persona, context memory, and auto-summarization.

### Methods
- `ask(m, prompt)`: Sends prompt with multi-turn user attribution to Ollama, downcases response, and outputs to IRC. (Commands: `:ai <prompt>`, `:ollama <prompt>`).
- `show_context(m)`: Shows turn count, estimated token usage, active summary, and nicks. (Commands: `:ai.context`, `:ollama.context`).
- `cmd_summarize_context(m)`: Compresses active conversation history into a 2-3 sentence summary. (Commands: `:ai.context.summarize`, `:context.summarize`).
- `cmd_set_context_limit(m, limit_str)`: Sets message turn ceiling. (Command: `:ai.context.limit <n>`).
- `cmd_set_context_tokens(m, tokens_str)`: Sets estimated token ceiling. (Command: `:ai.context.tokens <n>`).
- `clear_context(m)`: Wipes conversation history for current channel/PM. (Commands: `:ai.clear`, `:ai.reset`).
- `list_models(m, filter = nil)`: Queries `/api/tags` and lists installed models (ACL >= 10). (Commands: `:ai.models`, `:ollama.models`).
- `set_model(m, new_model)`: Switches active model for current network (ACL >= 50). (Commands: `:ai.setmodel`, `:ollama.setmodel`).
- `pull_model(m, model_name)`: Starts streaming background model download (ACL >= 50). (Commands: `:ai.pull`, `:ollama.pull`).
- `pull_status(m, model = nil)`: Checks percentage of active model pull. (Commands: `:ai.pull.status`, `:ollama.pull.status`).
- `query_models(m, search)`: Searches official Ollama registry. (Commands: `:ai.query`, `:ollama.query`).
- `set_system(m, new_sys)`: Sets system prompt or `:ai.system reset` (ACL >= 50). (Command: `:ai.system <text>`).
- `summarize_context!(context_key, server, model, target_name)`: Background worker performing LLM summarization.

---

## 15. Pastebin
- **File:** `plugins/Pastebin.rb`
- **Class:** `Pastebin`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Util::PasteMaker`
- **Database:** None
- **Purpose:** In-channel paste creation.

### Methods
- `paste_cmd(m, text)`: Creates a pastebin entry containing `text` and returns link. (Command: `:pastebin <text>`).

---

## 16. PlugTool
- **File:** `plugins/PlugTool.rb`
- **Class:** `PlugTool`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** In-memory plugin registry
- **Purpose:** Command discovery and hierarchical command browser.

### Methods
- `pluginfo(m, query = nil)`: Produces top-level command list (marking `*` for subcommands), or drills into specific subcommands when queried. (Commands: `:commands [<cmd>]`, `:plug`, `:plug.list`, `:plug.commands`).

---

## 17. RawCmd
- **File:** `plugins/RawCmd.rb`
- **Class:** `RawCmd`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Hooks::ACLHook`
- **Database:** None
- **Purpose:** Raw IRC protocol command injection (Superadmin only).

### Methods
- `raw(m, cmd)`: Sends raw line directly across the IRC socket (ACL 9001 required). (Command: `:rawcmd <line>`).

---

## 18. RawDog
- **File:** `plugins/RawDog.rb`
- **Class:** `RawDog`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Hooks::ACLHook`
- **Database:** None
- **Purpose:** Isolated subprocess execution for shell commands and Ruby code (Superadmin only).

### Methods
- `raw_exec(m, cmd)`: Executes terminal command in isolated child process (ACL 9001 required). (Commands: `:raw <cmd>`, `:raw.exec <cmd>`, `:exec <cmd>`).
- `raw_eval(m, rcode)`: Evaluates Ruby code in a separate Ruby subprocess (ACL 9001 required). (Commands: `:raw.eval <code>`, `:eval <code>`).

---

## 19. Regices
- **File:** `plugins/Regices.rb`
- **Class:** `Regices`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** None (in-memory ring buffer)
- **Purpose:** In-channel sed-style regex text substitution.

### Methods
- `replace(m, search, replacement, global = nil)`: Replaces occurrences of `search` with `replacement` in recent channel history. (Command: `s/<search>/<replace>/[g]`).
- `match_search(m, search)`: Finds and displays recent message matching `search`. (Command: `m/<search>/`).

---

## 20. Reminder
- **File:** `plugins/Reminder.rb`
- **Class:** `Reminder`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** `extendobot:reminders`
- **Purpose:** Persistent reminders for users.

### Methods
- `remind(m, reminder)`: Stores a new reminder. (Commands: `:remind <text>`, `:remind-me <text>`).
- `list(m)`: Displays reminders saved for the calling user. (Commands: `:remind`, `:remind.list`, `:list-reminders`).
- `remove(m, regex, global = nil)`: Deletes reminders matching regex. (Commands: `:remind.rm /<regex>/[g]`, `:rm-reminder`).

---

## 21. Replace
- **File:** `plugins/Replace.rb`
- **Class:** `Replace`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** None
- **Purpose:** String and text substitution.

### Methods
- `replace(m, text)`: Performs text substitution.

---

## 22. Say
- **File:** `plugins/Say.rb`
- **Class:** `Say`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Hooks::ACLHook`
- **Database:** `extendobot:say`
- **Purpose:** Echo and message speaking tool.

### Methods
- `say(m, text)`: Echoes `text` to current channel. (Command: `:say <text>`).
- `say_to(m, target, text)`: Sends `text` to `target` channel or user (ACL >= 50 required). (Command: `:say.to <target> <text>`).

---

## 23. SocialEyes
- **File:** `plugins/SocialEyes.rb`
- **Class:** `SocialEyes`
- **Mixins:** `Cinch::Plugin`
- **Database:** `extendobot:karma`
- **Purpose:** Karma tracking (`nick++` / `nick--`) and user social stats.

### Methods
- `karma(m)`: Listens for karma modifications and replies with updated totals.

---

## 24. Throttle
- **File:** `plugins/Throttle.rb`
- **Class:** `Throttle`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Hooks::ACLHook`
- **Database:** `extendobot:throttles`
- **Purpose:** View and configure per-command flood rate limits.

### Methods
- `get_throttle(m, target = nil)`: Shows rate limits for `target` (or all targets). (Commands: `:throttle [<target>]`, `:throttle.get`).
- `set_throttle(m, target, param, val)`: Sets rate limit parameter (ACL >= 50). (Command: `:throttle.set <target> <param> <val>`).
- `toggle_throttle(m, target)`: Toggles throttling on or off (ACL >= 50). (Command: `:throttle.toggle <target>`).
- `reset_throttle(m, target)`: Restores default settings (ACL >= 50). (Command: `:throttle.reset <target>`).

---

## 25. URLInfo
- **File:** `plugins/URLInfo.rb`
- **Class:** `URLInfo`
- **Mixins:** `Cinch::Plugin`
- **Database:** None
- **Purpose:** Automatically scrapes titles and metadata for links posted in channel.

### Methods
- `scrape_url(m, url)`: Downloads page headers and HTML title tag and posts to channel.

---

## 26. URLThief
- **File:** `plugins/URLThief.rb`
- **Class:** `URLThief`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** `extendobot:urls`
- **Purpose:** Sniffs and archives links posted in chat into a searchable database.

### Methods
- `rand_url(m)`: Returns a random link from the URL database. (Commands: `:url`, `:url.rand`).
- `find_url(m, query)`: Searches stored URLs matching `query`. (Commands: `:url.find <query>`, `:url.list <query>`).
- `sniff(m)`: Background listener recording posted URLs.

---

## 27. Unixfun
- **File:** `plugins/Unixfun.rb`
- **Class:** `Unixfun`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`, `Util::PasteMaker`
- **Database:** None
- **Purpose:** Terminal utilities: FIGlet/TOIlet banner rendering with flood throttling, cowsay, fortune.

### Methods
- `toilet(m, args)`: Parses font and filter flags (`-F <spec>` or `--<spec>` for any registered filter/palette), renders banner, and streams using `send_throttled_lines`. Unknown filters get an error reply. (Command: `:toilet [-f <font>] [-F <filter>]... <text>`).
- `toilet_filters(m)`: Lists registered filters and palettes. (Command: `:toilet.filters`).
- `list_fonts(m, search = nil)`: Displays installed TOIlet fonts; uses pastebin overflow if list exceeds 4 lines. (Command: `:toilet.fonts [<search>]`).
- `cowsay(m, text)`: Renders text through cowsay. (Command: `:cowsay <text>`).
- `fortune(m)`: Returns a fortune cookie message. (Command: `:fortune`).

---

## 28. Voteage
- **File:** `plugins/Voteage.rb`
- **Class:** `Voteage`
- **Mixins:** `Cinch::Plugin`, `Util::PluginHelper`
- **Database:** `extendobot:votes`
- **Purpose:** In-channel polling, voting, and tallying.

### Methods
- `start_vote(m, topic)`: Initiates a new vote on `topic`. (Command: `:vote <topic>`).
- `set_options(m, options)`: Sets voting choices. (Command: `:vote.opt <options>`).
- `tally(m)`: Tallies votes and outputs results. (Command: `:vote.tally`).

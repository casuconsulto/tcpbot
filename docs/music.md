# :music — la.playa control + synced lyrics in irc

provenance: oz, dec 16 2026 ~23:46–23:51 cst — steal pyylmeaux-style
line-by-line lyrics in #tcpdirect via tcpbot, synced to la.playa
playback position, lrclib synced lines, honest fallback when none;
`:music` commands control playback; `:np` becomes `:music.now` /
`:music.np`; search / start playlist / queue; pls radio stream;
stream mode default, direct mode = songs. everything below that oz
didn't say is tacitus framing, marked where it binds.

implementation: `plugins/Music.rb` (replaces `plugins/NowPlaying.rb`,
deleted). tests: `test_music.rb`.

## command table

read-only, anyone (acl 0):

| command | does |
|---|---|
| `:music.now` | now playing: title - artist, position/duration, playing/paused, queue pos, shuffle/repeat |
| `:music.np` | now playing + listen link (folds old `:np.link`) |
| `:music.search <q>` | top 8 library matches, numbered for play/queue |
| `:music.playlists` | playlist names + track counts (compact, capped) |
| `:music.lyrics` / `:music.lyrics.status` | lyrics engine state |
| `:music.pls` / `:music.radio` | radio pls url + stream url |
| `:music.help` | pointer to `:help music` (every subcommand has its own help entry) |

control, acl 50+ (see auth model):

| command | player cmd sent |
|---|---|
| `:music.play` | `play` (resume) |
| `:music.play <n\|query>` | `play-track {track_id, title}` — direct mode, one song now |
| `:music.pause` / `:music.toggle` / `:music.stop` | same-named |
| `:music.next` / `:music.prev` | same-named |
| `:music.queue <n\|query>` | `queue {track_id, title}` (append) |
| `:music.queue.next <n\|query>` | `queue {track_id, title, next:true}` |
| `:music.playlist <name\|id>` | `playlist {playlist_id, name}` — **not live yet**, see below |
| `:music.volume <0-100\|0.0-1.0>` | `volume {level}` (0-1) |
| `:music.mute [on\|off]` | `mute {muted}` or toggle |
| `:music.shuffle [on\|off]` | `shuffle {on}` or toggle |
| `:music.repeat [off\|all\|one]` | `repeat {mode}` or cycle |
| `:music.seek <+30\|-30\|83\|1:23>` | `seek {seconds}` relative / `{position}` absolute |
| `:music.lyrics.on` / `:music.lyrics.off` | start/stop the lyrics engine in this channel |

`:np` is removed, no alias (oz: np *becomes* music.now/music.np).
the help index entries `np` / `np.link` are deleted on plugin load so
`:help` doesn't advertise a dead command after hot-reload.

`<n>` refers to the caller's own last `:music.search` numbering
(per-nick, 10 min expiry). `<query>` searches fresh: one clear winner
plays/queues directly, otherwise the numbered list comes back and
nothing is sent — never guess between near matches.

## auth / acl model

**no approval card** (oz dec 17 2026 14:28 cst: "music requests no
approval relay api same daemon"). this replaces the dec 16
two-gate model (acl 50 + daemon approval card via the mcp command
key). the gate now:

1. **tcpbot acl 50** (`acl:` in PluginBase, nickserv-identified +
   acl row). today the acl table has exactly one human: oz (100 on
   ircd.chat:6697, 9001 legacy). so control is effectively oz-only
   until oz grants someone else with `:acl.add <nick> 50`. that is
   the point: random channel users cannot hijack playback.
2. **separate tcpbot relay credential.** tcpbot sends its own key
   (`LAPLAYA_TCPBOT_KEY` env; player api env `PLAYER_TCPBOT_KEY`),
   never the mcp command key and never oz's session token. the api
   tags entries origin=`remote` (the daemon's no-gate contract, so
   no card) plus via=`tcpbot` and requested_by=`<nick>` — those
   fields are the audit record, and tcpbot logs one line per
   mutation (nick, cmd, track; no key). the tcpbot key is
   music-commands-only api-side: every `__dialogue` / `__view` /
   `__hub` / `__diagnostics` / deck fan-out command is 403 for it,
   and it can neither receive commands nor touch the result
   channel. mcp-origin commands still approval-card as before;
   only the tcpbot relay path is ungated.
3. **per-nick rate limit:** 20 control commands/min in the plugin,
   so a borrowed/compromised acl-50 nick can annoy but not flood
   playback. over limit replies named rate-limited, nothing sent.

lyrics on/off is acl 50 for the same reason: it's a channel-flood
switch. lyrics *status* is public.

key handling: `LAPLAYA_TCPBOT_KEY` from env / tcpbot `.env`
(cloudinference loads `.env` into ENV at boot; the plugin also reads
`.env` directly as fallback, same pattern as pastebin key in Util).
never committed, never logged, never echoed. unset → control
commands reply `music: control not configured (LAPLAYA_TCPBOT_KEY
unset on tcpbot)` and read-only commands keep working. installing
the key is oz's/parent's step: mint a fresh value, set it as
`PLAYER_TCPBOT_KEY` on the player api and `LAPLAYA_TCPBOT_KEY` in
`/srv/projects/tcpbot/.env`, then it takes effect on next hot-reload
via the direct `.env` read — no restart. until both sides are set,
control is inert (401 / not-configured), read-only keeps working.

replies are honest about delivery, not execution: a sent command
replies `♪ next sent`, not "skipped" (the playing session polls;
nothing has necessarily happened yet). api rejections surface their
error name; 401 says the tcpbot key was rejected.

## stream vs direct modes

- **stream mode (default):** listeners follow oz. `:music.pls`
  hands out `https://api.casuconsulto.click/player/radio.pls`,
  which points at `https://api.casuconsulto.click/player/radio.mp3`
  — a continuous stream of whatever oz is playing, in sync for
  everyone who tunes in. lyrics in channel sync to the same
  position, so stream listeners and the lyric lines agree.
- **direct mode:** individual songs. `:music.play <n|query>` /
  `:music.queue` act on oz's player queue directly (one track, then
  oz's queue continues), and `:music.np`'s listen link is the
  per-song page. direct = songs, stream = radio.

the pls/stream endpoints are the player layer's contract (sibling
build); tcpbot only hands out the urls. if they 404, that's the
player layer not landed yet, not a tcpbot bug.

## playlist start — needed player-layer command

the command api today (`api/player/_command.js`) accepts play,
pause, toggle, stop, next, prev, seek, volume, mute, shuffle,
repeat, play-track, queue. **no playlist load.** tcpbot implements
`:music.playlist` against this spec'd addition:

```
POST /player/command  {cmd: "playlist", playlist_id: "sys:sc-mine", name: "soundcloud · mine"}
```

player layer to implement: add `playlist: ['playlist_id', 'name']`
to COMMANDS, validate playlist_id (non-empty string ≤128), and in
the playing client: resolve the playlist (same source as
GET /player/playlists + library membership), replace the queue with
its tracks (honoring current shuffle), start at track 1 (or a
shuffle pick), toast the playlist name. (landed dec 16–17 2026:
`playlist` + `play-playlist` are in COMMANDS; via tcpbot it relays
ungated like every :music control, see auth model.)

until that lands, the api answers 400 `unknown command` and tcpbot
replies with the named error: `music: playlist start not live on
player api yet (needs cmd:playlist — docs/music.md)`. no fake
success, no client-side queue stuffing as a workaround (queue cap is
20 and it would fight oz's queue).

## lyrics engine

- enabled per channel by `:music.lyrics.on` (one channel at a time;
  enabling elsewhere moves it). poll thread runs only while enabled:
  GET `/player/now` every ~1s. disabled = no polling, no thread.
- track change (or first enable): fetch synced lyrics.
  1. cached library entry's `synced_lyrics` if the library cache is
     warm and has one (suno tracks carry lyrics in-library).
  2. lrclib `GET https://lrclib.net/api/get?artist_name=&track_name=&duration=`
     (duration seconds from /now). fallbacks, in order: title
     contains ` - ` → split as artist/track (uploader pattern, the
     pond swap); artist/track swapped; no-duration retry. first
     response with `syncedLyrics` wins. results cached per track_id
     (including negative, so a lyric-less track isn't refetched
     every poll).
- lrc parse: `[mm:ss.xx]` stamps (multiple stamps per line ok),
  `[offset:]` applied, metadata tags ignored, empty-text lines
  dropped (instrumental gaps stay silent).
- scheduling: a line posts when playback position crosses its
  timestamp (0.35s lead so it lands as sung, given ~1s poll +
  irc latency). pure scheduler class, unit-tested.
- flood limits: **min 1.0s between lyric lines**; if several lines
  come due inside the window (fast verse, poll hiccup), only the
  latest due line posts — stale intermediates are skipped, never
  dumped as a backlog. one line per post, `♪ <line>`, truncated to
  400 chars.
- pause: position freezes, nothing posts; resume continues from
  the same cursor. stale/no-track: silence, cursor held.
- seek: position jump >2.5s from wall-clock expectation resets the
  cursor to the first line after the new position — skipped lines
  are not dumped, and seeking back re-sings from there. dedupe is
  by line index, so a repeated chorus line still posts each time
  it's sung; the same index never posts twice without a seek.
- track change resets everything and announces once:
  `♪ lyrics: <title> - <artist> (synced, N lines)`.

### fallback rules

no synced lyrics (lrclib miss, plain-only, fetch error): **one**
honest line per track — `♪ no synced lyrics for <title> - <artist>
— staying quiet` — then silence for that track. plain lyrics are
never dumped line-by-line unsynced (wrong timing is worse than
quiet, and it's a flood), and lyrics are never invented. if oz
later wants a plain-lyrics mode, it's a new explicit toggle, not a
fallback.

## bownser coordination

bownser (go daemon) has its own `/np [link]`: oz types it in
hardchats, daemon intercepts, posts the same `♪ NP:` line tcpbot
used to, silence when nothing playing. checked dec 16: bownser
checkout is clean, main ahead 3 unpushed — **not touched** by this
build (daemon restart rule + unpushed state).

coordination spec, for when oz wants the fold:
- `/np` in bownser stays as-is for now: it's oz's own send, no acl
  question, and its silence semantics suit a slash command. it does
  not conflict with `:music.*` (different prefix, different actor).
- eventual fold: bownser `/np` → same format as `:music.np`
  (position + link), and optionally `/music <sub>` in hardchats
  translating to the same command api — control from bownser needs
  its own scoped credential decision (oz dec 17 2026 removed the
  card for tcpbot :music only; the mcp command key stays
  card-gated), never oz's token.
- one source of truth for formatting: this doc's `:music.now` line.
  if the format changes, change both.

## owed / open

- parent/oz: mint the tcpbot relay key, set `PLAYER_TCPBOT_KEY`
  on the player api + `LAPLAYA_TCPBOT_KEY` in ec2 tcpbot `.env`,
  deploy api, hot-reload plugin — control commands are inert
  until then; read-only + lyrics work without it. (dec 17 2026
  no-approval change; the old `LAPLAYA_COMMAND_KEY` copy on
  tcpbot, if any, is no longer read by :music and can go.)
- player layer: `cmd:playlist`, radio pls/mp3 endpoints.
- oz eyeball: lyric line timing/lead, min-interval feel in
  #tcpdirect, acl-50 = oz-only-until-granted.

## stream-mode np + driving (oz dec 17 2026)
oz: ":music.np nothing playing stream mode fix" + "music command
entirely driving radio stream mode". mechanism: station =
primary session (desktop-daemon), poll_seen fresh + now_playing
is_playing true, while top-level heartbeat stale/is_playing false;
formatter read top-level only. fix: effective_now() — fresh
primary session overrides stale top-level, radio marker, position
omitted when unknown, rotated track title resolved from library,
lyrics scheduler skips when position unknown. driving surface
already acl50 via command api (play/pause/toggle/stop/next/prev/
queue/queue.next/playlist/volume/mute/shuffle/repeat/seek);
added :music.skip alias + :music.start <n|query> (playlist match
else song). direct mode fallback: play-track/queue act on player
queue; stream listeners follow station. playlist cmd still
player-layer dependent (named error if api 400s).
search (oz dec 17 14:07 cst): matches title+artist+album, up to 25
numbered results per nick each with stable [track_id], long lists
dpaste via Util::PasteMaker (top 5 inline + link), :music.play <n>
plays entry n from caller's last search, :music.play <id> plays by
stable id. same for queue/start.

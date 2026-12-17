# :music.pond — retention pond commands in tcpbot

provenance: oz, dec 17 2026 00:01 cst, exact: "it might be
beneficial to add a retention pond command to it for people with
high enough acl", then "command is :music.pond". "might be
beneficial" = discussion, not build order. everything below oz's
two sentences is tacitus framing [prov: c] unless tagged.

## what the retention pond is (grounded)

the retention pond is tunes-add (retention-pond repo, v1.5.5): a
music download/tag service. paste a youtube/soundcloud/suno link
(or search), it downloads audio, tags it, fetches lyrics/cover,
drops a finished mp3 in the media folder. one shared passcode per
instance, no accounts, operator-run. queue + history + download
ledger (deleted tracks stay deleted; playlist resubmit skips
tombstones) + batch enqueue (≤200 new tracks/playlist submit).

master/delegate: master holds queue/library/ledger; delegates are
outbound-only workers on other machines that claim jobs, run the
yt-dlp/ffmpeg/tag pipeline, ship mp3 back. delegate credential is
scoped to /api/delegate/* only, rejected elsewhere in code.
suno stays master-only in delegate v1.

dec 12 2026 history: cloudzy pond-delegate at concurrency 3
claimed 3 youtube jobs at once (~390m peak/job), 1gb box thrashed,
all vhosts down. oz exact: "drop cloudzy pond concurrency back
to 1" [prov: a]. delegate then removed on box (disable --now),
token not revoked master-side; return ceiling concurrency 1 +
448m cap [prov: b, tacitus framing oz approved whole; re-enable
is oz's call clause is tacitus framing].

api surface today (app.py): GET /api/status (public), /api/queue,
/api/history, /api/search, /api/delegates (passcode auth);
POST /api/enqueue, /api/retry, /api/cancel, /api/delete,
/api/clear-done, /api/tags, /api/retag (passcode auth);
machine credential POND_MACHINE_TOKEN exists for server-to-server
authed routes without passcode (name only here, never value).

so the two readings collapse into one: the pond IS the music
request queue — requested songs sit in it until downloaded/tagged
into the library the radio station plays from. :music.pond under
the :music namespace (radio plan, docs/music.md) is management of
that queue from irc. the other reading (generic job queue) is the
same mechanism; no separate bidipoqo surface proposed here —
bidipoqo is agent wake spool, different beast, not pond.

## command shape [prov: c]

read-only, acl 10+ (registered; queue contents are oz's library
business, not public — open decision 1):

| command | does |
|---|---|
| `:music.pond` / `:music.pond.status` | depth queued/running/failed/done, oldest queued age, delegates online + wall state, master worker state |
| `:music.pond.list [n]` | next n queued (default 8, cap 15): id short, artist - title, source, age, requester if known |
| `:music.pond.failed` | failed jobs with error class, numbered for retry |
| `:music.pond.delegates` | delegate roster: name, last heartbeat, sources, walled sources |

mutating, acl 50+ (same tier as :music control):

| command | does |
|---|---|
| `:music.pond.add <url\|query>` | enqueue (url direct; query = search, one clear winner or numbered list, never guess — same rule as :music.play) |
| `:music.pond.retry <id\|n>` | retry failed job |
| `:music.pond.cancel <id\|n>` | cancel queued/running job (confirm if running) |
| `:music.pond.bump <id\|n>` | move queued job to front (priority) — needs pond-side reorder support, see gaps |
| `:music.pond.pause` / `.resume` | pause/resume claiming (master + delegates) — needs pond-side support, see gaps |
| `:music.pond.clear-done` | sweep done to history (exists in api) |

destructive, acl 100+:

| command | does |
|---|---|
| `:music.pond.delete <id\|n>` | delete track + tombstone (ledger sticks; confirm required, name exact track in confirm prompt) |
| `:music.pond.drain` | cancel all queued (confirm with count; running jobs finish) |

no delegate management from irc (create/revoke tokens stays web
ui — credential issuance in channel is a bad shape). no passcode
commands ever.

## acl model

existing tcpbot acl (docs/AUTH_AND_SECURITY.md): 0 public,
10 registered, 50 moderator/operator, 100 administrator,
9001 superadmin; nickserv-identified required for privileged,
authname checked not nick. today exactly one human has rows:
oz (100 ircd.chat, 9001 legacy) [per docs/music.md]. so acl 50+
= oz-only until oz grants :acl.add <nick> 50 — that is the
"high enough acl" gate oz named, no new tier invented.

second gate? :music control has player approval card because
playback moves in oz's room. pond mutations don't need a card:
they're queue edits, reversible except delete/drain (confirm +
acl 100 covers), and carding every enqueue kills the point
(request a song from channel). [prov: c, open decision 2]

## implementation route [prov: c]

tcpbot plugin (extend plugins/Music.rb or new Pond.rb under
:music.pond matchers) calling pond http api with
POND_MACHINE_TOKEN bearer from tcpbot .env — same key pattern as
LAPLAYA_COMMAND_KEY: env only, never committed/logged/echoed,
hot-reload picks it up, unset = commands reply not-configured
and :music playback unaffected.

not direct db/file access: pond state is json files owned by
master process (queue/library/history/ledger), no db; writing
under it races the master and bypasses tombstone/ledger logic.
api is the contract; delegate-token scoping in code shows the
pond already thinks in scoped credentials — if machine token is
too broad (it unlocks authed routes generally), spec a scoped
pond-operator token class (queue read + enqueue/retry/cancel,
no delete, no delegates) as pond-side slice. [open decision 3]

audit: every mutating command logged tcpbot-side (nick authname,
acl, command, job id, result) + pond-side request origin tag if
api accepts one (origin=irc:<authname>) so history shows who
queued what. rate limits: enqueue 5/min/nick, mutations 10/min,
list/status 6/min; reply caps like :music (numbered, truncated).
confirm flow: destructive replies "confirm with :music.pond.confirm
<token>" token single-use 60s bound to nick+action+target.

## pond-side gaps (needed before/with build)

1. pause/resume claiming: no api today. master flag checked by
   master workers + delegate claim endpoint returns empty/paused.
2. bump/reorder: queue order api (move job to front) or priority
   field claim respects.
3. requester attribution: enqueue origin field persisted on job +
   history (irc nick), shown in list.
4. scoped operator token (decision 3) if machine token too broad.
5. status payload: confirm /api/status carries depth/oldest/
   delegate wall state or extend; public status must not leak
   queue contents — authed status variant for tcpbot.

## open decisions for oz

1. read tier: acl 10 (registered can see queue) or 50 (oz-only
   until grants)? recommendation 10 status/list, 50 mutations.
2. approval card for enqueue by non-oz acl-50, or acl is enough?
   recommendation acl enough, audit log covers.
3. scoped pond-operator token vs reuse POND_MACHINE_TOKEN?
   recommendation scoped, delete excluded.
4. pause/bump in v1 or status/list/add/retry/cancel first?
   recommendation v1 = status/list/add/retry/cancel/failed,
   pause/bump/delete/drain v2.
5. does pond.add belong to everyone (acl 0 request-a-song, the
   radio-station social shape) with acl only on management?
   oz said command for high acl; request path may differ.

no build until oz go. slices when greenlit: pond api gaps ->
tcpbot plugin read-only -> mutations -> destructive + confirm.
tests red-first, hot-reload deploy, dm/#hardchats-test proof,
never #tcpdirect unprompted.

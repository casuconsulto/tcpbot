# :music.pond — retention pond commands in tcpbot

provenance: oz, dec 17 2026 00:01 cst, exact: "it might be
beneficial to add a retention pond command to it for people with
high enough acl", then "command is :music.pond". "might be
beneficial" = discussion, not build order. everything below oz's
two sentences is tacitus framing [prov: c] unless tagged.
amendment dec 17 2026 00:03 cst, oz exact: "also
:music.pond.add. :music.pond.search[.youtube/soundcloud/whatever]
to find music as well" [prov: a for the two commands existing;
shape below is tacitus framing].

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
5. resolved dec 17 2026 00:03 cst: everything acl-gated, no
   acl0 request-a-song [prov: a, oz tapped].

## add + search amendment (oz dec 17 2026 00:03 cst) [prov: c shape]

grounded sources (retention-pond app.py today): search exists
for youtube (ytsearch) and soundcloud (scsearch) via
GET /api/search?q=&source=&offset=&limit= (authed, limit ≤20,
results id/title/uploader/duration/url); suno search returns 501
(needs signed-in session, verified dec 9 2026) — suno is
url-paste only; bandcamp is not in the pipeline at all (no
source, no ledger prefix) — adding it is pond-side work (yt-dlp
supports it, but source/ledger/tagging/delegate paths don't),
not a tcpbot flag. so v1 providers: youtube, soundcloud.
`.search.suno` replies paste-url guidance; `.search.bandcamp`
replies not-supported-yet, neither silently falls back.

| command | does |
|---|---|
| `:music.pond.search <query>` | youtube search (default provider — oz dec 17 2026 00:03 cst exact: ".search without a provider defaults to youtube" [prov: a]) |
| `:music.pond.search.youtube <query>` | same, explicit |
| `:music.pond.search.soundcloud <query>` | soundcloud search |
| `:music.pond.search.<other> <query>` | unknown provider: error naming supported set, no fallback guess |
| `:music.pond.add <url>` | enqueue by url; url is authority on source (youtube/soundcloud/suno detected pond-side, same as web paste) |
| `:music.pond.add <n>` | enqueue result n from caller's last search (see below) |
| `:music.pond.add <query>` | search youtube, one clear winner enqueues, else numbered list + add-by-number; never guess (same rule as :music.play) |
| `:music.add <string>` | search youtube (default provider), enqueue **first result** — oz dec 17 2026 00:03 cst exact: ":music.add with a string will search and add the first result it finds for the string" [prov: a]. deliberately guesses, unlike pond.add query: reply names exactly what was added (uploader - title, duration, job id) so wrong-match is visible and cancellable via :music.pond.cancel <id> |
| `:music.add <url>` | direct enqueue, url authority on source [prov: c, presumed parallel to pond.add url] |

:music.add is the fast path at :music level (not .pond) —
string in, first hit queued, no numbered-list round trip.
dedupe outcomes still reply distinctly (in library / queued /
tombstoned, no enqueue); first result tombstoned does not fall
through to second result silently — reply says so, caller can
search + add-by-number instead. no results → error, nothing
queued. acl: gated like everything else, see below.

search reply, irc-safe: header line (provider, query, count),
then ≤8 numbered lines `n. uploader - title (m:ss) [in library|queued]`
truncated ~180 chars, no urls in list (noise + length; url
echoed once on add), control chars stripped, one privmsg per
line paced like :music replies. footer: `add with
:music.pond.add <n> (expires 5m)`. more results: repeat search
with `page 2` suffix mapping to api offset — v1.1, not v1.

add-by-number state: per authname (not nick, not channel),
last search only, {provider, query, results[id,url,title],
expires_at}, 5 minute expiry, replaced by next search, consumed
on successful add (re-adding same n needs re-search — dedupe
would catch it anyway, but consumed is clearer). expired/absent
→ error naming the fix (search again), never enqueues a guess.
state lives tcpbot-side in memory; hot reload drops it, error
path covers that.

dedupe, checked before enqueue and shown in search results:
pond ledger keyed (source, origin_id) already knows library +
tombstones; queue checked for same key. outcomes reply
distinctly: already in library (name track, no enqueue),
already queued (position if known), tombstoned/deleted (no
enqueue below acl 100; acl 100+ add overrides tombstone —
matches playlist-resubmit skip semantics, override is explicit
single-add only). search results annotate [in library]/[queued]
so the choice is informed before add. pond-side: enqueue api
must return these as distinct statuses, not generic error —
gap 6 below.

acl: everything acl-gated — oz dec 17 2026 00:03 cst tapped
"everything acl-gated" over acl0 request-a-song [prov: a,
resolves open decision 5]. search acl 10+, pond.add and
:music.add acl 50+ with rest of mutations, management
50+/100+ as tabled, tombstone override 100+. no acl0 path, no
per-nick queue cap needed; requester attribution (gap 3) stays
nice-to-have audit, not load-bearing.

rate limits: search 4/min/nick (yt-dlp subprocess pond-side,
40s timeout, youtube 429 wall is real — search shares egress
with downloads, breaker state in status), add 5/min/nick
(existing enqueue limit), add-by-number counts as add. search
in channel replies in channel; dm search replies dm. no search
result caching across nicks v1 (stale-number confusion);
identical query cache 60s pond-side is v1.1 if 429s bite.

pond-side gaps, amendment adds:
6. enqueue distinct dedupe statuses (in-library / queued /
   tombstoned) + queue position; search annotation needs
   library/queue lookup by (source, origin_id) batch.
7. requester attribution (gap 3) audit-only now that add is
   acl-gated, not load-bearing.
8. bandcamp source end-to-end if oz wants `.search.bandcamp`
   real: source enum, ledger prefix, delegate eligibility,
   tagging. separate spec, not v1.

no build until oz go. slices when greenlit: pond api gaps ->
tcpbot plugin read-only -> mutations -> destructive + confirm.
tests red-first, hot-reload deploy, dm/#hardchats-test proof,
never #tcpdirect unprompted.

## v1 implemented (oz build go dec 17 2026 00:12 cst)

`plugins/MusicPond.rb` + `test_music_pond.rb` (stubbed http, no live
pond in tests). gates: acl 10 status/list/failed/delegates/search,
acl 50 pond.add/:music.add/retry/cancel, acl 100 tombstone override
on add; delete/drain (acl 100) and pause/resume/bump/clear-done
(acl 50) matchers reply not-yet. authname-keyed add-by-number state,
5m expiry, consumed on successful add; retry/cancel `<n>` from the
caller's last failed/list numbering. rate limits per nick: search
4/min, add 5/min, retry/cancel 10/min, list/status/failed/delegates
6/min. every mutation audit-logged (authname, acl, command, job,
result; never token). replies sanitized/truncated, multi-line paced.

api contract used: `GET /api/status`, `GET /api/queue`,
`GET /api/delegates`, `GET /api/search?q=&source=&limit=8` (results
annotated `state` in_library|queued|tombstoned when pond provides
it), `POST /api/enqueue {url, origin:"irc:<authname>",
override_tombstone}` returning distinct
queued|in_library|already_queued|tombstoned + id/position,
`POST /api/retry {id}`, `POST /api/cancel {id}`. parsing is
defensive and payloads also carry legacy shapes
(`playlist_url` / `{source,id,explicit}`, `job_id`) so the plugin
works before and after the pond-side slice lands. bearer
`POND_MACHINE_TOKEN` from env/.env, `POND_API_BASE` env, default
`http://127.0.0.1:8471` (pond co-located with tcpbot on ec2);
unset token = not-configured reply, `:music` unaffected.

deploy: hot-reload only (HOT_RELOAD_AND_OPERATIONS.md §6), dm proof,
never #tcpdirect unprompted, no junk enqueues for proof.

# :yt — youtube search interface in tcpbot

provenance: oz, dec 18 2026 13:52 cst, exact: "tcpbot :yt youtube
search interface, channel videos notion. build." [prov: a for the
command existing, youtube search, and channel videos; everything
below is tacitus design unless tagged].

## what it is [prov: c]

read-only youtube lookup from irc, backed by the retention pond
http api (same service/env as :music.pond, docs/music-pond.md):
`POND_MACHINE_TOKEN` bearer + `POND_API_BASE` (default
`http://127.0.0.1:8471`, pond co-located with tcpbot on ec2).
unset token = honest not-configured reply. token never
logged/echoed. no mutations, so no audit lines; nothing here
enqueues/downloads — that stays :music.pond.add / :music.add.

## commands [prov: c shape, a notion]

all acl 10 (read tier, consistent with music search), nickserv-
identified via the PluginBase acl wrapper.

| command | does |
|---|---|
| `:yt <query>` | youtube search, numbered results |
| `:yt <n>` | link line (title — channel · url) for result n from your last list |
| `:yt.link <n>` | alias for `:yt <n>` |
| `:yt.channel <@handle\|UC-id\|url\|name>` | that channel's videos, numbered |
| `:yt` / `:yt.channel` / `:yt.link` | usage |

`:help yt`, `:help yt channel`, `:help yt link` list these.

## behavior [prov: c]

- search: pond `GET /api/search?q=<query>&source=youtube&limit=15`.
  result line: `1. Title — Channel (3:07, 1.2M views) [in library]`
  — duration (h:mm:ss past an hour), compact view count
  (999 / 1.2K / 1.2M / 3.4B), and pond state annotation
  (in library / queued / tombstoned / other) only when present.
- channel: pond `GET /api/yt/channel?channel=<arg>&limit=15`,
  contract `{channel:{name,id,url},results:[{id,title,uploader,
  duration,view_count,url,state}]}`. header names the channel
  (+ its url when pond provides one); videos numbered the same way.
- long lists: first 8 results inline; if there are more, the full
  numbered list goes to dpaste (Util::PasteMaker, ix.io fallback)
  and the reply says so with the link. paste failure is said
  plainly; numbering still covers every result.
- last list remembered per authname for 5 minutes; a channel
  listing replaces a search list and vice versa, so `:yt <n>`
  always means "n from the last list i showed you". expired or
  none = honest error, never a guess. link lookup is local-only
  (no pond call) and does not consume the list.
- rate limit: search bucket, 4/min/nick (shared naming with
  :music.pond search), covering both search and channel lookups.
- errors: pond error text passes through sanitized; 429 is called
  out as pond rate-limited (e.g. youtube wall) with pond's message;
  unreachable pond says so. empty search/channel results say so
  and do not replace your last list.
- replies lowercase (titles/channel names keep their own casing),
  control chars stripped, lines paced like :music.pond. state
  survives hot-reload (STATE constant + ||= pattern).

## files

`plugins/YouTube.rb` + `test_yt.rb` (stubbed http/paste, no live
pond): search format/views/dpaste threshold, number link + alias,
expiry, channel list + number after, usage, rate limit, pond
error/429 passthrough, acl/help registration.
run: `bundle exec ruby test_yt.rb`.

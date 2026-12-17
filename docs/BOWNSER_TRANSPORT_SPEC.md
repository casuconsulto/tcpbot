# tcpbot-on-bownser (f35)

provenance (audit dec 16 2026): a=oz exact words+date, b=tacitus framing oz approved whole, c=tacitus inference unratified, d=unknown. untagged=descriptive/code fact, not an oz rule.

oz, dec 16 2026 21:16 cst: bouncer as source of truth for
messages, tcpbot concerned with bot work only; tcpbot should
never go offline; deploys use hot reload, not restart. [prov: a core, oz dec 16 2026 21:16 cst, wording paraphrase; "never go offline" unqualified here vs memory "never go offline for feature additions" — widened scope: c]

canonical spec: bownser `go/SPEC.md` f35. this file is the
tcpbot-side summary.

## shape [prov: c — tacitus design; no oz approval of this shape found]

- tcpbot = third bownser user (key `tcpbot`, nick `[0]`), own
  credentials/kill switch/flood caps/sent-ledger/archive.
  not a subscriber to oz/tacitus feed (that would send as oz).
- inbound: bownser pubsub ws, `?last_seq` resume, persisted
  watermark, event-id dedupe, gap resync via `/recent`,
  own-echo suppression.
- outbound: `POST /send`, client_id dedupe, pacing queue under
  60/min + 700ms line pacing; art bursts chunk through queue.
- stale policy: replayed commands older than cutoff (default
  120s) logged, not executed.
- `TCPBOT_TRANSPORT=direct|shadow|bownser`, default direct
  until cutover; shadow logs would-dispatch, never sends;
  rollback = flag to direct.
- plugin hot reload preserved in both transports; presence
  held by bownser holder across tcpbot restarts/reloads.

## slices [prov: c]

1. transport interface + normalized events
2. bownser ws client + shadow mode
3. tcpbot user provisioning + live shadow compare
4. outbound send + pacing
5. cutover dm/#hardchats-test, then #tcpdirect
6. cinch retirement decision after soak

## deploy rule

hot reload (watcher/sighup/`:plug.reload`), restart only for
gemfile/gems, entrypoint, env/systemd, wedged process — reason
named. see HOT_RELOAD_AND_OPERATIONS.md. [prov: a core hot-reload-not-restart; c exception list]

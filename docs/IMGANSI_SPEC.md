# art.img (imgansi) — image to ansi/ascii art for tcpbot

provenance (audit dec 16 2026): a=oz exact words+date, b=tacitus framing oz approved whole, c=tacitus inference unratified, d=unknown. untagged=descriptive/code fact, not an oz rule.

oz, dec 16 2026 21:04 cst: revive the old planned image-to-ansi thing.
21:05 refinement: ascii characters too, not just half-blocks — whatever
characters are normally usable in irc. ascii art aesthetic; ansi blocks
for large flat-color sections. [prov: a — oz exact request 21:04 cst + refinement 21:05 cst; wording here is paraphrase, not quote]

## old thing search

no prior implementation exists in repo/history: `rmagick` + `ascii-image`
gems sit in the Gemfile unused, no img2ansi code, no `.ascii` command
(`:art` serves the 56k art db). the gems are the fossil of the plan.
this is a fresh design reviving the intent.

## command surface

- `:art.img <url> [width] [hybrid|ascii|blocks] [dither|nodither] [truecolor]`
  (oz, dec 16 2026 21:09-21:11 cst: ":art.img"; ":art is the namespace for ansi art") [prov: a]
- aliases `:imgansi <url> ...` and `:ansi.img <url> ...` (original names,
  kept so nobody's muscle memory breaks) [prov: c]
- namespace audit (dec 16 2026): every art-db command already lives under
  `:art.*` (play/random/list/search/query/listen/done/cancel/status/user/
  mine/info/throttle, plus unlisted aliases rand/capture/abort/author);
  imgansi/ansi.img were the only outliers. no `.ascii` command exists in
  tcpbot (sad.ascii is another bot), so nothing else to alias.
- anyone may run it; cooldown 30s per nick, one render at a time bot-wide [prov: c]
- width default 56, no clamp, honored exactly (oz dec 16 2026 22:01 cst "remove width clamp too" [prov: a]); positive integer only. height cap remains: default 36, clamp 1..50 (vertical center-crop past that, never distort) [prov: c for default/height cap; a for width honored/no clamp]
- errors are one short line: `art.img: <reason>`

## fetch safety (ssrf) [prov: c]

- http/https only; host resolved before connect, every resolved address
  must be public unicast (loopback/private/link-local/reserved/multicast
  rejected, ipv4 + ipv6)
- redirects: max 3, each hop revalidated the same way
- 8mb body cap (streamed, abort past cap), 10s total timeout
- content-type must be image/* when present; magic-byte sniff regardless
  (png/jpeg/gif/webp/bmp) — non-image bodies rejected before decode
- residual: dns rebinding between resolve and connect is not fully closed
  (would need connect-to-validated-ip + sni pinning); accepted, noted [prov: c — accepted by tacitus, no oz sign-off found]

## rendering [prov: c for palette/defaults/ramp/dither defaults; a only for ascii+blocks aesthetic above]

grid: image resized to `width x 2*rows` samples (rmagick, first frame for
animated, auto-orient, alpha composited on black). each output cell covers
a vertical pair (top, bottom); half-block geometry cancels the ~1:2 char
cell aspect, so no extra aspect correction.

color: nearest mirc 16-color palette by weighted rgb distance — hardchats
and classic clients render 0-15; codes past 15 mean "default" in hardchats,
so 99-palette output would lose color there. `truecolor` flag emits
`\x04RRGGBB` fg/bg for clients that support it (experimental, off default).

per-cell choice, hybrid (default):
- flat (top≈bottom and low neighbor gradient): `█` full block, fg = avg —
  large flat-color sections read as solid ansi color
- sharp horizontal edge (top/bottom far apart, low sideways gradient):
  `▀` fg=top bg=bottom — edge preserved exactly
- detail/gradient: ascii glyph from luminance ramp ` .:-=+*#%@`
  (brighter = denser), fg = avg color, bg = darker of the pair

modes: `blocks` = always `▀`; `ascii` = always glyph ramp (fg color,
no bg). dithering: floyd-steinberg on luminance before glyph selection,
default on in ascii mode, off in hybrid/blocks; `dither`/`nodither` override.

run-length encoding: color codes emitted only on change, no zero-padding,
fg-only code when bg unchanged.

width means width (fix dec 16 2026 21:44 cst, oz "so the issue was
width 100"; oz dec 16 2026 21:55 cst "remove the cap"; malcom "does it just ignore the arguments") [prov: a for oz quotes]: the original
440-byte line cap downsampled the grid by halving until lines fit, so
width 100 rendered 25 cells (measured in #tcpdirect archive, 36 lines x
25 cells, max 226 bytes). that cap assumed the classic 512-byte irc
limit, but ircd.chat delivers long lines — sad's pyylmeaux width-100
renders measured 100 cells at 667-919 bytes/line in the same archive.
downsample removed; width clamp also removed dec 16 2026 22:01 cst (oz "remove width clamp too" [prov: a]) — no width limit remains; height clamp 1..50, cooldown, one-render-at-a-time, and fetch caps remain [prov: c]. cinch
Target#send splits at 512, so the plugin sends raw PRIVMSG via
bot.irc with the same group pacing.

output paced via existing `send_throttled_lines`; no pastebin. burst will
collapse to one art block in hardchats (desired); raw clients see colors. [prov: c — "desired" is tacitus's call, no oz quote found]
hardchats art-block expand renders mirc codes (its palette is 0-15, which
is why 16-color is the default).

## limits / rss

one render at a time, decoded image freed after render, no threads outlive
the command (async helper thread ends with the send). tcpbot cap 192/288m
on ec2; watch rss across first uses.

## tests

`test_imgansi.rb`: flat grid -> blocks dominate; detailed/gradient grid ->
glyphs dominate; mode flags; dither on/off; palette mapping golden;
rle + byte cap; ssrf classification (private/loopback/metadata/link-local
rejected, public allowed); url/content sniff; rmagick decode integration
when gem present (solid + gradient png generated in-test).

## parity vs sad's !img2irc [prov: d for the former "oz, dec 16 2026 21:18 cst" attribution — no exact quote/time found; memory only: oz asked dec 16 to recreate sad's !img2irc line with :art.img. table/divergences below: c]

evidence: archive search img2irc in #tcpdirect — sad's bot (pyylmeaux,
python img2irc package) invoked as e.g.
`!img2irc <url> width 100 render irc render-mode dither blocks
dither,balanced contrast 40 gamma 40 +sharpen saturation 10
grayscale-tolerance 0`. upstream img2irc options checked against that.

| sad / img2irc | :art.img |
|---|---|
| width N (100 used) | width N / bare N, no clamp (oz dec 16 22:01 cst "remove width clamp too" [prov: a]) |
| height/rows | height N, clamp 1..50, default 36 |
| render irc (99 colours) | render irc -> irc99 palette; default stays mirc16 (hardchats renders >15 as default — deliberate divergence) [prov: c] |
| render ansi (256) | render ansi -> irc99 codes (256 ansi escapes not irc-safe) |
| render ansi24 | render ansi24 / truecolor |
| render-mode dither | render-mode dither = blocks + balanced color dither |
| blocks [types] | blocks (types accepted, full/half used) |
| braille | braille mode |
| dither,balanced | dither,balanced / dither=balanced (floyd-steinberg on palette error); plain dither = luminance fs |
| contrast/gamma/saturation/brightness/hue N | same keys, percent-ish, 0 = no change |
| +sharpen / sharpen | same |
| grayscale / nograyscale | same |
| grayscale-tolerance N | same (near-gray snaps to gray palette; nograyscale excludes grays unless already near-gray) |
| normalize | same |
| colorspace hsl/hsv/hsluv/lch | accepted; adjustments operate in hsv |
| ascii glyphs | ours extra: hybrid/ascii modes (img2irc is blocks/braille) |
| — | ours extra: ssrf-guarded fetch, cooldown, byte-cap downsample [prov: c; stale — byte-cap downsample removed by width fix above] |

adjustment scales are img2irc/photon-rs exact as of dec 16 2026 fix
(checked against waveplate/img2irc source + photon-rs): brightness/
saturation = hsl lighten/darken/saturate/desaturate by |v|/100;
contrast = photon factor 259(c+255)/(255(259-c)); gamma = exponent
1/(1-gamma/255) (gamma 40 darkens midtones slightly — our original
inverted exponent brightened and blew highlights white at contrast 40
gamma 40: near-white pixels 9.4% -> 2.7% on the mNhta.jpg test image);
hue = hsl rotate; pipeline order brightness -> saturation -> contrast
-> hue -> gamma -> normalize -> sharpen -> grayscale.

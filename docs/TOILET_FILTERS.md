# toilet filters + palettes

the banner engine (`classes/Toilet.rb`) has a filter registry and a
palette registry. filters are named row transforms; palettes are named
irc color sequences. every palette is also a filter. making up new ones
is the entire point.

## using them in channel

```
:toilet -f "ANSI Shadow" -F neon 5ive
:toilet --sunset:line --border 5 5 5 5 5
:toilet -F glitch:6 -F vapor 5ive
:toilet.filters          # list everything
:toilet.fonts slant      # search fonts
```

filter specs chain with colons, upstream TOIlet style, and `=` attaches
an argument: `-F crop:neon`, `-F neon=line:border`, `-F glitch=3:border`.
the older tcpbot form `name:arg` (`glitch:3`, `neon:line`) still works —
a colon segment that names no known filter is read as the previous
filter's argument, so `glitch:3:border` and `glitch=3:border` mean the
same thing. `-F <spec>` and `--<spec>` both work, and you can stack as
many as you like.

filters run in stage order no matter what order you ask in:
**transform → decorate → colorize**. colorize runs last on purpose —
flipping or slicing rows that already contain irc color codes would
mangle the codes themselves. within a stage, request order is kept.
stacking palettes is allowed; the last one wins (codes are stripped
before recoloring, never nested).

unknown filter names are an error with the known list attached, not a
silent plain render. typos deserve feedback.

## built-in filters

| filter | stage | what it does |
|---|---|---|
| `crop` | transform | strip empty top/bottom rows |
| `flip` | transform | horizontal mirror |
| `flop` | transform | vertical mirror |
| `glitch[:1-6]` | transform | slice each row sideways by a random offset + block noise. `glitch:1` is a tracking error, `glitch:6` is unhinged |
| `halftone[:rtl]` | transform | replace glyphs with a `░▒▓█` shade ramp across the banner. made for block fonts |
| `border` | decorate | box the banner in `┌─┐│└─┘` |

## built-in palettes

`rainbow`, `metal`, `neon`, `sunset`, `ice`, `toxic`, `candy`, `ember`,
`vapor`, `phosphor`, `ultraviolet`, `blood`.

plus one palette per casuconsulto.click site theme, accents mapped to
the nearest IRC colors: `hub`, `playa`, `bbs`, `terminal` (solarized
dark), `classic`, `gameboy`, `c64`, `vhs`, `paper`, `midnight`,
`synthwave`, `studio`, `helm` — and `phosphor` above is the site
phosphor theme. try `:toilet -F synthwave:diag 5ive`.

palette arguments pick the coloring mode:

| mode | look |
|---|---|
| `column` (default) | rotate every 2 columns — the classic rainbow/metal look |
| `wide` | rotate every 6 columns |
| `line` | one color per row, cycling down |
| `diag` | column rotation offset by row, color runs diagonally |

## making up your own

at runtime, from any plugin or console:

```ruby
# a palette is just irc color codes (0-15). the name becomes a filter.
Util::Toilet.register_palette("ozwave", %w[13 11 06 15])
# now :toilet -F ozwave:diag 5ive works

# a filter is a block: rows in, rows out. arg is the part after ":",
# ctx is {format:, rng:, toilet:}. blocks may take fewer arguments.
Util::Toilet.register_filter("shout", stage: :transform) do |rows|
  rows.map(&:upcase)
end

Util::Toilet.register_filter("echo", stage: :decorate) do |rows, arg|
  n = (arg || "2").to_i
  rows + rows.last(n).map { |r| r.gsub(/\S/, "·") }
end
```

stages are `:transform`, `:decorate`, `:colorize`. names are lowercase
`[a-z0-9_-]`, and a name can't be both a palette and a filter.
registration is in-memory: a hot reload of `classes/Toilet.rb` resets
the registries to the built-ins, so anything that must survive belongs
in the `PALETTES`/`FILTERS` tables in that file (one line each).

## tests

`ruby test_toilet_filters.rb` — pure ruby, no cinch needed. covers the
registry contents, palette modes, stage ordering, glitch determinism
(seeded rng), halftone silhouette, and runtime registration.

## the 5ive collection

`etc/5ive/*.5ive` are static ansi banners riffing on 5 (`5ive`,
`5 5 5 5 5`, or just `5`), posted at random by `SocialEyes` when
someone says `5` in channel. conventions: visible width ≤ 51, irc
color codes (`\x03NN` … `\x0f`), crlf, one trailing blank line.
only `*.5ive` files are picked, so notes can live in that directory
safely — but this doc is the note, so they don't have to.

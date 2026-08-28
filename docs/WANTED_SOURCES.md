# wanted: two servers, two data sources

**Status:** all phases done. Both servers have a working source, the panel
says which one is live, and nothing in it claims to do something it cannot on
the server in use. Nothing here has been confirmed in game yet - the Paraiso
side is verified against captured textdraw bytes, not against a live session.

Revision 2: the server-facing machinery lives in the shared runtime
(`lib/akacross/`), not in the wanted mod. See "Where the line is drawn".

## The problem

`wanted` has exactly one way of learning who is wanted, and it is welded to
Horizon:

* a timer sends `sampSendChat("/wanted")` every `Wanted.Timer` seconds
  (`sendRefresh()`, wanted.lua:1430), behind a seven-guard chain
* the reply arrives as chat and is parsed by 5 of the 13 handlers in the
  `handlers` table (wanted.lua:1141) - header, row, "no suspects", footer, plus
  the APB traffic that keeps the list warm between refreshes

Paraiso has no such command. The wanted data is a **server textdraw** that is
simply on screen. Nothing is sent, nothing arrives in chat, and every one of
those five patterns matches nothing - so on PRP the mod today draws an empty
list forever and spends a chat line every 8 seconds asking a question the
server does not answer.

Everything *downstream* of acquisition is already server-agnostic: the entry
list, the expiry sweep, `formatWantedString`, the overlay, the settings window.

## Where the line is drawn

Three things are needed and only one of them is about wanted lists:

| | belongs to | why |
|---|---|---|
| Which server am I on, and which profile is live | **runtime** | every mod asks this; two already answer it separately |
| Reading a textdraw out of the SA-MP pool | **runtime** | four existing call sites, none of them wanted |
| What a wanted row looks like on server X | **the mod** | describes a wanted list, not a server |

The duplication is already real. `autobind.lua:2120` hand-rolls
`servername:find("Paraiso")` to pick an rp profile; `lib/autobind/chat.lua:1662`
hand-rolls a second, longer version of the same match to pick its handler
tables; `wanted.lua:544` calls `rpM.setup{}` with no profile at all and so is
permanently on hrp. Three answers to one question.

## Runtime work

### R1. `akacross.rp` learns to detect the server - DONE

Profiles become self-identifying, so detection is data:

```lua
rp.profiles.hrp = {id = 'hrp', name = 'Horizon Roleplay', match = 'Horizon', ...}
rp.profiles.prp = {id = 'prp', name = 'Paraiso Roleplay',  match = 'Paraiso', ...}
```

New API, mirroring the `onIdentity` listener already there:

```lua
rp.detect(serverName)   -- pure: name -> profile. Testable without a game.
rp.attach()             -- reads sampGetCurrentServerName() once gamestate is 3
rp.profileId()          -- 'hrp' | 'prp'
rp.onProfile(fn)        -- fires on change, and immediately if already known
```

`rp.setup{profile = ...}` stays: an explicit profile still wins, which is what
the tests use and what a user override needs.

This alone fixes a live bug. On PRP, `akacross.rp` runs the hrp profile, whose
welcome pattern (`Welcome to Horizon Roleplay, ...`) never matches - so `/stats`
is never asked for, `me.lawyer` never becomes true, and `wanted.lawyer[0]`
gates the overlay shut. Every mod on the runtime has that bug today; one fix
clears all of them.

Bumped `rp._VERSION` to 0.2.0. Nothing pins `akacross/*` yet (only autobind
pins, and only its own modules), but the version is what a future pin reads.

**As shipped**, the API is `detect` / `attach` / `setProfile` / `onProfile` /
`profileId` / `detected`. Two things came out of building it that the plan did
not anticipate:

* `rp.reset()` did not clear the profile. Every existing test happened to pass
  one through `setup{}` afterwards, so the leak was invisible until a test that
  did not was added in the middle of the file. Reset now restores the default.
* `detected()` had to be separate from `profile()`. "Running the hrp profile
  because it is the fallback" and "running it because this is Horizon" are
  different states, and only the second should stop the retry loop.

Callers wired up: `wanted.lua` retries `attach()` from its main loop at 1 Hz
until it lands (guarded on the API existing, so an older runtime copy still
loads); `autobind.lua:2120` now calls `rp.detect(servername)` with its old
inline `find("Paraiso")` as the fallback. `lib/autobind/chat.lua` now selects
its handler table by `rp.profileId()` too (rp 0.2.1 added a Lawless profile,
which was the only thing keeping it separate). Detection-only for Lawless: it
carries the mute pattern it effectively had before, since it ran Horizon's, but
not the welcome or org-line formats - inheriting those risked the worse failure
of matching and producing a wrong identity.

### R2. `akacross.textdraw` - the pool reader - DONE

Generic. Knows nothing about wanted lists.

```lua
td.strip(s)                    -- drop ~r~ ~w~ ~n~ ... colour codes
td.lines(s)                    -- split on ~n~, stripped
td.get(id) / td.exists(id)
td.find(predicate, opts)       -- bounded sweep, id cache, returns matches
td.watch{match =, onChange =, hz = 2}   -- onShowTextDraw hook + reconcile sweep
```

`watch` is the interesting one, because neither mechanism is complete alone:
`onShowTextDraw` is free but only sees textdraws created while it is listening,
and a pool sweep sees everything but cannot run per frame. Hook as primary,
sweep as reconcile, one API over both.

Existing call sites that should move onto it, none of them wanted:

* `admintools.lua:2658` - scans 0..3000 every call to find the turf-owner draw
* `reports.lua:1491` - matches a textdraw by position to hide it
* `lib/wanted/state.lua:104` - probes for the object-loading textdraw

**As shipped**, `MAX_ID` is 2303 (2048 server + 256 player slots) rather than
admintools' 3000, which spends ~700 native calls per pass on slots that cannot
exist. `lib/wanted/state.lua` is moved over: it matched `~r~Objects
loading...` with the server's colour token baked into the pattern, so a
cosmetic change server-side would have silently stopped the loading guard from
firing - symptom, a /wanted sent mid-load and nothing else. It matches the
stripped words now. The other two call sites are working code in scripts this
change did not otherwise touch, and are left for whoever edits them next.

One bug worth recording, because it is not obvious and it fails quietly:
`{exists = nil, getString = nil, ...}` is an EMPTY table in Lua, so the first
version's `pairs(natives)` loop assigned nothing in either `rebind()` or
`setup()`, and every read returned "the slot is empty" - indistinguishable
from a server that drew no textdraws. The key list is explicit now.

### R3. `akacross.source` - the acquisition contract - DONE

Also generic: "keep a dataset in sync with a server, by chat listing or by
textdraw". Registry plus a fixed interface.

```lua
source.id / source.label
source.sends            -- does this put anything in chat?
source.start(ctx) / stop() / tick(now)
source.feedMessage(color, text)   -- nil | false | {clr, text}
source.feedTextDraw(id, data)     -- nil | {id, data}
```

`sends` is the flag the rest of a mod reads instead of assuming. The mute
check, the AFK/focus guards, the `wanted.refresh` claim and the whole Refresh
section of the settings panel exist to protect a chat line; a textdraw source
spends none, and all of that switches off from one predicate.

reports is the second customer already: its `/reports` request -> listing ->
diff-and-retire cycle is the same shape as HRP's `/wanted`, down to the
generation counter.

**As shipped**, a registry instance per mod (`source.new{label}`), with
`register` / `selectFor` / `current` / `requested` / `sends` / `describe` /
`onSelect`, forwarding via `feedMessage` / `feedTextDraw` / `tick` and an open
`call(name, ...)` for anything one kind of source has and another does not -
`armRefresh` is meaningless to a textdraw source, and a caller should not have
to know which is live to ask.

Every forward is wrapped: a source is fed from `sampev` handlers, and an error
there takes down the chat pipeline for *every* mod in the Lua state, not just
this one. That is worth a pcall on a per-chat-line path.

The interface is deliberately the one `wanted/source/hrp.lua` already had after
phase 1. Writing it before there was an implementation would have been
guesswork.

**The selection rule that matters:** no source for the detected server means
**inert**, never a fallback to whatever is registered. Running the Horizon
source on Paraiso would send a command that server has no answer for, every
eight seconds, and earn a mute for it. So on Paraiso today wanted sends nothing
and draws the same empty list it already drew - and says so once in the log
rather than every tick.

## Mod work

`lib/wanted/source/hrp.lua` and `prp.lua` - the patterns and the parse, keyed
by `rp.profileId()`. These stay in the mod because they describe a wanted list,
not a server. They are data plus one function, so if a second LEO mod ever
wants them, promoting them to the runtime is a file move rather than a rewrite.

**Flag this if you disagree** - it is the one judgement call here, and the
alternative (a `profile.wanted = {...}` block inside `akacross.rp`) is a small
change to make now and an awkward one to make later.

### Phase 1 - hrp.lua - DONE

333 lines. The 13 handlers and the guard chain moved verbatim out of the entry,
which dropped 130 lines. Interface: `id` / `label` / `sends` / `command`, plus
`setup`, `feedMessage`, `tick`, `armRefresh`, `reset`; dependencies injected
(`owns`, `muted`, `afk`, `spectating`, `focused`, `loadingObjects`,
`gamestate`, `send`, `log`), each defaulting to the inert answer so a source
that was never set up cannot fire chat lines with half its guards missing. That
injection is what let the guard chain get 35 real tests, one per guard flipped
alone.

Two things it turned up: the entry called `table.unpack`, which exists in game
only because MoonLoader builds LuaJIT with `LUAJIT_ENABLE_LUA52COMPAT` and is
nil on stock LuaJIT 2.1; and `check.sh` globbed `lib/wanted/*.lua`, which does
not reach a subdirectory, so the new file would have been outside both the
syntax check and the global audit.

## Phase 0 - capture the PRP textdraw - DONE

**Corrected 2026-08-20.** Paraiso does have a command, and it is the same word.
It does not answer with a listing - it TOGGLES a textdraw display: type it once
and the display appears, type it again and it goes away.

That is a third shape, not the second one this document assumed:

| | Horizon | Paraiso |
|---|---|---|
| the command | request | toggle |
| the reply | a chat listing, once per send | a display that stays up |
| refreshing | send again every N seconds | ??? - see Q4 below |
| sending twice | two listings | the display turns off |

**The timer must never run on Paraiso.** An 8-second `/wanted` there does not
refresh anything; it flips the display on and off every 8 seconds. This is
exactly why the registry refuses to fall back to the Horizon source on an
unrecognised server (R3) - that failure mode is now a concrete one.

### The capture tool

`wtddump.lua`, in the moonloader folder. A capture tool, not a feature - delete
it once `source/prp.lua` exists.

    /wtddump [label]   snapshot the pool, diffed against the previous snapshot
    /wtddump watch     log every appearance / change / removal, live, at 2 Hz
    /wtddump stop      stop watching
    /wtddump rpc       toggle logging of incoming ShowTextDraw RPCs

Everything lands in `logs/wtddump/wtddump-<date>.log`.

The toggle is what makes this easy: it gives a clean A/B. Snapshot with the
display off, snapshot with it on, and the diff IS the feature - no guessing by
content, and it shows immediately whether the display is one textdraw or one
per row.

### The procedure

Somewhere quiet, as a character who can use the command, ideally while at least
two people are wanted:

    1.  /wtddump rpc          turn RPC logging on and leave it on
    2.  /wtddump off          snapshot with the display OFF
    3.  <the command>         turn the display on
    4.  /wtddump on           snapshot with it ON     <- the diff is the answer
    5.  /wtddump watch        and leave it running a few minutes, ideally while
                              somebody becomes wanted or gets arrested
    6.  /wtddump stop
    7.  <the command>         turn the display off
    8.  /wtddump off-again    confirms which ids the toggle removes

Then send me the log. Also worth noting by hand: whether the server printed
anything in chat at steps 3 and 7.

### What the log answers, and the one thing it might not

* **Q1 the exact string, one textdraw or many.** The step-4 diff.
* **Q2 position and styling.** Logged per slot.
* **Q3 every suspect, or only my own wanted level.** Visible in the text.
* **Q4 how it updates.** The `watch` section shows changes; the `rpc` lines
  show whether an RPC accompanied each one. A CHANGED with no RPC above it
  means the server used `sampTextdrawSetString`, and a source built on the
  hook alone would show the list frozen as it was when it appeared.
  `akacross.textdraw`'s reconcile sweep already covers this - Q4 decides
  whether that sweep is a safety net or the primary mechanism.
* **Q5 does it update at all?** THE question, and the one that decides the
  design. If the display is a snapshot taken at toggle time rather than a live
  view, then refreshing means toggling off and on again - the timer comes back,
  but as a pair of sends with a visible flicker, and the source has to rate
  limit it far more conservatively than Horizon's. Step 5 answers this only if
  somebody's wanted status actually changes while the watch is running.

### What the log cannot tell me

Three things I need from you in words:

* **the command word**, exactly.
* **whether the server confirms the toggle in chat** - a line like "wanted list
  shown/hidden". If it does, the source syncs its on/off state from that, which
  is reliable. If it does not, the source has to track its own sends and will
  drift the moment you type the command by hand - fixable by watching
  `onSendCommand` (reports.lua does this for the same reason), but worth
  knowing up front.
* **whether the display survives death, respawn and reconnect.** If it does
  not, the source has to re-enable it, and needs an event to hang that on.

### First capture, 2026-08-20 - what it settled

`logs/wtddump/wtddump-2026-08-20.log`, five snapshots. The A/B worked: toggling
the display on added exactly **four** textdraws.

| id | pos | what it is |
|---|---|---|
| 95 | 590.0, 140.0 | a 2x91 box, text `"_"` - the panel's left rule |
| 96 | 591.0, 142.0 | `"August 20, 2026"` - the date |
| 97 | 590.0, 152.0 | `"~r~~h~Wanted List"` - the title |
| **2120** | 544.5, 165.8 | **the data**, box 635.5x91, letter (0.10, 0.70) |

Only 2120 matters. Two states were captured:

    empty       "No wanted players"
    one suspect "~w~~h~- Wayne Cash - ~y~ ] ]"

**It is ONE textdraw holding the whole list**, not one per row - which is the
shape `akacross.textdraw`'s `watch` was built for.

**It updates live, in place.** 2120 went from the empty string to the populated
one eight minutes after the display was toggled on, with no re-toggle. So the
toggle is a switch, not a request: the source sends the command once and then
only reads. Q5 is answered and the timer does not come back.

**The row format:** `- <Name> - ` then a colour token then N `]` glyphs. The
name is a real RP name **with a space**, not Horizon's `Under_Score` form, so
the id lookup needs the same `name:gsub(" ", "_")` the HRP handlers already do.
There is **no player id and no charge count in the textdraw** - the stars are
the number, which maps straight onto `entry.charges` and the existing formatter.

`]` is almost certainly the wanted star: GTA's HUD font draws it as one. The
first version of this tool did not capture the font style, so the log cannot
confirm it - fixed, and the next capture will say.

**Ids are recycled.** 2124-2126 were HUD sprites in the first snapshot and
parts of a spectate panel in the last. A parser must never trust a cached id
without re-checking its content, which is what `Watcher:tick` already does
before trusting the id it holds.

Incidental cross-check: `id=2052 "Owner: Law Enforcement"` at (86.0, 424.5) is
the turf textdraw `admintools.lua:2658` hunts for by `posX == 86`.

### Second capture, 2026-08-20 - the format is settled

`/wtddump watch` + `/wtddump rpc` for two hours, 16k RPC lines, 649 watch
events, and a suspect charged live. Everything phase 3 needs is in it.

**Identity of the list textdraw.** The id MOVED between sessions - 2120 on the
first capture, 2123 on the second - while everything else stayed identical:

    pos    (544.5, 165.8)
    box    enabled, 635.5 x 91.0
    letter (0.10, 0.70)
    style  2, align 1, proportional 0

So the source matches on **position and shape, never on id**. The three chrome
textdraws that come with it (95 `"_"`, 96 the date, 97 `"~r~~h~Wanted List"`)
kept their ids - they are global textdraws; only the data one is per-player.

**The grammar.**

    empty:  "No wanted players"
    rows:   "~w~~h~- <Name> - ~y~ ]"      joined by "~n~"

Confirmed with two suspects:

    "~w~~h~- Red Escobar - ~y~ ]~n~~w~~h~- Cross Maddox - ~y~ ] ] ]"

`~n~` is the separator. Stripped, a row reads `- Red Escobar -  ] ] ]`, so the
parse is: split on `~n~`, strip, take the name between the dashes, count the
`]`. Nothing else varies.

`]` is the wanted star, and the charge panel proves it rather than leaving it
to font lore: that panel carries a six-slot meter,
`"~y~ ] ] ]~w~~h~ ] ] ]"` - three yellow of six, and six is the wanted ceiling.

**Names carry spaces** (`Red Escobar`), not Horizon's `Under_Score` form, so an
id lookup needs `name:gsub(' ', '_')` - which `resolvePlayerId` already does.
**There is no player id and no charge count in the row.** The star count is the
only number.

**IT UPDATES BY SetString, WITH NO RPC AT ALL.** Zero `ShowTextDraw` RPCs for
the list textdraw across 17,670 log lines, while its content changed nine
times. `sampev.onShowTextDraw` would never fire for it once - not on update,
and not on creation either if the display was already up when the script
loaded.

That settles Q4 in the strongest possible direction: the reconcile sweep is not
a safety net for this source, it is the **only** mechanism. `Watcher:feed` will
never contribute; `Watcher:tick` carries the whole thing, and its 2 Hz default
is the update latency.

**Star count is not the charge count.** The charge panel read `Charges: 1` when
the list showed two stars, and `Charges: 2` at three. So the parsed number is a
WANTED LEVEL, and storing it in `entry.charges` renders the stars correctly but
would make the text form say "3 outstanding charges" for two. The prp source
should mark the entry so the formatter says wanted level instead.

### Also captured: the charges panel

Charging someone raises six more textdraws, and they are a real data source for
`lib/wanted/charges.lua` - the feature that has been inert since autobind:

    93/94   "Arrest" / "Clear Charges" buttons
    2124    "Charges: 2 I Fine: $4,000 I Jail: 12 minutes"   (an I, not a pipe)
    2125    the six-slot star meter
    2126    "~g~~h~+ ~w~~h~Attempted Murder - ~y~] ~n~"  per charge, ~n~-terminated

Out of scope for phase 3, worth having in writing.

### Still missing - and it is not blocking

**Toggle-OFF has never been captured**, in either session. Toggle-ON was seen
(four textdraws appear); nothing has shown what removal looks like. The watcher
handles the textdraw simply being gone, so phase 3 can proceed and this can be
confirmed whenever.

### Phase 3 - prp.lua - DONE

`lib/wanted/source/prp.lua`. Matches the panel on **position**, never id -
(544.5, 165.8) with a 1.5px tolerance, because the id moved between the two
captures while nothing else did. Parses with `td.lines` + one pattern, feeds
the shared list through the same `checkWantedList('update')` then
`updateWantedList` cycle the Horizon listing uses.

Three things in it that are not obvious:

* **The name is matched greedily up to the last " - ", and the tail is
  whatever follows.** `- (.-) -` alone takes "Jean" out of
  `- Jean-Luc Picard - ]`, because a hyphenated name contains a perfectly good
  dash. Restricting the tail to stars is worse still - see below.
* **The toggle gives up after three attempts.** If the panel is up but the
  matcher cannot see it - a server-side move - then every "open it" send
  actually CLOSES it, and a naive retry flips the user's display on and off
  forever. Three tries, then it stops and logs which file needs re-capturing.
* **`feedCommand` exists because the player shares the command.** Typing it by
  hand flips the panel, so the source marks itself closed rather than waiting
  to be told. `visible` is only ever set true by actually SEEING the panel,
  never by assuming a send worked.

`stop()` deliberately leaves the server's panel alone. It is the user's
display; closing it on unload would be this mod reaching into something it does
not own.

A `setChargeLabel` seam went into `wanted.wanted` so the text form says
"wanted level 3" rather than "3 outstanding charges" - the number means
different things on the two servers and the star form is identical either way.

**One bug this shook out of the runtime.** `akacross.textdraw` bound its
natives with `rawget(_G, name)`, which skips a metatable - and moondev fronts
each script's globals with exactly that, as could anything else wrapping _G.
Every read came back nil, which reads as "the pool is empty" and is
indistinguishable from a server that drew no textdraws. A plain index now.

### The sixth state, found 2026-08-20 after phase 3 shipped

At six the panel stops drawing stars and writes words:

    "~w~~h~- Cross Maddox - ~y~Most Wanted"

The first parser required the tail after the name to be nothing but `]` and
spaces, so this row matched nothing and the suspect was **dropped silently** -
specifically the most dangerous one on the board. A parser that fails closed on
its most important input is worse than one that fails loudly.

Fixed by splitting the row into name and tail, and reading the tail separately:
a run of `]` is a count, the words are `MAX_LEVEL`, and an unrecognised tail is
also treated as the top - a name is on this panel for a reason, every non-star
form seen so far is the ceiling rather than the floor, and understating a
suspect is the worse error for a LEO tool. Unknown tails are logged once, with
the exact text and the function to add them to.

Six needs no special case downstream: `formatWantedString` already paints a row
in `Wanted.MostWantedColor` at exactly that number.

**The lesson for the remaining grammar:** the two captures showed levels 1
through 5 and the parser was built as though that was the whole scale. It was
not. Anything else the panel can say - a jailed marker, a bounty, a flag for an
arrest in progress - would land the same way.

### Phase 4 - the panel follows the source - DONE

Three things, all of them about the UI no longer stating things that are false
on one of the two servers.

**A Source line on the List tab**, from `sources:describe()`, plus `(panel
open)` / `(panel not open yet)` when the live source exposes `visible()`.
Without it "my list is empty" has no answer anywhere in the UI - not whether
the server was recognised, not whether there is a source for it, not whether
that source has found anything yet.

**The Refresh and APB sections only exist on a server that is asked.** The
timer, the refresh tick and the two APB folds are all about chat this mod
sends or receives; Paraiso sends nothing and its list arrives in a textdraw.
Two dead controls and a setting that silently does nothing is worse than a
sentence explaining why they are absent. The panel reads `source.periodic`,
which defaults to true, so a source predating the field keeps the old panel.

**`(-1)` is gone from rows.** Horizon's listing carries a player id, so there
was always one to print. Paraiso's panel carries only a name, and anyone not
currently streamed has no id at all - `entry.id or -1` printed the sentinel as
though it were a real slot. No id now means no parentheses, and no ping either:
a ping of 0 for someone we cannot see is not a measurement, it is the absence
of one.

One bug caught in the rendering: the first cut skipped the APB section with an
early `return`, which made everything after it unreachable on Paraiso - and the
reset button lives after it. A control that is merely irrelevant should
disappear; one that still works must not. It is an `if` now.

### The design question the capture raises

Once the data is being read out of the textdraws, the server's own display and
this mod's overlay are two copies of the same list on screen. reports already
hides a server textdraw it replaces (`reports.lua:1491`, zeroing letter size),
so the machinery exists. Whether to do that here, or to draw nothing and just
leave the server's display alone on Paraiso, is a call to make once we can see
what the display actually looks like.

## Order of work

| | | depends on |
|---|---|---|
| ~~R1~~ | ~~`akacross.rp` detection + `onProfile`~~ **done** | - |
| ~~1~~ | ~~move the 13 handlers and `sendRefresh` into `wanted/source/hrp.lua`~~ **done** | R1 |
| ~~R3~~ | ~~`akacross.source` registry, extracted from what phase 1 just shaped~~ **done** | 1 |
| ~~R2~~ | ~~`akacross.textdraw`~~ **done** | - |
| ~~0~~ | ~~capture the PRP textdraw~~ **done** | in-game |
| ~~3~~ | ~~`wanted/source/prp.lua`~~ **done** | R2, R3, 0 |
| ~~4~~ | ~~UI: hide the Refresh section; a `Source: ...` line on the List tab~~ **done** | 3 |

Everything not blocked on the in-game capture is now done. What remains is
phase 0 (capture the textdraw), phase 3 (`wanted/source/prp.lua`, which is a
`td.watch` plus a parse function) and phase 4 (the panel reading
`sources:sends()` and `sources:describe()`).

Deriving R3's interface from phase 1 rather than writing it up front is
deliberate: one implementation is not enough to generalise from, and the
version that came out of moving real code will fit reports without a second
rewrite.

## Risks

* **Never hardcode a textdraw id.** Per-session. Match on position and content.
* **`onShowTextDraw` must observe, not modify.** Returning a table edits the
  textdraw; the PRP source returns nil unless it is deliberately hiding the
  server's own list, which is a separate opt-in setting.
* **`Wanted.Timer` persists but does nothing** on PRP. Leave the value alone -
  a user who switches back to HRP should find their setting intact.
* **Charges vs wanted level.** The formatter draws stars from `entry.charges`.
  A 0-6 wanted level maps straight across; anything else needs a mapping
  function in the profile, not a change to the formatter.
* **`rp.attach()` needs gamestate 3.** `sampGetCurrentServerName()` before the
  connection completes returns nothing, and a mod that detects once at load
  would sit on the default profile for the whole session.

## Testing

`rp.detect` is a pure function - server name in, profile out - so the runtime
half is covered by `lib/akacross/test/rp_test.lua` with no game. The sources
take injected natives, so `wanted_test.lua` can feed a captured textdraw string
and assert the resulting list the same way the existing 96 tests cover the
formatter and the sweep. moondev covers the HRP path end to end via
`mocksamp.server_message`.

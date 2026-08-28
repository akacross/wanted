--[[
    wanted.source.prp - acquiring the wanted list on Paraiso Roleplay.

    Paraiso uses the SAME COMMAND as Horizon, and it does something completely
    different with it: it TOGGLES a textdraw panel. Type it once and the panel
    appears, type it again and it goes away. There is no listing in chat and
    nothing to parse there.

    So this source sends exactly one thing, once - the toggle, to get the panel
    up - and then only reads. The eight-second timer that Horizon needs would
    here flip the display on and off eight seconds apart, forever.

    THE PANEL, as captured (docs/WANTED_SOURCES.md, wtddump 2026-08-20)

    Four textdraws appear. Three are chrome - a rule, the date, the title. The
    fourth holds the entire list, and its id is NOT stable: it was 2120 in one
    session and 2123 in the next, because it is a per-player textdraw and those
    slots are recycled. Everything else about it was identical across both, so
    that is what this matches on.

        pos    (544.5, 165.8)
        box    enabled, 635.5 x 91.0
        empty  "No wanted players"
        rows   "~w~~h~- <Name> - ~y~ ]"  joined by "~n~"

    IT UPDATES BY SetString AND SENDS NO RPC. Across 17,670 logged lines the
    panel's content changed nine times and `ShowTextDraw` fired for it exactly
    zero times. `onShowTextDraw` is therefore not a fast path here, it is
    nothing at all - the reconcile sweep in akacross.textdraw is the only
    mechanism that sees an update. The hook is still wired up because the
    CREATION of the panel does arrive as an RPC, and catching that is worth the
    one line.

    WHAT THE ROWS DO NOT CARRY: a player id, and a charge count. Names are real
    RP names with spaces, so the id has to be looked up by nickname, and the
    number is a WANTED LEVEL rather than a count of charges - the server's own
    charge panel read "Charges: 1" while the list showed two stars.
]]

local M = {
    _VERSION = '0.1.0',
    id       = 'prp',
    label    = 'Paraiso Roleplay (textdraw)',
    -- It does put a line on the wire - once, to open the panel. Nothing
    -- periodic, which is the distinction `sends` cannot express on its own, so
    -- the settings panel reads `periodic` as well.
    sends    = true,
    periodic = false,
    -- this server draws a panel of its own, so the settings tab offers the
    -- toggle for hiding it; a chat-listing source has nothing to hide
    hidesPanel = true,
    command  = '/wanted',
}

local td      = require('akacross.textdraw')
local wantedM = require('wanted.wanted')

--[[
    How the panel is recognised. Position, because it is the one thing that
    held across two sessions while the id moved - and SA-MP textdraw
    coordinates are in a fixed 640x480 space, so they do not shift with the
    player's resolution either.

    A tolerance rather than equality: these arrive as floats off the wire and
    an exact compare on 165.8 is asking for trouble.
]]
local PANEL = {x = 544.5, y = 165.8, tolerance = 1.5}
local EMPTY_TEXT = 'No wanted players'

--[[
    THE WHOLE PANEL, not just the row of data.

    The server draws it as four textdraws, and once this mod is rendering the
    same list as an overlay they are a duplicate sitting on the same screen.
    Hiding only the data row would leave the frame around an empty box, so all
    four go.

        data   the suspects. Blanked, never deleted - it is the data feed, and
               a zeroed letter size still reads back through GetString.
        rule   a 2x91 box used as a vertical line, text "_"
        date   "August 24, 2026"
        title  "~r~~h~Wanted List"

    MATCHED BY POSITION, because not one of these ids is stable. The data row
    was 2120, then 2123. The chrome was 95/96/97 in two captures and 103/104/105
    in a third - even the low ids move. The positions have been identical in
    every capture, and SA-MP textdraw coordinates live in a fixed 640x480 space,
    so they do not shift with the player's resolution either.
]]
local PANEL_PARTS = {
    {role = 'data',  x = 544.5, y = 165.8},
    {role = 'rule',  x = 590.0, y = 140.0},
    {role = 'date',  x = 591.0, y = 142.0},
    {role = 'title', x = 590.0, y = 152.0},
}

--[[
    THE TOP OF THE SCALE IS WORDS, NOT STARS.

    At six the panel stops drawing stars and writes the words instead:

        "~w~~h~- Cross Maddox - ~y~Most Wanted"

    The first version of this parser required the tail after the name to be
    nothing but `]` and spaces, so this row matched nothing and the suspect was
    DROPPED - silently, and specifically the most dangerous one on the board.
    A parser that fails closed on its most important input is worse than one
    that fails loudly.

    Six is also what the rest of the mod already calls most wanted:
    formatWantedString paints a row in Wanted.MostWantedColor at exactly this
    number, so the mapping needs no special case downstream.
]]
local MAX_LEVEL = 6
local MOST_WANTED = '^most%s+wanted$'

--- How often the pool is re-read. The panel changes every few seconds at
--- most, and this is the update latency.
local SWEEP_HZ = 2

--[[
    A wrong match here would be expensive: failing to see a panel that IS up
    makes this source send the toggle to "open" it, which closes it. So after
    this many failed attempts it stops trying and says so, rather than flipping
    the user's display on and off forever.
]]
local MAX_TOGGLE_ATTEMPTS = 3
local TOGGLE_RETRY = 15.0

local deps = {
    owns      = function() return false end,
    muted     = function() return false end,
    lawyer    = function() return false end,
    gamestate = function() return 0 end,
    send      = function() end,
    log       = print,
    clock     = os.clock,
}

function M.setup(opts)
    for key in pairs(deps) do
        if opts and opts[key] then deps[key] = opts[key] end
    end
    return M
end

-- ---------------------------------------------------------------------------
-- Parsing
-- ---------------------------------------------------------------------------
--[[
    level(tail) -> number, known

    What the bit after the name means. Two forms are known - a run of `]`
    stars, and the words at the top of the scale - and anything else is
    reported rather than guessed at.

    An unknown tail still yields MAX_LEVEL, not zero. A name on this panel is
    on it for a reason, and every non-star form seen so far is the TOP of the
    scale rather than the bottom; a LEO tool that quietly understates a
    suspect is worse than one that overstates. `known` is false so the caller
    can say so out loud.
]]
function M.level(tail)
    tail = (tail or ''):gsub('^%s+', ''):gsub('%s+$', '')
    local _, stars = tail:gsub('%]', '')
    if stars > 0 then return stars, true end
    if tail:lower():match(MOST_WANTED) then return MAX_LEVEL, true end
    if tail == '' then return 0, false end
    return MAX_LEVEL, false
end

--[[
    parse(raw) -> { {name =, level =, tail =, known =}, ... }

    Pure: a string in, a list out, no natives, no globals and no logging - so
    it can be tested against the exact bytes the server sent, which is the
    whole reason the capture was worth doing.

    The name is matched GREEDILY up to the last " - ", and the tail is then
    whatever follows. Two things that gets right that the obvious pattern does
    not: `- (.-) -` takes "Jean" out of "- Jean-Luc Picard - ]", because a
    hyphenated name contains a perfectly good dash; and a tail restricted to
    stars silently discards the "Most Wanted" row entirely.
]]
function M.parse(raw)
    local out = {}
    if type(raw) ~= 'string' or raw == '' then return out end

    for _, line in ipairs(td.lines(raw)) do
        line = line:gsub('^%s+', ''):gsub('%s+$', '')
        if line ~= '' and line ~= EMPTY_TEXT then
            local name, tail = line:match('^%-%s*(.+)%s+%-%s*(.*)$')
            if name and name ~= '' then
                local level, known = M.level(tail)
                out[#out + 1] = {name = name, level = level, tail = tail, known = known}
            end
        end
    end
    return out
end

--- True when this text is the panel's empty state rather than a list.
function M.isEmpty(raw)
    return type(raw) == 'string' and raw:find(EMPTY_TEXT, 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------
local watcher
local visible = false        -- is the panel up, as far as we can tell

--[[
    The hide sweep is rate limited separately from the watcher's, and more
    slowly: the panel's parts do not change once they exist, so this is only
    looking for a panel that appeared without an RPC we saw, or reacting to the
    user flipping a toggle.

    DECLARED HERE, above start() and tick(), not next to the code that uses it.
    Lua resolves a name the compiler has not seen yet as a GLOBAL, so
    `lastHideSweep = -math.huge` inside start() would have quietly written a
    global and left the real local untouched - no error, just a sweep that
    never re-armed.
]]
local HIDE_SWEEP = 1.0
local lastHideSweep = -math.huge
local attempts = 0
local lastToggle = -math.huge

--[[
    Apply a parsed panel to the shared list.

    Same two-step the Horizon listing uses, and it has to be in this order:
    checkWantedList('update') clears the `updated` flag on every live entry, so
    whatever the panel does NOT re-assert below is what has left the list and
    gets its removal reason worked out. Feeding the rows first would mark
    everything fresh and nothing would ever expire.
]]
--- Tails already complained about, so an unrecognised one is reported once
--- rather than twice a second for as long as that suspect is listed.
local reportedTails = {}

local function apply(raw)
    wantedM.checkWantedList('update', nil, nil)

    for _, row in ipairs(M.parse(raw)) do
        if not row.known and row.tail ~= '' and not reportedTails[row.tail] then
            reportedTails[row.tail] = true
            deps.log(('[WTD] unrecognised wanted level %q on the Paraiso panel - '
                .. 'treating it as most wanted. Add it to M.level in '
                .. 'lib/wanted/source/prp.lua.'):format(row.tail))
        end
        -- The panel gives a name and nothing else. Names here carry spaces
        -- ("Red Escobar"), and the SA-MP pool is keyed on the underscore form.
        -- nil, never -1, for anyone not currently streamed: -1 reaching
        -- sampGetPlayerColor is the HQ-dispatch crash class.
        local id = wantedM.resolvePlayerId((row.name:gsub(' ', '_')))
        wantedM.updateWantedList('command', 'set', row.name, id, row.level)
    end

    wanted.listReceived[0] = true
end

local function onPanelText(text)
    visible = true
    attempts = 0
    apply(text)
end

local function onPanelLost()
    visible = false
end

local function near(x, y, part)
    return x and y
       and math.abs(x - part.x) <= PANEL.tolerance
       and math.abs(y - part.y) <= PANEL.tolerance
end

--- The data row - what the watcher reads.
local function matches(_, _, x, y)
    return near(x, y, PANEL_PARTS[1])
end

--- Any of the four, for hiding. Returns the role, or nil.
local function panelRole(x, y)
    for _, part in ipairs(PANEL_PARTS) do
        if near(x, y, part) then return part.role end
    end
    return nil
end

--[[
    Hiding the server's copy.

    Two mechanisms, for the same reason reading needs two: the panel's CREATION
    arrives as an RPC, which is the clean moment to blank it - it is never
    drawn even once, so there is no flicker on the frame it appears - but a
    panel that was already up when this script loaded sends nothing at all, and
    only a sweep will find it.

    Gated on the overlay actually being on. Hiding the server's panel while
    drawing nothing of our own would leave the user with no list and no
    explanation, which is worse than a duplicate.
]]
local function wantHidden()
    return Wanted.HidePanel[0] and Wanted.Enabled[0] and true or false
end

local function isPanelPart(_, _, x, y) return panelRole(x, y) ~= nil end

local function syncHiding()
    if not wantHidden() then
        -- covers the user switching either toggle off, and stop()
        td.restoreAll()
        return
    end
    -- limit, so the sweep stops as soon as all four are accounted for instead
    -- of walking the rest of the pool every time
    for _, hit in ipairs(td.find(isPanelPart, {limit = #PANEL_PARTS})) do
        td.hide(hit.id)
    end
end

function M.start()
    watcher = td.watch{
        match    = matches,
        onChange = onPanelText,
        onLost   = onPanelLost,
        hz       = SWEEP_HZ,
        log      = deps.log,
    }
    visible, attempts, lastToggle = false, 0, -math.huge
    -- so a freshly started source sweeps immediately rather than sitting out
    -- the interval left over from whenever it last ran
    lastHideSweep = -math.huge
    -- The number on a row is a wanted level here, not a count of charges.
    if wantedM.setChargeLabel then wantedM.setChargeLabel('level') end
    return M
end

function M.stop()
    watcher = nil
    visible = false
    -- Give the server's panel back. Unloading this mod, or switching servers,
    -- must not leave a hole where the user's own display used to be.
    td.restoreAll()
    -- The server's panel is deliberately LEFT AS IT IS. It is the user's
    -- display and they toggled it (or we did, to read it); silently closing it
    -- on unload would be this mod reaching into something it does not own.
    if wantedM.setChargeLabel then wantedM.setChargeLabel('charges') end
    return M
end

-- ---------------------------------------------------------------------------
-- The toggle
-- ---------------------------------------------------------------------------
--[[
    Open the panel if it is not up. The guards are Horizon's minus everything
    about spending a chat line repeatedly, because this spends one and then
    stops.
]]
local function ensureVisible(now)
    if visible then return end
    if attempts >= MAX_TOGGLE_ATTEMPTS then return end
    if (now - lastToggle) < TOGGLE_RETRY then return end

    if not deps.owns('wanted.refresh') then return end
    if not Wanted.Enabled[0] then return end
    if deps.gamestate() ~= 3 then return end
    if not deps.lawyer() then return end
    if deps.muted() then return end

    lastToggle = now
    attempts = attempts + 1
    deps.send(M.command)

    if attempts >= MAX_TOGGLE_ATTEMPTS then
        deps.log(('[WTD] sent %s %d times and never saw the wanted panel. Not trying again - '
            .. 'if the panel IS on screen its position has moved and lib/wanted/source/prp.lua '
            .. 'needs re-capturing with wtddump.'):format(M.command, attempts))
    end
end

function M.tick(now)
    now = now or deps.clock()
    if watcher then watcher:tick(now) end
    ensureVisible(now)

    if (now - lastHideSweep) >= HIDE_SWEEP then
        lastHideSweep = now
        syncHiding()
    end
end

--[[
    The panel's CREATION arrives as an RPC even though its updates do not, so
    this is worth wiring - it is the one moment the hook beats the sweep.

    Returns nothing: a table returned from onShowTextDraw edits the textdraw,
    and this only observes.
]]
function M.feedTextDraw(id, data)
    if type(data) ~= 'table' then return end
    local pos = data.position
    if not pos then return end

    local role = panelRole(pos.x, pos.y)
    if not role then return end

    --[[
        MODIFIED, NOT SUPPRESSED - all four the same way.

        `return false` would drop the RPC so the client never creates the
        textdraw at all, and for the rule, date and title that would work:
        nothing reads them. Two reasons it is not what happens here.

        One, it cannot be done to the data row regardless. The panel's content
        arrives by SetString, which sends no RPC this hook can see - that is
        why the reconcile sweep exists. Suppress the creation and there is no
        pool entry for SetString to update and nothing for GetString to read,
        so the list would freeze on whatever the creation RPC happened to
        carry. The row has to EXIST; it just has to be invisible.

        Two, and this is what settles the other three: a suppressed textdraw
        cannot be given back. Turn the hide setting off while the panel is up
        and a blanked textdraw is restored on the next sweep, whereas a
        suppressed one simply is not there - the user would get the list back
        with no frame or title around it until they toggled the whole panel off
        and on again. Blanking keeps all four symmetric and restorable.

        `text` is untouched: it is still the data feed.
    ]]
    -- position forwarded: the watcher matches on it, and the RPC is the only
    -- place it is available before the pool entry exists
    if role == 'data' and watcher then watcher:feed(id, data.text, pos.x, pos.y) end

    if wantHidden() then
        -- blanked in the RPC, so it is never drawn even once - no flicker on
        -- the frame it appears
        return {id, td.blankRpc(data)}
    end
end

--[[
    The user typing the command themselves flips the panel too, and this state
    would otherwise drift: we would think it is up when they just closed it,
    and never re-open it.

    Only used to invalidate - `visible` is set true by actually SEEING the
    panel, never by assuming a send worked.
]]
function M.feedCommand(command)
    if type(command) ~= 'string' then return end
    local word = command:match('^(%S+)')
    if not word or word:lower() ~= M.command:lower() then return end
    visible = false
    attempts = 0
    if watcher then watcher:reset() end
end

--- A reconnect invalidates every textdraw id from the previous session.
function M.reset()
    visible, attempts, lastToggle = false, 0, -math.huge
    lastHideSweep = -math.huge
    -- ids from the previous session mean nothing now, so drop the bookkeeping
    -- rather than trying to restore slots that have been recycled
    td.restoreAll()
    if watcher then watcher:reset() end
    return M
end

--- For tests and for a settings panel: is the server's panel up?
function M.visible() return visible end

return M

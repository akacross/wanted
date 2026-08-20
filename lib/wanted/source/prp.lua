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

local function matches(_, _, x, y)
    if not x or not y then return false end
    return math.abs(x - PANEL.x) <= PANEL.tolerance
       and math.abs(y - PANEL.y) <= PANEL.tolerance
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
    -- The number on a row is a wanted level here, not a count of charges.
    if wantedM.setChargeLabel then wantedM.setChargeLabel('level') end
    return M
end

function M.stop()
    watcher = nil
    visible = false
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
end

--[[
    The panel's CREATION arrives as an RPC even though its updates do not, so
    this is worth wiring - it is the one moment the hook beats the sweep.

    Returns nothing: a table returned from onShowTextDraw edits the textdraw,
    and this only observes.
]]
function M.feedTextDraw(id, data)
    if not watcher or type(data) ~= 'table' then return end
    local pos = data.position
    if not pos or not matches(id, data.text, pos.x, pos.y) then return end
    watcher:feed(id, data.text)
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
    if watcher then watcher:reset() end
    return M
end

--- For tests and for a settings panel: is the server's panel up?
function M.visible() return visible end

return M

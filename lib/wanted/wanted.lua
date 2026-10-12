--[[
    wanted.wanted - the live wanted list: entries, expiry, formatting and the
    on-screen overlay.

    Moved out of autobind (lib/autobind/wanted.lua, SPLIT_RP.md phase B3). The
    list logic is carried across unchanged - it reads `Wanted` (config) and
    `wanted` (runtime) as globals at call time, and the new entry owns both in
    its own state, exactly as gearbox/speedo moved for driving.

    THE ONE STRUCTURAL CHANGE: the refresher is split from the sweep.

    autobind's createWantedCommand() did three things in one function - expire
    stale entries, drop the whole list after a long alt-tab, and decide whether
    to send /wanted - and the third read six entry globals plus two other
    features' state machines. Here:

        sweep()          expiry only. Pure list work, no globals beyond Wanted.
        staleAfterPause  the alt-tab drop, given a duration to judge.
        dueForRefresh()  the timer question, and only the timer question.

    The entry composes those with its guard chain (wanted.state + akacross.rp),
    which is where the facts they need actually live now. Same behaviour, but
    each piece is answerable on its own - and testable without a game.

    Player-id safety is preserved verbatim, because it is a crash fix rather
    than a style choice: entry.id is nil (never -1) for unstreamed suspects and
    every native call goes through isValidPlayerId first. See autobind's
    docs/CRASH_ANALYSIS.md - feeding -1 to sampGetPlayerColor is the HQ-dispatch
    crash class.
]]

local M = { _VERSION = '0.2.0' }  -- 0.2.0: the sample list (demoEntries, overlayLines(true))

local imgui = require('akacross.mimgui')
local uiM   = require('wanted.ui')

-- imgui_funcs is a plain table of drawing helpers (TextColoredRGB parses the
-- {RRGGBB} colour tags the server and this list both use).
local imgui_funcs = require('akacross.imgui_funcs')
local playerM = require('akacross.player')

--[[
    Player-id guards come from akacross.player rather than autobind.utils:
    utils is autobind-owned and pulls in its config paths and log files. The
    shared player module is the chokepoint every native call here goes through.

    The `id >= 0` test MUST run before sampIsPlayerConnected: the native indexes
    the SA-MP player pool without bounds-checking, so a negative id is an
    out-of-bounds read, not a false return.
]]
local isValidPlayerId = playerM.isValidId
local safeGetPlayerColor = playerM.color
local resolvePlayerId = playerM.resolveId

M.isValidPlayerId   = isValidPlayerId
M.safeGetPlayerColor = safeGetPlayerColor
M.resolvePlayerId   = resolvePlayerId

-- Capitalise the first letter. autobind gets this from akacross.functions'
-- string metatable patch; spelling it out keeps this module honest about what
-- it needs when that install_globals call is not made.
local function upperFirst(s)
    return (s:gsub('^%l', string.upper))
end

-- ------------------------------------------------------------------ expiry
local function getEntryRemovalTitle(entry)
    for _, name in ipairs(wanted.wantedTypes) do
        if entry[name] then return upperFirst(name) end
    end
    return 'Unknown'
end

local function getEntryExpiryTime(entry)
    for name, expiry in pairs(Wanted.Expiry) do
        if entry[name] then return expiry[0] end
    end
    return 10.0
end

M.getEntryRemovalTitle = getEntryRemovalTitle
M.getEntryExpiryTime   = getEntryExpiryTime

-- --------------------------------------------------------------- formatting
--[[
    formatWantedString(entry, usePing, useStars) -> string with {RRGGBB} tags

    Two shapes, keyed on whether the suspect still has charges:
      charges > 0   "Name (id): ***"    - live, star or text charge count
      charges == 0  "Name (id) - Cleared (7s)" - on its way out, counting down
]]
--[[
    What the number on a row MEANS, which is not the same on every server.

    Horizon reports outstanding CHARGES. Paraiso's panel reported a WANTED LEVEL
    - its own charge display read "Charges: 1" while the list showed two stars
    - so the text form has to say something different or it states a wrong
    number as fact. The star form is identical either way.

    Module-level rather than per-entry because a client is on one server at a
    time; the active source sets it in start().
]]
local chargeLabel = 'charges'

function M.setChargeLabel(kind)
    chargeLabel = (kind == 'level') and 'level' or 'charges'
    return M
end

local function formatWantedString(entry, usePing, useStars)
    if entry.charges > 0 then
        --[[
            NO ID, NO PARENTHESES - and no (-1) either.

            Horizon's listing carries the player id, so there was always one to
            print. Paraiso's panel carried only a name, and anyone not
            currently streamed had no id at all. `entry.id or -1` printed the
            sentinel as though it were a real slot, which reads as a bug in the
            server rather than as "this person is not nearby".

            The ping goes with it: a ping of 0 for someone we cannot see is not
            a measurement, it is the absence of one.
        ]]
        local hasId = entry.demo or isValidPlayerId(entry.id)
        local idInfo = entry.id and (' (%d)'):format(entry.id) or ''

        local pingInfo = ''
        if usePing and hasId then
            local ping = entry.demo and entry.ping or sampGetPlayerPing(entry.id)
            pingInfo = (' (Ping: %d):'):format(ping)
        end

        local chargeColor = entry.charges == 6 and Wanted.MostWantedColor or clr_LIGHTGREY
        -- Stars need BOTH the codepoint table and the merged glyph file; with
        -- either missing, every star would render as ImGui's '?' fallback, so
        -- fall back to the text count instead of drawing punctuation.
        local chargeInfo
        if useStars and uiM.available then
            chargeInfo = string.rep(uiM.icon('STAR'), entry.charges)
        elseif chargeLabel == 'level' then
            chargeInfo = ('wanted level %d.'):format(entry.charges)
        else
            chargeInfo = ('%d outstanding %s.')
                :format(entry.charges, entry.charges == 1 and 'charge' or 'charges')
        end

        return ('%s%s:%s {%06x}%s'):format(
            entry.name, idInfo, pingInfo, chargeColor, chargeInfo)
    end

    local currentTime = entry.demo and 0 or os.clock()
    local timeRemaining = entry.timestamp + getEntryExpiryTime(entry) - currentTime + 1
    -- same rule on the way out: an id we never had is not worth a sentinel
    local entryId = (entry.id and not entry.disconnected) and (' (%d)'):format(entry.id) or ''
    return ('%s%s - %s (%ds)'):format(
        entry.name, entryId, getEntryRemovalTitle(entry), timeRemaining)
end

-- ------------------------------------------------------------------ entries
local function createWantedEntry(name, id, charges, currentTime)
    return {
        name = name,
        id = id,
        charges = charges or 0,
        timestamp = currentTime or os.clock(),
        active = true,
        lawyerd = false,
        disconnected = false,
        processed = false,
        cleared = false,
        markedDeactivated = false,
        updated = true,
        demo = false
    }
end

local function updateEntry(entry, updates)
    for k, v in pairs(updates) do entry[k] = v end
    return entry
end

local function resetEntry(entry, currentTime)
    return updateEntry(entry, {
        active = false,
        lawyerd = false,
        disconnected = false,
        processed = false,
        cleared = false,
        charges = 0,
        timestamp = currentTime or os.clock(),
        markedDeactivated = true,
        updated = false,
        demo = false
    })
end

local function clearWantedList()
    if Wanted.List and #Wanted.List > 0 then
        Wanted.List = {}
    end
end

--[[
    updateWantedList(updateId, updateType, playerName, playerId, playerCharges)

    updateType is how the charge count moves:
      "add"  one more charge, capped at 6 (the server's own maximum)
      "set"  an absolute count, from a /wanted listing or a return-to-town line

    updateId is the calling handler's label. It is carried for debugging only -
    autobind never read it either - and kept so the handler tables stay
    diffable against autobind's.
]]
local function updateWantedList(updateId, updateType, playerName, playerId, playerCharges)
    local currentTime = os.clock()

    for _, entry in ipairs(Wanted.List) do
        if entry.name == playerName then
            entry.id = playerId

            if updateType == 'add' and entry.charges < 6 then
                entry.charges = entry.charges + 1
            elseif updateType == 'set' and entry.charges ~= playerCharges then
                entry.charges = playerCharges
            end

            updateEntry(entry, {
                timestamp = currentTime,
                active = true,
                lawyerd = false,
                disconnected = false,
                processed = false,
                cleared = false,
                markedDeactivated = false,
                updated = true,
                demo = false
            })
            return
        end
    end

    table.insert(Wanted.List, createWantedEntry(playerName, playerId, playerCharges, currentTime))
    -- Highest id first: the newest connections sit at the top of the overlay.
    table.sort(Wanted.List, function(a, b) return (a.id or -1) > (b.id or -1) end)
end

--[[
    checkWantedList(updateType, playerName, playerId)

    "cleared"/"processed"  one suspect left the list for a known reason.
    "update"               a fresh /wanted listing just finished printing, so
                           anything NOT re-listed has quietly dropped off, and
                           the reason has to be inferred:

                             orange player colour -> processed (in custody)
                             id no longer valid   -> disconnected
                             neither              -> lawyerd (charges dropped)

    The inference only ever runs on entries the listing did not touch, which is
    why `updated` is cleared at the end of each pass rather than at the start.
]]
local function checkWantedList(updateType, playerName, playerId)
    local currentTime = os.clock()

    for _, entry in ipairs(Wanted.List) do
        if updateType == 'cleared' or updateType == 'processed' then
            if entry.name == playerName then
                resetEntry(entry, currentTime)
                entry.processed = (updateType == 'processed')
                entry.cleared = (updateType == 'cleared')
                break
            end
        elseif updateType == 'update' then
            if not entry.updated then
                if entry.active and not entry.markedDeactivated then
                    entry = resetEntry(entry, currentTime)

                    -- safeGetPlayerColor returns a default for a nil/invalid
                    -- id, so it never matches clr_ORANGE - unstreamed suspects
                    -- simply are not flagged processed here.
                    if safeGetPlayerColor(entry.id) == clr_ORANGE then
                        entry.processed = true
                    end
                    if not isValidPlayerId(entry.id) then
                        entry.disconnected = true
                    end
                    entry.lawyerd = not (entry.processed or entry.cleared or entry.disconnected)
                elseif entry.active and entry.markedDeactivated then
                    entry.active = false
                end
            end
            if entry.active then entry.updated = false end
        end
    end
end

-- --------------------------------------------------------------------- sweep
--[[
    sweep() - drop expired entries and repair impossible timestamps.

    The two timestamp repairs look odd and are both real. os.clock() is process
    time, and an entry can end up holding a stamp that is far in the future
    (<= -20 relative) or far in the past (>= expiry + 15) after a long stall or
    a mid-session reload. Left alone, the first never expires and the second
    expires instantly on the next frame, so both are re-stamped to now.

    Iterates backwards: table.remove inside a forward loop skips the element
    after each removal.
]]
local function sweep()
    local currentTime = os.clock()

    for i = #Wanted.List, 1, -1 do
        local entry = Wanted.List[i]
        if entry then
            if not entry.updated and not entry.active and entry.markedDeactivated then
                local age = currentTime - entry.timestamp
                if age >= getEntryExpiryTime(entry) then
                    table.remove(Wanted.List, i)
                elseif age <= -20 then
                    entry.timestamp = currentTime
                end
            end

            if entry and (currentTime - entry.timestamp) >= (getEntryExpiryTime(entry) + 15) then
                entry.timestamp = currentTime
            end
        end
    end
end

-- ----------------------------------------------------------------- refresh
--- True once Wanted.Timer seconds have passed since the last /wanted went out.
--- The entry adds every other guard; this answers the timer alone.
local function dueForRefresh()
    return Wanted.Enabled[0] and (Wanted.Timer[0] <= os.clock() - wanted.lastUpdate[0])
end

local function markRefreshed()
    wanted.lastUpdate[0] = os.clock()
end

--- Re-arm the refresher so the next send is due in about a SECOND rather than
--- after another full period - used after the list is dropped for staleness.
--- The 1s is autobind's and is kept: the drop fires the instant the window
--- regains focus, and chat is not reliably sendable on that same frame.
local function armRefresh()
    wanted.lastUpdate[0] = os.clock() - Wanted.Timer[0] + 1
end

-- ------------------------------------------------------------------ overlay
--[[
    renderOverlay(textLines) - the draw callback for the Wanted window.

    The window is auto-sized: the entry measures these same lines to set the
    window size, then this draws them centred inside it. Both halves must agree
    on the line list, which is why it is passed in rather than rebuilt here.
]]
--[[
    The overlay's AFK/spectating text depends on wanted.state, but this module
    must not require it directly: state.lua pulls in game.keys and the SA-MP
    natives, which would make every list-logic test need a game. The entry
    injects the two predicates instead.

    Declared above renderOverlay because it reads them; they are locals, so a
    missing bindState() call is a nil-call here rather than a silent global.
]]
local afkFn         = function() return false end
local spectatingFn  = function() return false end

function M.bindState(isAfk, isSpectating)
    afkFn, spectatingFn = isAfk or afkFn, isSpectating or spectatingFn
end

--[[
    blockHeight(lineCount, lineHeight, textHeight) -> the height N lines
    actually occupy.

    N-1 GAPS, NOT N. Every line is `textHeight` tall and every gap between two
    of them is `lineHeight - textHeight`; the last line has no gap under it.
    The old formula was `lineCount * lineHeight`, which counts a trailing gap
    that is never drawn, so the block measured one ItemSpacing.y taller than it
    is and centring pushed it that far up. Measured in moondev at 1.0x: 7px of
    padding above the text and 11px below, in a window whose padding is 8 on
    both sides.

    Pure arithmetic, exported, so the off-by-one is a unit test rather than
    something only a screenshot can catch.
]]
function M.blockHeight(lineCount, lineHeight, textHeight)
    if lineCount <= 0 then return 0 end
    return (lineCount - 1) * lineHeight + textHeight
end

--- Where to start drawing so a block of `lineCount` lines sits centred in a
--- window `windowHeight` tall. Negative when the text is taller than the
--- window, which is the honest answer - it overflows at both ends rather than
--- being pinned to the top.
function M.centreY(windowHeight, lineCount, lineHeight, textHeight)
    return (windowHeight - M.blockHeight(lineCount, lineHeight, textHeight)) / 2
end

--- `sample`: the lines are the sample list, drawn while the settings window
--- is open or the layout is edited. The AFK line never replaces it - the timer
--- runs on keys, and positioning the list with the mouse alone sets it off.
local function renderOverlay(textLines, windowSize, sample)
    if sample or (not afkFn() or not Wanted.ShowAFK[0]) or spectatingFn() then
        local lineHeight = imgui.GetTextLineHeightWithSpacing()
        local textHeight = imgui.GetTextLineHeight()
        local startY = M.centreY(windowSize.y, #textLines, lineHeight, textHeight)
        for i, text in ipairs(textLines) do
            local textSize = imgui_funcs.calcTextSize(text)
            imgui.SetCursorPosX((windowSize.x - textSize.x) / 2)
            -- no +1 nudge: that was compensating for the miscount above, and
            -- with the height right it is just one pixel of skew
            imgui.SetCursorPosY(startY + (i - 1) * lineHeight)
            imgui_funcs.TextColoredRGB(text)
        end
    else
        local afkText = ('{%06x}You are AFK.'):format(Wanted.AFKTextColor)
        local textSize = imgui_funcs.calcTextSize(afkText)
        imgui.SetCursorPosX((windowSize.x - textSize.x) / 2)
        -- /2, not the /2.2 this used to carry. That fudge was hiding the same
        -- miscount for the single-line case.
        imgui.SetCursorPosY((windowSize.y - textSize.y) / 2)
        imgui_funcs.TextColoredRGB(afkText)
    end

    -- The refresh tick: shown for the ~1s after a /wanted goes out, so the
    -- list visibly proves it is still being refreshed.
    -- The refresh tick is an icon; with no glyph behind it it would be a
    -- stray '?' in the corner of the list, so skip it entirely.
    if Wanted.ShowRefresh[0] and uiM.available then
        local timeRemaining = Wanted.Timer[0] - (os.clock() - wanted.lastUpdate[0])
        if timeRemaining >= (Wanted.Timer[0] - 1) and timeRemaining <= Wanted.Timer[0] + 1 then
            local icon = ('{%06x}%s'):format(Wanted.RefreshColor, uiM.icon('CHECK'))
            local iconSize = imgui_funcs.calcTextSize(icon)
            imgui.SetCursorPosX(windowSize.x - iconSize.x - (Wanted.BorderSize[0] * 0.25 - 2))
            imgui.SetCursorPosY((iconSize.y - Wanted.BorderSize[0]) / 2)
            if fontData and fontData.xsmall and fontData.xsmall.ptr then
                imgui.PushFont(fontData.xsmall.ptr)
                imgui_funcs.TextColoredRGB(icon)
                imgui.PopFont()
            else
                imgui_funcs.TextColoredRGB(icon)
            end
        end
    end
end

-- ------------------------------------------------------------ sample list
--[[
    The sample list: one entry per state the formatter can produce. The
    settings window's Preview tab draws it, and so does the overlay itself while
    the settings window is open or the layout is edited and there is no real
    list to place - nobody wanted, no listing yet, a character without /wanted -
    so the list can be put where it belongs before anyone is on it.

    `demo = true` is load-bearing: the formatter reads it to use entry.ping
    instead of calling sampGetPlayerPing on a fake id, and to treat the
    timestamp as 0 so the countdown does not run away.
]]
local demoEntries = {}
do
    local states = {
        {charges = 0, active = false, disconnected = true, ping = 55, id = 25},
        {charges = 0, active = false, processed = true,    ping = 56, id = 22},
        {charges = 0, active = false, cleared = true,      ping = 57, id = 39},
        {charges = 0, active = false, lawyerd = true,      ping = 58, id = 45},
        {charges = 6, active = true,                       ping = 59, id = 55},
        {charges = 4, active = true,                       ping = 60, id = 68},
    }
    for _, s in ipairs(states) do
        demoEntries[#demoEntries + 1] = {
            name = 'Player Name',
            id = s.id,
            charges = s.charges,
            timestamp = -1,
            active = s.active,
            lawyerd = s.lawyerd or false,
            disconnected = s.disconnected or false,
            processed = s.processed or false,
            cleared = s.cleared or false,
            updated = s.active,
            markedDeactivated = not s.active,
            demo = true,
            ping = s.ping
        }
    end
end

--- The lines the overlay should show for the current list, or for the sample
--- list when `sample` is true.
local function overlayLines(sample)
    local lines = {}
    if sample then
        for _, entry in ipairs(demoEntries) do
            lines[#lines + 1] = formatWantedString(entry, Wanted.Ping[0], Wanted.Stars[0])
        end
    elseif Wanted.List and #Wanted.List > 0 then
        for _, entry in ipairs(Wanted.List) do
            lines[#lines + 1] = formatWantedString(entry, Wanted.Ping[0], Wanted.Stars[0])
        end
    else
        lines[1] = 'No current wanted suspects.'
    end
    return lines
end

M.formatWantedString = formatWantedString
M.createWantedEntry  = createWantedEntry
M.clearWantedList    = clearWantedList
M.updateWantedList   = updateWantedList
M.checkWantedList    = checkWantedList
M.sweep              = sweep
M.dueForRefresh      = dueForRefresh
M.markRefreshed      = markRefreshed
M.armRefresh         = armRefresh
M.renderOverlay      = renderOverlay
M.overlayLines       = overlayLines
M.demoEntries        = demoEntries

return M

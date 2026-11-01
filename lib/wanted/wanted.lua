--[[
    wanted.wanted - the live wanted list: entries, expiry, formatting and the
    on-screen overlay. Reads `Wanted` (config) and `wanted` (runtime) as
    globals at call time; the entry owns both.

        sweep()          expiry only. Pure list work, no globals beyond Wanted.
        staleAfterPause  the alt-tab drop, given a duration to judge.
        dueForRefresh()  the timer question, and only the timer question.

    The entry composes these with its guard chain (wanted.state + akacross.rp).
    entry.id is nil (never -1) for an unstreamed suspect, and every native call
    goes through isValidPlayerId (docs/CRASH_ANALYSIS.md: -1 into
    sampGetPlayerColor is the HQ-dispatch crash).
]]

local M = { _VERSION = '0.2.1' }

local imgui = require('akacross.mimgui')
local uiM   = require('wanted.ui')

-- TextColoredRGB parses the {RRGGBB} tags the server and this list use.
local imgui_funcs = require('akacross.imgui_funcs')
local playerM = require('akacross.player')

-- Player-id guards from akacross.player, the chokepoint for every native call
-- here. `id >= 0` runs before sampIsPlayerConnected, which indexes the pool
-- unchecked.
local isValidPlayerId = playerM.isValidId
local safeGetPlayerColor = playerM.color
local resolvePlayerId = playerM.resolveId

M.isValidPlayerId   = isValidPlayerId
M.safeGetPlayerColor = safeGetPlayerColor
M.resolvePlayerId   = resolvePlayerId

-- Capitalise the first letter (local: no dependency on install_globals).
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

      charges > 0   "Name (id): ***"    - live, star or text charge count
      charges == 0  "Name (id) - Cleared (7s)" - on its way out, counting down

    chargeLabel says what the number means on this server (Horizon reports
    charges; a server may report a wanted level), set by the active source.
]]
local chargeLabel = 'charges'

function M.setChargeLabel(kind)
    chargeLabel = (kind == 'level') and 'level' or 'charges'
    return M
end

local function formatWantedString(entry, usePing, useStars)
    if entry.charges > 0 then
        -- No id, no parentheses, and no ping for someone not streamed: (-1) or a
        -- ping of 0 would read as real values.
        local hasId = entry.demo or isValidPlayerId(entry.id)
        local idInfo = entry.id and (' (%d)'):format(entry.id) or ''

        local pingInfo = ''
        if usePing and hasId then
            local ping = entry.demo and entry.ping or sampGetPlayerPing(entry.id)
            pingInfo = (' (Ping: %d):'):format(ping)
        end

        local chargeColor = entry.charges == 6 and Wanted.MostWantedColor or clr_LIGHTGREY
        -- Stars need the codepoint table and the merged glyphs; without either,
        -- the text count (not a row of '?').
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
      "add"  one more charge, capped at 6 (the server's own maximum)
      "set"  an absolute count, from a /wanted listing or a return-to-town line
    updateId is the calling handler's label, for debugging.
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

    Only entries the listing did not touch are inferred; `updated` clears at
    the end of each pass.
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

                    -- An unstreamed suspect (nil id) is never orange here.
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
-- sweep(): drop expired entries and re-stamp impossible timestamps (far in the
-- future, <= -20, or the past, >= expiry + 15, after a stall or a reload), which
-- would never expire or expire at once. Backwards, for table.remove.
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
--- True once Wanted.Timer seconds have passed since the last /wanted; the entry
--- adds every other guard.
local function dueForRefresh()
    return Wanted.Enabled[0] and (Wanted.Timer[0] <= os.clock() - wanted.lastUpdate[0])
end

local function markRefreshed()
    wanted.lastUpdate[0] = os.clock()
end

--- Re-arm the refresher for about a second from now (after a staleness drop:
--- chat is not reliably sendable on the frame focus returns).
local function armRefresh()
    wanted.lastUpdate[0] = os.clock() - Wanted.Timer[0] + 1
end

-- ------------------------------------------------------------------ overlay
-- renderOverlay(textLines): the Wanted window's draw callback; the entry
-- measures the same lines to size the window. The AFK/spectating predicates
-- are injected (wanted.state pulls in natives the list tests do without).
local afkFn         = function() return false end
local spectatingFn  = function() return false end

function M.bindState(isAfk, isSpectating)
    afkFn, spectatingFn = isAfk or afkFn, isSpectating or spectatingFn
end

-- blockHeight(lineCount, lineHeight, textHeight) -> the height N lines occupy:
-- N-1 gaps (the last line has none). Pure, unit-tested.
function M.blockHeight(lineCount, lineHeight, textHeight)
    if lineCount <= 0 then return 0 end
    return (lineCount - 1) * lineHeight + textHeight
end

--- Where to start so `lineCount` lines sit centred in `windowHeight`; negative
--- when the text is taller (it overflows at both ends).
function M.centreY(windowHeight, lineCount, lineHeight, textHeight)
    return (windowHeight - M.blockHeight(lineCount, lineHeight, textHeight)) / 2
end

--- `sample`: the sample list (settings open, layout edited). The AFK line never
--- replaces it (placing with the mouse alone trips the key timer).
local function renderOverlay(textLines, windowSize, sample)
    if sample or (not afkFn() or not Wanted.ShowAFK[0]) or spectatingFn() then
        local lineHeight = imgui.GetTextLineHeightWithSpacing()
        local textHeight = imgui.GetTextLineHeight()
        local startY = M.centreY(windowSize.y, #textLines, lineHeight, textHeight)
        for i, text in ipairs(textLines) do
            local textSize = imgui_funcs.calcTextSize(text)
            imgui.SetCursorPosX((windowSize.x - textSize.x) / 2)
            imgui.SetCursorPosY(startY + (i - 1) * lineHeight)
            imgui_funcs.TextColoredRGB(text)
        end
    else
        local afkText = ('{%06x}You are AFK.'):format(Wanted.AFKTextColor)
        local textSize = imgui_funcs.calcTextSize(afkText)
        imgui.SetCursorPosX((windowSize.x - textSize.x) / 2)
        imgui.SetCursorPosY((windowSize.y - textSize.y) / 2)
        imgui_funcs.TextColoredRGB(afkText)
    end

    -- The refresh tick, for ~1s after a /wanted goes out (proof it refreshes);
    -- skipped without the icon glyph.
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
-- The sample list: one entry per formatter state, for the Preview tab and the
-- overlay being placed with nothing real. `demo = true` makes the formatter use
-- entry.ping (no native on a fake id) and a zero timestamp.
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

--- The overlay's lines for the current list, or the sample list.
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

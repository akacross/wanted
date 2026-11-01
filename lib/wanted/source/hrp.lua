--[[
    wanted.source.hrp - the wanted list on Horizon Roleplay
    (docs/WANTED_SOURCES.md). Horizon answers a command, so this source

      SENDS  /wanted on a timer, behind the guard chain in tick() below
      READS  the reply out of the chat stream, plus the APB traffic that keeps
             the list warm between refreshes

    `M.sends` tells the rest of the mod that the mute check, the AFK and
    focus guards, the wanted.refresh claim and the Refresh settings apply.
    rp.feed() stays in the entry (shared facts, not wanted data). Everything
    is injected, so the guard chain is testable without a game.
]]

local M = {
    _VERSION = '0.1.3',
    id       = 'hrp',
    label    = 'Horizon Roleplay (/wanted)',
    -- this source puts a chat line on the wire; a textdraw source will not
    sends    = true,
    command  = '/wanted',
}

local wantedM = require('wanted.wanted')
local loginM = require('akacross.login')

-- table.unpack exists in game through LUAJIT_ENABLE_LUA52COMPAT; the host tests'
-- stock LuaJIT lacks it.
local unpack = table.unpack or unpack

local CLAIM = 'wanted.refresh'

-- The facts and effects this source cannot derive; the safe defaults own
-- nothing and send nothing.
local deps = {
    owns           = function() return false end,
    muted          = function() return false end,
    afk            = function() return false end,
    spectating     = function() return false end,
    focused        = function() return true end,
    loadingObjects = function() return false end,
    gamestate      = function() return 0 end,
    send           = function() end,
    log            = print,
    login          = loginM,
}

--[[
    setup(opts) - inject the above; anything omitted keeps its default.
        opts.owns(claim)      akacross.claims predicate
        opts.muted()          akacross.rp
        opts.afk/spectating/focused/loadingObjects()   wanted.state
        opts.gamestate()      sampGetGamestate
        opts.send(text)       sampSendChat
        opts.log(msg)         where a failing handler is reported
]]
function M.setup(opts)
    for key in pairs(deps) do
        if opts and opts[key] then deps[key] = opts[key] end
    end
    return M
end

-- ---------------------------------------------------------------------------
-- Chat handlers
-- ---------------------------------------------------------------------------
--[[
    The 13 handlers, first match wins, by pattern (not colour):

        return false  -> hide this line from chat
        return {clr, text} -> replace it
        return nil    -> leave it alone
]]
local factionChargeReporter, factionArrestReporter

local handlers = {
    {
        name = "Faction APB",
        pattern = "^HQ:%s*All%s*units%s*APB%s*-%s*Reporter:%s*%{%x+%}(.-)$",
        action = function(reporter)
            factionChargeReporter = reporter
            -- Suppressed only to merge it into the Suspect line; with the toggle
            -- off both lines print as sent.
            if factionChargeReporter and Wanted.HideChargeReporter[0] then
                return false
            end
        end
    },
    {
        name = "Faction APB (Suspect)",
        pattern = "^HQ:%s*Suspect:%s*%{%x+%}(.-)%{%x+%}%s*-%s*Crime:%s*%{%x+%}(.-)$",
        action = function(suspect, crime)
            -- nil (not -1) for an unstreamed subject: entry.id reaches
            -- sampGetPlayerColor (the HQ-dispatch crash).
            local suspectId = wantedM.resolvePlayerId(suspect:gsub(" ", "_"))
            wantedM.updateWantedList("charged", "add", suspect, suspectId, 1)

            if factionChargeReporter and Wanted.HideChargeReporter[0] then
                local reporter = factionChargeReporter
                local reporterId = wantedM.resolvePlayerId(reporter:gsub(" ", "_"))
                factionChargeReporter = nil
                return {
                    clr_TEAM_BLUE_COLOR,
                    ("HQ: %s (%d) has charged %s (%d) with {%06x}'%s'")
                        :format(reporter, reporterId or -1, suspect, suspectId or -1, clr_WHITE, crime)
                }
            end
        end
    },
    {
        name = "Faction APB (Return)",
        pattern = "^HQ:%s*(.-)%s*has%s*returned%s*to%s*town%s*and%s*still%s*has%s*(%d+)%s*outstanding%s*charge[s]?%.$",
        action = function(name, charges)
            local id = wantedM.resolvePlayerId(name:gsub(" ", "_"))
            wantedM.updateWantedList("returned", "set", name, id, tonumber(charges))
        end
    },
    {
        name = "Faction APB (Robbery)",
        pattern = "^HQ:%s*(.-)%s*has been reported for a robbery on a%s*(.-)%s*in%s*(.-)%.$",
        action = function(name)
            local id = wantedM.resolvePlayerId(name:gsub(" ", "_"))
            wantedM.updateWantedList("robbery", "add", name, id, 1)
        end
    },
    {
        name = "Completed Assignment",
        pattern = "^HQ:%s*All%s*units,%s*officer%s*(.-)%s*has completed their assignment%.$",
        action = function(name)
            factionArrestReporter = name
            if factionArrestReporter and Wanted.HideArrestReporter[0] then
                return false
            end
        end
    },
    {
        name = "Arrested",
        pattern = "^HQ:%s*(.-)%s*has been processed, was arrested%.$",
        action = function(suspect)
            local suspectId = wantedM.resolvePlayerId(suspect:gsub(" ", "_"))
            wantedM.checkWantedList("processed", suspect, nil)

            if factionArrestReporter and Wanted.HideArrestReporter[0] then
                local reporter = factionArrestReporter
                local reporterId = wantedM.resolvePlayerId(reporter:gsub(" ", "_"))
                factionArrestReporter = nil
                return {
                    clr_TEAM_BLUE_COLOR,
                    ("HQ: %s (%d) has arrested %s (%d).")
                        :format(reporter, reporterId or -1, suspect, suspectId or -1)
                }
            end
        end
    },
    {
        name = "Cleared Records",
        pattern = "^%*%s*LEO%s*(.+)%s*has%s*cleared%s*(.+)'s%s*records%s*and%s*outstanding%s*charges%.$",
        action = function(_name, suspect)
            wantedM.checkWantedList("cleared", suspect, nil)
        end
    },
    -- The four /wanted listing lines are suppressed only with the overlay on
    -- (off, the user wants the chat listing) and only while this script owns the
    -- refresh (else autobind's listing would be eaten with nothing drawn).
    {
        name = "Wanted List",
        pattern = "^__________WANTED LIST__________$",
        action = function()
            wanted.listReceived[0] = true
            deps.login.markDone('wanted')
            wantedM.checkWantedList("update", nil, nil)
            if not Wanted.Enabled[0] then return end
            return false
        end
    },
    {
        name = "No Current Suspects",
        pattern = "^No current wanted suspects%.$",
        action = function()
            deps.login.markDone('wanted')
            if not Wanted.Enabled[0] then return end
            return false
        end
    },
    {
        name = "Charged Players",
        pattern = "^(.+) %((%d+)%): %{%x+%}(%d+) outstanding charge[s]?%.$",
        action = function(name, id, charges)
            wantedM.updateWantedList("command", "set", name, tonumber(id), tonumber(charges))
            deps.login.markDone('wanted')
            if not Wanted.Enabled[0] then return end
            return false
        end
    },
    {
        name = "End of List",
        pattern = "^________________________________$",
        action = function()
            if not Wanted.Enabled[0] then return end
            return false
        end
    },
    {
        name = "Lawyer",
        pattern = "^* You are now a Lawyer, type /help to see your new commands%.$",
        action = function()
            wanted.lawyer[0] = true
            wantedM.clearWantedList()
        end
    },
    {
        name = "Not Lawyer",
        pattern = "^%s*You're not a Lawyer / Cop / FBI!$",
        action = function()
            wanted.lawyer[0] = false
            wantedM.clearWantedList()
        end
    },
}

--[[
    feedMessage(color, text) - from the entry's onServerMessage:

        false        -> hide this line from chat
        {clr, text}  -> replace it
        nil          -> leave it alone

    A throwing handler is reported and ENDS the scan: it may have mutated the
    list already.
]]
function M.feedMessage(color, text)
    for _, handler in ipairs(handlers) do
        local captures = {text:match(handler.pattern)}
        if #captures > 0 then
            local ok, result = pcall(handler.action, unpack(captures))
            if not ok then
                deps.log(("[WTD] handler %q failed: %s")
                    :format(handler.name, tostring(result)))
                return
            end
            if result ~= nil then return result end
        end
    end
end

-- ---------------------------------------------------------------------------
-- The refresher
-- ---------------------------------------------------------------------------
function M.tick()
    if not deps.owns(CLAIM) then return end
    if not Wanted.Enabled[0] then return end
    if deps.gamestate() ~= 3 then return end
    if not wanted.lawyer[0] then return end
    if deps.loadingObjects() then return end
    if deps.afk() and not deps.spectating() then return end
    if not deps.focused() and not deps.spectating() then return end
    if deps.muted() then return end

    -- lastUpdate starts at zero: no /wanted on the org line while the storage
    -- read starts. Only the first reply ends this gate.
    local firstReply = not deps.login.state().doneAt.wanted
    if firstReply and not deps.login.due('wanted') then return end
    if not wantedM.dueForRefresh() then return end

    if deps.send(M.command) == false then return end
    if firstReply then deps.login.markSent('wanted') end
    wantedM.markRefreshed()
end

--- Re-arm the refresher for about a second from now (after a stale list is
--- dropped).
function M.armRefresh()
    wantedM.armRefresh()
end

--- Test seam: forget a half-parsed APB reporter.
function M.reset()
    factionChargeReporter, factionArrestReporter = nil, nil
    return M
end

return M

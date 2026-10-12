--[[
    wanted.source.hrp - acquiring the wanted list on Horizon Roleplay.

    A SOURCE owns exactly one thing: how this client LEARNS who is wanted.
    Everything downstream - the entry list, the expiry sweep, the formatter,
    the overlay, the settings panel - is server-agnostic already and is not
    touched by which source is live. See docs/WANTED_SOURCES.md.

    Horizon answers a command. This source therefore:

      SENDS  /wanted on a timer, behind the guard chain in tick() below
      READS  the reply out of the chat stream, plus the APB traffic that keeps
             the list warm between refreshes

    Paraiso had no such command - the data was a textdraw - which is the whole
    reason this is a module and not the entry. `M.sends` is what the rest of
    the mod reads instead of assuming: the mute check, the AFK and focus
    guards, the wanted.refresh claim and the Refresh section of the settings
    panel all exist to protect a chat line, and a textdraw source spends none.

    WHAT MOVED HERE, AND WHAT DID NOT

    The 13 handlers and the guard chain moved verbatim from wanted.lua - same
    patterns, same order, same suppression semantics, same guards in the same
    sequence. This was a move, not a rewrite; the behaviour is meant to be
    bit-identical and the tests in lib/wanted/test/wanted_test.lua exist to say
    so.

    `rp.feed()` did NOT move. It observes every server line for facts shared
    across mods (mute, identity) and is not about wanted lists at all, so it
    stays in the entry's onServerMessage ahead of the call into here.

    DEPENDENCIES ARE INJECTED, and that is what makes the guard chain testable.
    Each guard names where its fact comes from - claims, a native, wanted.state,
    akacross.rp - and a test can supply all of them without a game.
]]

local M = {
    _VERSION = '0.1.2',  -- 0.1.2: comments only - Paraiso dropped
    id       = 'hrp',
    label    = 'Horizon Roleplay (/wanted)',
    -- this source puts a chat line on the wire; a textdraw source will not
    sends    = true,
    command  = '/wanted',
}

local wantedM = require('wanted.wanted')
local loginM = require('akacross.login')

--[[
    `table.unpack` is 5.2. It exists in game only because MoonLoader builds
    LuaJIT with LUAJIT_ENABLE_LUA52COMPAT - the entry used it bare and got away
    with it - but it is nil on a stock LuaJIT 2.1, which is what the host tests
    run on. Resolved once here, so the module does not depend on how the
    interpreter it happens to be loaded into was compiled.
]]
local unpack = table.unpack or unpack

local CLAIM = 'wanted.refresh'

--[[
    The facts and effects this source cannot derive for itself. Defaults are
    the safe ones: nothing is owned, nothing is muted, nothing sends - so a
    source that was never set up is inert rather than firing chat lines with
    half its guards missing.
]]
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
    setup(opts) - inject the above. Every key is optional; anything omitted
    keeps its safe default.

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
    The 13 handlers this feature owns, sliced out of autobind's 109-row
    messageHandlersHRP by `name`. Same patterns, same order, same suppression
    semantics:

        return false  -> hide this line from chat
        return {clr, text} -> replace it
        return nil    -> leave it alone

    autobind buckets its table by message colour for dispatch speed because it
    has 109 rows to scan per line. Thirteen does not need an index, so this is
    a flat first-match scan - and matching by pattern alone rather than by
    colour makes it survive a server colour change, which is the first thing to
    rot (see akacross.rp's note on the same choice).
]]
local factionChargeReporter, factionArrestReporter

local handlers = {
    {
        name = "Faction APB",
        pattern = "^HQ:%s*All%s*units%s*APB%s*-%s*Reporter:%s*%{%x+%}(.-)$",
        action = function(reporter)
            factionChargeReporter = reporter
            -- Suppress only when we are going to merge it into the Suspect
            -- line below. With the toggle off, both lines print as the server
            -- sent them.
            if factionChargeReporter and Wanted.HideChargeReporter[0] then
                return false
            end
        end
    },
    {
        name = "Faction APB (Suspect)",
        pattern = "^HQ:%s*Suspect:%s*%{%x+%}(.-)%{%x+%}%s*-%s*Crime:%s*%{%x+%}(.-)$",
        action = function(suspect, crime)
            -- nil (not -1) for unstreamed APB subjects: the id is stored as
            -- entry.id and later read by sampGetPlayerColor - feeding -1 there
            -- is the HQ-dispatch crash class.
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
    --[[
        The four /wanted listing lines. They are suppressed only when the
        overlay is enabled: with it off, the user asked for a chat listing and
        must get one. That is the same condition autobind used, and it is why
        each of these returns nil rather than false when Wanted.Enabled is off.

        They are also suppressed only when this script OWNS the refresh - if
        autobind is the one sending /wanted, hiding its output from chat while
        drawing nothing of our own would silently eat the listing.
    ]]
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
    feedMessage(color, text) - the entry's onServerMessage forwards here.

    Same contract the handler table has always had, passed straight through to
    the caller so samp.events can act on it:

        false        -> hide this line from chat
        {clr, text}  -> replace it
        nil          -> leave it alone

    A handler that throws is reported and ENDS the scan rather than falling
    through to the next pattern, which is what the entry did: a half-applied
    handler has already mutated the list, and re-running later patterns over
    the same line would compound it.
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

    -- lastUpdate starts at zero; that must not spend /wanted on the org line
    -- while the storage read is starting. Only the first reply ends this gate.
    local firstReply = not deps.login.state().doneAt.wanted
    if firstReply and not deps.login.due('wanted') then return end
    if not wantedM.dueForRefresh() then return end

    if deps.send(M.command) == false then return end
    if firstReply then deps.login.markSent('wanted') end
    wantedM.markRefreshed()
end

--- Re-arm the refresher so the next send is due in about a second rather than
--- after another full period. The entry calls this after dropping a stale list,
--- and asks the SOURCE rather than the timer because a source that does not
--- send has nothing to re-arm.
function M.armRefresh()
    wantedM.armRefresh()
end

--- Test seam: forget the half-parsed APB reporter carried between the two
--- lines of a charge. Production never needs it - a reporter is consumed by
--- the Suspect line that follows - but a test that ends mid-charge would
--- otherwise leak it into the next one.
function M.reset()
    factionChargeReporter, factionArrestReporter = nil, nil
    return M
end

return M

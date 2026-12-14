--[[
    wanted.state - the player-state facts the /wanted refresher gates on,
    derived in this state from what it already sees:

      isLoadingObjects   sampev.onShowTextDraw       - the server's own textdraw
      isPlayerSpectating sampev.onTogglePlayerSpectating
      isGameFocused      WM_SETFOCUS / WM_KILLFOCUS
      PausedLength       the gap between KILLFOCUS and SETFOCUS
      isPlayerAFK        akacross.player's inactivity timer

    No claim, no cross-script state. The shared guard is rp.muted() (see the
    entry's sendRefresh()). The entry owns the event handlers and calls the
    feed* functions (samp.events allows one handler per event per state).
]]

local M = { _VERSION = '0.2.0' }

local loginM = require('akacross.login')
local playerM = require('akacross.player')   -- the AFK timer

local PAUSE_TIMER = 2.5

local clock = os.clock

local state = {
    spectating     = false,
    focused        = true,
    pausedLength   = 0,
    pauseLast      = 0,
    started        = false,
}

-- ---------------------------------------------------------------- queries
function M.loadingObjects() return loginM.loadingObjects() end
function M.spectating()     return state.spectating end
function M.focused()        return state.focused end
function M.afk()            return playerM.isAfk() end

--- Seconds the game spent unfocused, measured at the last WM_SETFOCUS; consumed
--- (zeroed) by the entry's paused-too-long check.
function M.pausedLength() return state.pausedLength end
function M.clearPausedLength() state.pausedLength = 0 end

--- The end of the window the pause check counts as recent.
function M.pauseWindow() return state.pauseLast + PAUSE_TIMER end

-- ------------------------------------------------------------------ feeds
-- From sampev.onShowTextDraw: object streaming is announced by a textdraw, the
-- only signal there is. Matched on the stripped text (the server's colour
-- tokens are not the signal).
function M.feedTextDraw(text)
    return loginM.feedTextDraw(text)
end

--- From sampev.onTogglePlayerSpectating.
function M.feedSpectating(on) state.spectating = on and true or false end

-- From onWindowMessage, for WM_SETFOCUS (7) and WM_KILLFOCUS (8). Regaining
-- focus records how long we were away and counts as activity.
function M.feedFocus(focused)
    local now = clock()
    if focused then
        state.pausedLength = now - state.pauseLast
        state.pauseLast = now
        state.focused = true
        playerM.markActive()
    else
        state.focused = false
        state.pauseLast = now
    end
end

-- -------------------------------------------------------------------- tick
-- tick(): once per frame. The AFK timer is akacross.player's; the first
-- call also starts the pause clock.
function M.tick()
    if not state.started then
        state.started = true
        state.pauseLast = clock()
    end
    playerM.afkTick()
end

--- Test seam.
function M.reset(clockFn)
    clock = clockFn or os.clock
    loginM.setup{clock = clock}
    loginM.reset()
    playerM.resetAfk(clockFn)
    state.spectating, state.focused = false, true
    state.pausedLength, state.pauseLast = 0, 0
    state.started = false
    return M
end

M.AFK_TIMER, M.AFK_TIMEOUT, M.PAUSE_TIMER = playerM.AFK_TIMER, playerM.AFK_TIMEOUT, PAUSE_TIMER

return M

--[[
    wanted.state - the player-state facts the /wanted refresher gates on,
    derived in this state from what it already sees:

      isLoadingObjects   sampev.onShowTextDraw       - the server's own textdraw
      isPlayerSpectating sampev.onTogglePlayerSpectating
      isGameFocused      WM_SETFOCUS / WM_KILLFOCUS
      PausedLength       the gap between KILLFOCUS and SETFOCUS
      isPlayerAFK        an inactivity timer over movement/fire/chat

    No claim, no cross-script state. The shared guard is rp.muted() (see the
    entry's sendRefresh()). The entry owns the event handlers and calls the
    feed* functions (samp.events allows one handler per event per state).
]]

local M = { _VERSION = '0.1.2' }

local gkeys = require('game.keys')
local loginM = require('akacross.login')

-- The keys that mean a human is at the keyboard: movement, entering a vehicle,
-- sprint, fire, crouch, look-behind, walk and jump.
local AFK_KEYS = {
    gkeys.player.GOLEFT_GORIGHT,
    gkeys.player.GOFORWARD_GOBACK,
    gkeys.player.ENTERVEHICLE,
    gkeys.player.SPRINT,
    gkeys.player.FIREWEAPON,
    gkeys.player.CROUCH,
    gkeys.player.LOOKBEHIND,
    gkeys.player.WALK,
    gkeys.player.JUMP
}

-- autobind's values, kept identical so both copies flip AFK on the same tick.
local AFK_TIMER   = 90.0  -- inactive this long -> AFK
local AFK_TIMEOUT = 5.0   -- min gap between activity resets
local PAUSE_TIMER = 2.5

local clock = os.clock

local state = {
    spectating     = false,
    focused        = true,
    afk            = false,
    pausedLength   = 0,
    afkLast        = 0,
    afkSentTime    = 0,
    pauseLast      = 0,
    started        = false,
}

-- ---------------------------------------------------------------- queries
function M.loadingObjects() return loginM.loadingObjects() end
function M.spectating()     return state.spectating end
function M.focused()        return state.focused end
function M.afk()            return state.afk end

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
        if state.afk or (now - state.afkLast >= AFK_TIMER) then
            state.afkLast, state.afkSentTime = now, now
            state.afk = false
        end
    else
        state.focused = false
        state.pauseLast = now
    end
end

-- -------------------------------------------------------------------- tick
-- tick(): the AFK poll, once per frame. Pass the timer and you are AFK; any
-- activity resets it (no more often than AFK_TIMEOUT). The first call only seeds
-- the timers (else a mid-session load is AFK on its first frame).
function M.tick()
    local now = clock()

    if not state.started then
        state.started = true
        state.afkLast, state.afkSentTime = now, now
        state.pauseLast = now
        state.afk = false
        return
    end

    if now - state.afkLast >= AFK_TIMER then
        state.afkLast = now
        state.afk = true
        return
    end

    -- Rate-limit the activity reset; everything below is a "still here" signal.
    if now - state.afkSentTime <= AFK_TIMEOUT then return end

    local function active()
        state.afk = false
        state.afkLast, state.afkSentTime = now, now
    end

    if sampIsChatInputActive() then active() return end

    local ped = PLAYER_PED
    if isCharInAnyCar(ped) then
        local veh = storeCarCharIsInNoSave(ped)
        if getCarSpeed(veh) > 1.0 then active() return end
    end

    local h = PLAYER_HANDLE
    for _, key in ipairs(AFK_KEYS) do
        if isButtonPressed(h, key) then active() return end
    end
end

--- Test seam.
function M.reset(clockFn)
    clock = clockFn or os.clock
    loginM.setup{clock = clock}
    loginM.reset()
    state.spectating, state.focused, state.afk = false, true, false
    state.pausedLength, state.afkLast, state.afkSentTime, state.pauseLast = 0, 0, 0, 0
    state.started = false
    return M
end

M.AFK_TIMER, M.AFK_TIMEOUT, M.PAUSE_TIMER = AFK_TIMER, AFK_TIMEOUT, PAUSE_TIMER

return M

--[[
    wanted.state - the player-state facts the /wanted refresher gates on.

    WHY THIS MODULE EXISTS
    ----------------------
    createWantedCommand() in autobind reads six entry-owned globals before it
    will send /wanted: isLoadingObjects, isPlayerAFK, isGameFocused,
    isPlayerSpectating, PausedLength and timers.Pause. None of them are config
    and none of them are wanted-list data - they are facts about the local
    player that autobind happened to compute in its entry and hand around as
    globals.

    A separate script is a separate Lua state, so none of that is reachable.
    But every one of these is DERIVABLE from things this state already sees -
    the same argument akacross.rp makes for mute and identity (SPLIT_RP.md
    section 4.1): a fact is derived locally, per state.

      isLoadingObjects   sampev.onShowTextDraw       - the server's own textdraw
      isPlayerSpectating sampev.onTogglePlayerSpectating
      isGameFocused      WM_SETFOCUS / WM_KILLFOCUS
      PausedLength       the gap between KILLFOCUS and SETFOCUS
      isPlayerAFK        an inactivity timer over movement/fire/chat

    So this carries no state across scripts and needs no claim. It is the same
    logic autobind runs, moved rather than reinvented, which is what keeps the
    side-by-side verification meaningful: both copies should decide the same
    thing at the same moment.

    WHAT IS DELIBERATELY NOT HERE
    -----------------------------
    autobind also gates on `autoCapture[0]` and on the two locker state
    machines (`lockers.FactionLocker.isProcessing`, `lockers.BlackMarket.*`).
    Those are not facts about the player - they are "another feature of this
    script is mid-sequence, do not spend a chat line". Turf capture stays in
    autobind and the lockers are a mod of their own (SPLIT_RP.md B4), so
    neither is derivable here and neither is worth transporting.

    What replaces them is the one guard that IS shared: rp.muted(). Every
    state derives mute from the same server line, so if a locker chain does get
    us muted, this stops sending on exactly the same tick autobind would.
    See the entry's sendRefresh() for the rest of the guard chain.

    The wiring is the caller's: the entry owns onShowTextDraw / onWindowMessage
    / onTogglePlayerSpectating and calls the feed* functions below, because
    samp.events allows one handler per event per state and this module must not
    take them hostage.
]]

local M = { _VERSION = '0.1.0' }

local gkeys = require('game.keys')
local td = require('akacross.textdraw')

-- Same nine autobind polls (features.lua). Movement, entering a vehicle,
-- sprint, fire, crouch, look-behind, walk and jump: anything that means a
-- human is at the keyboard rather than the game merely being in the
-- foreground.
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
    loadingObjects = false,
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
function M.loadingObjects() return state.loadingObjects end
function M.spectating()     return state.spectating end
function M.focused()        return state.focused end
function M.afk()            return state.afk end

--- Seconds the game spent unfocused, as measured at the last WM_SETFOCUS.
--- Consumed (and zeroed) by the entry's paused-too-long check.
function M.pausedLength() return state.pausedLength end
function M.clearPausedLength() state.pausedLength = 0 end

--- How long the pause check is allowed to consider "recent"; autobind reads
--- timers.Pause.last + timers.Pause.timer for the same comparison.
function M.pauseWindow() return state.pauseLast + PAUSE_TIMER end

-- ------------------------------------------------------------------ feeds
--[[
    From sampev.onShowTextDraw. The server announces object streaming with a
    textdraw, which is the only signal a client gets for it.

    Matched on the STRIPPED text (akacross.textdraw). The patterns used to
    carry the server's colour tokens - `~r~Objects loading...` - which made a
    cosmetic change on the server's side into a silent failure here: the
    loading guard would simply stop firing, and the only symptom is a /wanted
    sent during a load. The words are the signal; the colour is not.
]]
function M.feedTextDraw(text)
    if type(text) ~= 'string' then return end
    local plain = td.strip(text)
    if plain:find('Objects loading', 1, true) then
        state.loadingObjects = true
    elseif plain:find('Objects loaded', 1, true) then
        state.loadingObjects = false
    end
end

--- From sampev.onTogglePlayerSpectating.
function M.feedSpectating(on) state.spectating = on and true or false end

--[[
    From onWindowMessage, for WM_SETFOCUS (msg 7) and WM_KILLFOCUS (msg 8).

    Regaining focus does two things at once, exactly as autobind's handler
    does: it records how long we were away (so the entry can decide the wanted
    list is stale enough to drop) and it counts as activity, so alt-tabbing
    back is not still AFK.
]]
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
--[[
    tick() - the AFK poll, run once per frame from the entry's main loop.

    Structure follows autobind's createAFKCheck: pass the timer and you are
    AFK; do anything at all and the timer resets, but no more often than
    AFK_TIMEOUT so the reset itself is cheap.

    The first call only seeds the timers. Without that, a script loaded
    mid-session starts with afkLast = 0 and os.clock() is already well past
    AFK_TIMER, so the player would be declared AFK on the very first frame and
    the refresher would never start.
]]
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
    state.loadingObjects, state.spectating, state.focused, state.afk = false, false, true, false
    state.pausedLength, state.afkLast, state.afkSentTime, state.pauseLast = 0, 0, 0, 0
    state.started = false
    return M
end

M.AFK_TIMER, M.AFK_TIMEOUT, M.PAUSE_TIMER = AFK_TIMER, AFK_TIMEOUT, PAUSE_TIMER

return M

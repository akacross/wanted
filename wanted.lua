-- SPDX-License-Identifier: GPL-3.0-or-later
script_name("wanted")
script_description("Live wanted list for LEO. Reads Horizon's /wanted listing and draws it as an overlay.")
script_version("0.2.14")
script_authors("akacross")
script_url("https://github.com/akacross/wanted")

-- Profiler first (akacross.perf): it has to see every wait() and event handler
-- this script registers. Inert until /perf turns it on for every mod at once.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end

--[[
    wanted - the LEO wanted list (docs/SPLIT_RP.md B3). It lives on the chat
    stream: the facts it needs (muted, lawyer, AFK, focused) come from
    akacross.rp and wanted.state, and it SENDS /wanted on a timer - two
    copies sending is a doubled line and a mute, hence the `wanted.refresh`
    claim. `supersedes = {'autobind'}` for `wanted.refresh` and
    `wanted.render`: while both are loaded autobind's copy goes quiet.
    Settings: config/wanted/.
]]

local thisScriptRef = thisScript()
local scriptName    = thisScriptRef.name
local scriptVersion = thisScriptRef.version

-- Exit gate: set in onScriptTerminate so the draw callback stops before the D3D
-- teardown (docs/CRASH_ANALYSIS.md step 0).
local terminating = false
local shortName     = "wtd"
local MOD_ID        = 'wanted'
local REPO_URL      = 'https://updates.akacross.com/akacross/wanted'
local RELEASE_REF   = 'v' .. scriptVersion

-- ---------------------------------------------------------------------------
-- Dependencies
-- ---------------------------------------------------------------------------
local DEPENDENCIES = {
    {name = 'moonloader',         var = 'moonloader'},
    {name = 'ffi',                var = 'ffi'},
    {name = 'bit',                var = 'bit'},
    {name = 'akacross.mimgui',             var = 'imgui'},
    {name = 'game.keys',          var = 'gkeys'},
    {name = 'samp.events',        var = 'sampev'},
    {name = 'akacross.colors',    var = 'colors'},     -- clr_* globals (a load side effect)
    {name = 'akacross.functions', var = 'extra_funcs'},
    {name = 'akacross.scale',     var = 'scaleM'},
    {name = 'akacross.config',    var = 'configM'},
    {name = 'akacross.window',    var = 'windowM'},
    {name = 'akacross.app',       var = 'appM'},
    {name = 'akacross.updater',       var = 'updaterM'},   -- the release flow (UI-free)
    {name = 'akacross.update_ui',     var = 'updateUiM'},   -- its banner, section and window
    {name = 'akacross.style',     var = 'styleM'},
    {name = 'akacross.cursor',    var = 'cursorM'},
    {name = 'akacross.notifications', var = 'notification'},
    {name = 'akacross.log',       var = 'logM'},
    {name = 'akacross.commands',  var = 'cmdM'},   -- chat commands, handed back on terminate
    {name = 'akacross.hotkeys',    var = 'hotkeysM'},   -- the bind set (editor: akacross.keybinds)
    {name = 'akacross.imgui_funcs', var = 'imgui_funcs'},
    {name = 'akacross.font_atlas', var = 'fontAtlasM'},
    {name = 'akacross.interface', var = 'interfaceM'}, -- the shared UI-scale tab
    {name = 'akacross.source',    var = 'sourceM'},    -- the acquisition registry
    -- Not bound to a local (wanted.state requires it for strip()); listed so a
    -- missing textdraw.lua is named at startup.
    {name = 'akacross.textdraw'},
    {name = 'akacross.login',     var = 'loginM'},
    {name = 'akacross.rp',        var = 'rpM'},        -- mute + identity, derived locally
    {name = 'akacross.claims',    var = 'claimsM'},
    {name = 'akacross.chat_gate_client', var = 'chatGateM', required = false}, -- hide for the client only
    {name = 'akacross.player'},
    {name = 'wanted.ui',          var = 'uiM'},
    {name = 'wanted.state',       var = 'stateM'},
    {name = 'wanted.wanted',      var = 'wantedM'},
    {name = 'wanted.charges',     var = 'chargesM'},
    {name = 'wanted.settings',    var = 'settingsM'},
    -- Acquisition, per server, registered by id; inert on a server with none.
    {name = 'wanted.source.hrp',  var = 'sourceHrpM'},
}

-- ---------------------------------------------------------------------------
-- Bootstrap (BOOT-2/3): the same bytes in every mod - only the identity locals
-- (MOD_ID, REPO_URL, RELEASE_REF) and DEPENDENCIES above it differ. All it can
-- leave to the shared runtime is deps.boot (sync this release's manifest,
-- repair, load); what stays here fetches lib/akacross/deps.lua itself when it
-- is missing or too old to boot. Natives only: it repairs what it would import.
-- lib/akacross/test/entry_check.lua fails any entry whose copy has drifted.
-- ---------------------------------------------------------------------------
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then return false end
    local wd = getWorkingDirectory()
    local path = wd .. '\\lib\\akacross\\deps.lua'
    local f = io.open(path, 'rb')
    local text = f and f:read('*a') or ''
    if f then f:close() end
    if text:find('function deps.boot', 1, true) then return false end

    -- this release's manifest, for THIS version only: it names deps.lua's URL
    -- (the shared runtime's tag the release was built with)
    local function manifestAt(file)
        local h = io.open(file, 'rb')
        local chunk = h and loadstring(h:read('*a') or '')
        if h then h:close() end
        if not chunk then return nil end
        local ok, m = pcall(setfenv(chunk, {}))
        return ok and type(m) == 'table' and m.version == scriptVersion and type(m.files) == 'table' and m or nil
    end
    -- download, prove it, install, reload
    local function fetch(url, target, proven)
        local staging = target .. '.new'
        createDirectory(target:match('^(.*)\\'))
        os.remove(staging)
        downloadUrlToFile(url, staging, function(_, status)
            if status ~= 6 then return end
            lua_thread.create(function()
                wait(750)   -- status 6 fires before the handle closes
                if not proven(staging) then os.remove(staging) return end
                os.remove(target)
                if not os.rename(staging, target) then
                    -- Wine/Windows: rename fails while any handle is open
                    local src = io.open(staging, 'rb')
                    local dst = src and io.open(target, 'wb')
                    if dst then dst:write(src:read('*a')); dst:close() end
                    if src then src:close() end
                    os.remove(staging)
                end
                thisScriptRef:reload()
            end)
        end)
    end

    local say = '[' .. shortName:upper() .. '] lib/akacross/deps.lua is ' .. (#text > 0 and 'too old' or 'missing')
    local manifestPath = wd .. '\\lib\\' .. MOD_ID .. '\\manifest.lua'
    local m = manifestAt(manifestPath)
    if not m then
        print(say .. " - fetching this release's manifest to find it")
        fetch(REPO_URL .. '/-/raw/' .. RELEASE_REF .. '/lib/' .. MOD_ID .. '/manifest.lua', manifestPath, manifestAt)
        return true
    end
    local spec = m.files['akacross/deps.lua']
    local url = type(spec) == 'table' and type(spec.url) == 'string' and spec.url:find('^https://') and spec.url
    if not url then return false end
    if #text > 0 then
        -- an old copy is replaced at most once per version: a tag still
        -- serving it must not be refetched every launch
        local marker = wd .. '\\config\\' .. MOD_ID .. '\\.depsboot'
        local mf = io.open(marker, 'rb')
        local seen = mf and mf:read('*a')
        if mf then mf:close() end
        if seen == scriptVersion then return false end
        createDirectory(wd .. '\\config\\' .. MOD_ID)
        mf = io.open(marker, 'wb')
        if mf then mf:write(scriptVersion); mf:close() end
    end
    print(say .. ' - fetching it, then repairing the rest')
    fetch(url, path, function(file) return loadfile(file) ~= nil end)
    return true
end
-- 64-bit (ReSAMP's MoonLoader): the releases it would fetch are 32-bit, and deps.lua is
-- installed in lib64. bootstrapDeps itself stays the shared copy (entry_check).
if not (jit and jit.arch == 'x64') and bootstrapDeps() then
    function main() wait(-1) end
    return
end

-- deps.boot: sync against this release's manifest (fetched once when absent),
-- repair what is missing, then load DEPENDENCIES in order. `repairing` means a
-- download is under way and the script reloads when it lands, so this
-- instance parks; a failed load has printed what is missing and installed a
-- main() that repeats it in chat - a module cannot end the chunk that called it.
local okDeps, deps = pcall(require, 'akacross.deps')
if not (okDeps and type(deps) == 'table' and deps.boot) then
    print('[' .. shortName:upper() .. '] cannot start - lib/akacross/deps.lua is unavailable')
    return
end
local modules, depReport, repairing = deps.boot{
    mod = MOD_ID, repo = REPO_URL, ref = RELEASE_REF, version = scriptVersion,
    label = shortName:upper(), script = thisScriptRef, dependencies = DEPENDENCIES,
}
if repairing then
    function main() wait(-1) end
    return
end
if not depReport.ok then return end

local imgui         = modules.imgui
local sampev        = modules.sampev
local scaleM        = modules.scaleM
local configM       = modules.configM
local windowM       = modules.windowM
local appM          = modules.appM
local updaterM   = modules.updaterM
local updateUiM  = modules.updateUiM
local styleM        = modules.styleM
local cursorM       = modules.cursorM
local notification  = modules.notification
local hotkeysM      = modules.hotkeysM
local imgui_funcs   = modules.imgui_funcs
local fontAtlasM    = modules.fontAtlasM
local interfaceM    = modules.interfaceM
local sourceM       = modules.sourceM
local uiM           = modules.uiM
local rpM           = modules.rpM
local loginM        = modules.loginM
local claimsM       = modules.claimsM
local chatGateM     = modules.chatGateM
local chatGate      = chatGateM and chatGateM.new() or nil
local stateM        = modules.stateM
local wantedM       = modules.wantedM
local chargesM      = modules.chargesM
local settingsM     = modules.settingsM
local sourceHrpM    = modules.sourceHrpM

-- The script's logger (akacross.log).
local logM = modules.logM
local cmdM = modules.cmdM
local log = logM.setup{name = scriptName}

local new = imgui.new

--[[
    The accent pair (akacross.style): ACCENT for small live marks (checks,
    grabs, headings, the card edge), ACCENT_DIM for large resting fills (tabs,
    headers, hovers, borders) - autofps's cyan pair. {r,g,b} floats (a hex
    integer is ignored). The title bar is akacross.app's dark #1A2029.
]]
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78

-- akacross.functions defines its helpers on the module table (setfenv); this
-- publishes them into _G - without it keycheck is nil and the keybind poll
-- dies on the first press.
require('akacross.functions').install_globals()

-- ---------------------------------------------------------------------------
-- Chat helper
-- ---------------------------------------------------------------------------
-- The chat tag for akacross.functions' formattedAddChatMessage.
setChatTag(scriptName)

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------
-- Read at call time by the modules as globals; the same keys and defaults as
-- autobind's wanted.json. Values stay cdata (what carbJsonConfig persists; a
-- cdata `false` is truthy, so no plain values).
Wanted = {
    Enabled = new.bool(false),
    List = {},
    BackgroundColor = imgui.ImVec4(0.0, 0.0, 0.0, 1.0),
    ShowBackground = new.bool(true),
    BorderColor = imgui.ImVec4(1.0, 1.0, 1.0, 1.0),
    ShowBorder = new.bool(true),
    RefreshColor = clr_TEAM_GROVE_COLOR,
    ShowRefresh = new.bool(true),
    ShowPreview = new.bool(true),
    AFKTextColor = clr_TWRED,
    MostWantedColor = clr_TWRED,
    ShowAFK = new.bool(true),
    BorderSize = new.float[1](2.0),
    Pivot = imgui.ImVec2(0.5, 1.0),
    Padding = imgui.ImVec2(8.0, 8.0),
    Rounding = new.float[1](5.0),
    Stars = new.bool(true),
    Ping = new.bool(false),
    Timer = new.float[1](8.0),
    LoginDelay = new.float[1](loginM.constants.WANTED_FLOOR_AFTER_READY),
    -- The list's own size multiplier, on the RESOLUTION factor (scaleM.auto),
    -- never the UI-scale slider: read at a glance, not leaned into.
    OverlayScale = new.float[1](1.0),
    -- Hide the server's own wanted panel where a source declares `hidesPanel`
    -- (none today: Horizon lists in chat, which the handlers suppress).
    -- Restorable: switching it off puts the panel back on the next sweep.
    HidePanel = new.bool(true),
    -- Fold the APB reporter into the report: the server sends "HQ: All units
    -- APB - Reporter: X" then "HQ: Suspect: Y - Crime: Z" (an arrest likewise);
    -- on, the first is held and merged into the second.
    HideChargeReporter = new.bool(false),
    HideArrestReporter = new.bool(false),
    Expiry = {
        disconnected = new.float[1](10.0),
        lawyerd = new.float[1](10.0),
        processed = new.float[1](10.0),
        cleared = new.float[1](10.0)
    }
}

-- Persisted but inert: nothing populates it (lib/wanted/charges.lua).
Charges = {
    List = {}
}

--[[
    The runtime table, apart from the `Wanted` config (the lowercase pair is
    autobind's naming, kept):

      wantedTypes  the four removal reasons, in the order the overlay prefers
                   them when an entry somehow has more than one set
      lawyer       may this character use /wanted at all
      listReceived a listing has been seen, so the overlay may draw
      lastUpdate   clock stamp of the last /wanted send
]]
wanted = {
    wantedTypes = {"disconnected", "lawyerd", "processed", "cleared"},
    lawyer = new.bool(true),
    listReceived = new.bool(false),
    lastUpdate = new.float(0)
}

local screenX, screenY = getScreenResolution()
screenRes = imgui.ImVec2(screenX, screenY) -- global: akacross.scale reads it

Windows = {
    positions = {
        Wanted = imgui.ImVec2(screenRes.x / 2, screenRes.y / 2),
        Charges = imgui.ImVec2(screenRes.x / 2, screenRes.y / 2),
        Settings = imgui.ImVec2(screenRes.x / 2, screenRes.y / 2),
    },
    states = {
        Wanted = new.bool(true),
        Charges = new.bool(false),
        -- Never restored open.
        Settings = new.bool(false),
    },
}

Settings = {
    uiScale = new.float[1](1.0),
}

Keybinds = {
    WantedList = {Toggle = new.bool(true), Keys = {VK_MENU, VK_W}, Types = {'KeyDown', 'KeyPressed'}},
    ChargesMenu = {Toggle = new.bool(false), Keys = {}, Types = {}},
}

local KEYBIND_ROWS = {
    {key = 'WantedList', label = 'Toggle Wanted List', trigger = 'KeyPressed',
     desc = 'Shows or hides the wanted list overlay. Defaults to ALT + W.'},
    {key = 'ChargesMenu', label = 'Open Charges Menu', trigger = 'KeyPressed',
     desc = 'Opens the charge selection menu. Unbound by default.'},
}

-- The bind set (akacross.hotkeys), made before the config loads; `menu` adds
-- the (unbound) Menu key.
local bindSet = hotkeysM.set{binds = Keybinds, rows = KEYBIND_ROWS, menu = Windows.states.Settings, log = log}

-- ---------------------------------------------------------------------------
-- Config migration: autobind -> wanted
-- ---------------------------------------------------------------------------
-- First run: copy autobind's wanted settings (copy, never move: autobind still
-- reads them). Writes only a file that does not exist. The window position is
-- not migrated (it sits in autobind's shared windows.json); the list
-- re-anchors from its pivot.
local function migrateFromAutobind()
    local wd = getWorkingDirectory()
    configM.copyMissing{
        from = wd .. '\\config\\autobind\\',
        to = wd .. '\\config\\wanted\\',
        files = {'wanted.json', 'charges.json'},
        onCopy = function(name)
            log.info("migrated %s from autobind", name)
        end,
    }
end

--[[
    The two APB reporter toggles live in autobind's faction.json beside keys
    that are still autobind's, so they are lifted out alone, read-only, from
    the raw text (cjc writes "cdata", the ctype, then [value]: the first
    true/false after the key). After cfg:load() (cjc snapshots the defaults
    on first load), and only on our first run.
]]
local function migrateReporterToggles()
    local wd = getWorkingDirectory()
    local f = io.open(wd .. '\\config\\autobind\\faction.json', 'rb')
    if not f then return end
    local body = f:read('*a')
    f:close()
    if not body then return end

    for key, target in pairs({
        hideChargeReporter = Wanted.HideChargeReporter,
        hideArrestReporter = Wanted.HideArrestReporter,
    }) do
        local value = body:match('"' .. key .. '"%s*:.-(%a+)%s*%]%s*%]')
        if value == 'true' or value == 'false' then
            target[0] = (value == 'true')
            log.info("migrated %s from autobind (%s)", key, value)
        end
    end
end

-- The release (akacross.updater): config/wanted/update.json; the UI half is
-- akacross.update_ui.

local release = updaterM.release{
    label = 'Wanted', mod = MOD_ID, repo = REPO_URL, version = scriptVersion,
    scriptPath = thisScriptRef.path, command = '/wtd', log = log,
    say = function(t) formattedAddChatMessage(t) end,
    toast = function(text, kind) notification.Notification(scriptName, text, kind or 'info', 8.0) end,
    reload = function() thisScriptRef:reload() end,
}

local cfg = configM.open('wanted')
    :register('wanted', Wanted, {
        schema = {version = 1},
        -- Wanted.List is runtime data: never merged from the file or persisted.
        clear = function(t) t.List = {} end
    })
    :register('charges', Charges, {schema = {version = 1}, clear = function(t) t.List = {} end})
    :register('settings', Settings, {schema = {version = 1, ranges = {uiScale = {0.5, 2.0}}}})
    :register('windows', Windows, {schema = {version = 1}})
    :register('keybinds', Keybinds, {
        schema = {version = 1},
        -- Clears only the binds the file restores.
        clear = hotkeysM.clearSaved,
    })

-- "First run?" is asked before migrateFromAutobind, which creates the file.
local firstRun
do
    local probe = io.open(getWorkingDirectory() .. '\\config\\wanted\\wanted.json', 'r')
    firstRun = probe == nil
    if probe then probe:close() end
end

-- must run after open() has created config/wanted/ and before load()
migrateFromAutobind()
release:register(cfg)   -- config/wanted/update.json
cfg:load()
cfg:autosave{quiet = 2000}

-- After load (see migrateReporterToggles).
if firstRun then
    migrateReporterToggles()
    cfg:save('wanted')
end

-- No suspect list from disk, and the settings window never restored open.
Wanted.List = {}
Windows.states.Settings[0] = false

-- A file in which every bind is empty gets the shipped chords back.
bindSet:repair(cfg, 'keybinds')

-- ---------------------------------------------------------------------------
-- Ownership
-- ---------------------------------------------------------------------------
--[[
    Declared before anything is driven. Two claims:

      wanted.refresh  who sends /wanted. A duplicate here is a doubled chat
                      line and a probable mute - the one that MUST arbitrate.
      wanted.render   who draws the overlay. A duplicate is two lists stacked
                      on the same pixels: ugly, not harmful.
]]
-- The claim set (akacross.claims): supersedes autobind's copy, refreshed by
-- the main loop, handed back on unload. Logs who it stands down for.
local claimSet = claimsM.join{script = scriptName, supersedes = {'autobind'},
    claims = {'wanted.refresh', 'wanted.render'}, log = log}

-- Shared roleplay facts; `script` arbitrates the /stats request (this mod parses
-- the reply for lawyer status).
rpM.setup{script = scriptName, claims = claimsM, log = log.scope('rp').line}
loginM.setup{
    rp = rpM,
    log = log.scope('commands'),
    allowed = function()
        return stateM.spectating() or (not stateM.afk() and stateM.focused())
    end,
    wantedDelay = function() return Wanted.LoginDelay[0] end,
}

-- Server detection: rpM.tick() in main(). Without it another server never
-- matches the welcome, /stats is never sent, `wanted.lawyer` stays false and the
-- list never appears.

-- The lawyer flag from the org line as well (any faction member counts),
-- besides the two explicit chat lines the source handles.
rpM.onIdentity(function(me)
    wanted.lawyer[0] = me.lawyer and true or false
end)

-- The overlay's AFK/spectating text, injected (testable without a game).
wantedM.bindState(stateM.afk, stateM.spectating)

-- ---------------------------------------------------------------------------
-- The acquisition source
-- ---------------------------------------------------------------------------
--[[
    How this client learns who is wanted, per server (docs/WANTED_SOURCES.md):
    Horizon answers /wanted in chat; Unity has no source until its listing is
    captured. Everything the guard chain needs is injected:

      owns            akacross.claims - only one script may send this
      muted           akacross.rp     - from the server's mute line
      afk/focused/... wanted.state    - from window messages and textdraws
      gamestate/send  natives
]]
sourceHrpM.setup{
    owns           = function(what) return claimSet:owns(what) end,
    muted          = rpM.muted,
    afk            = stateM.afk,
    spectating     = stateM.spectating,
    focused        = stateM.focused,
    loadingObjects = stateM.loadingObjects,
    gamestate      = sampGetGamestate,
    send           = sampSendChat,
    log            = log.scope('source').line,
}

local sources = sourceM.new{label = shortName:upper()}
sources:register(sourceHrpM)

-- Selection follows the server; before detection rp.profileId() is the default
-- 'hrp', and onProfile corrects it. A server without a source is INERT (never
-- another server's /wanted on a timer).
sources:selectFor(rpM.profileId())
if rpM.onProfile then
    rpM.onProfile(function(profile) sources:selectFor(profile.id) end)
end

-- ---------------------------------------------------------------------------
-- Fonts
-- ---------------------------------------------------------------------------
--[[
    Three faces from one file, in this order (Fonts[0] - the first added - is
    what the menu, popups and tooltips draw with):

      menu     the settings window. Follows the UI-scale slider.
      overlay  the wanted list: the RESOLUTION factor times
               Wanted.OverlayScale, never the slider.
      xsmall   the refresh checkmark, at 8:14 of the overlay face.

    Baked at size, not stretched (FontGlobalScale resizes every face).
]]
local UI_FONT_PX   = 14.0
local TICK_RATIO   = 8.0 / 14.0

local FONT_ORDER = {'menu', 'overlay', 'xsmall'}

--- The overlay's pixel size: the resolution factor times its own multiplier,
--- with scaleM.font's readability floor. Never the UI-scale slider.
local function overlayFontPx()
    return math.max(8, UI_FONT_PX * scaleM.auto() * Wanted.OverlayScale[0])
end

local function buildScaledConstants()
    settingsM.buildScaledConstants()
    chargesM.buildScaledConstants(imgui.ImVec2(scaleM.i(575), scaleM.i(420)))
end

-- The shared UI half (akacross.app): the FONT_ORDER faces, each with the Font
-- Awesome glyphs merged (without them the stars are '?'), re-baked on every
-- scale commit. `fontData` stays the global the overlay and panel read.
local app = appM.new{
    imgui = imgui, scale = scaleM, style = styleM, window = windowM, cursor = cursorM,
    notification = notification, fontAtlas = fontAtlasM, icons = uiM, imguiF = imgui_funcs,
    name = scriptName, label = shortName:upper(), log = log,
    alive = function() return not terminating end,
    accent = ACCENT, accentDim = ACCENT_DIM, uiScale = Settings.uiScale,
    screenRes = screenRes,
    fonts = {faces = {
        {name = 'menu', icons = true},
        {name = 'overlay', size = overlayFontPx, icons = true},
        {name = 'xsmall', size = function() return math.max(8, overlayFontPx() * TICK_RATIO) end, icons = true},
    }},
    onScale = buildScaledConstants,
}
local windows = app.windows
fontData = app.fonts

local noBackground = imgui.ImVec4(0, 0, 0, 0)
local overlayMinSize = imgui.ImVec2(0, 0)

-- ---------------------------------------------------------------------------
-- The wanted overlay
-- ---------------------------------------------------------------------------
-- Auto-sized from the same lines the draw callback renders (built once per
-- frame), eased toward the new size.
local overlayCache = {lines = {}, sizeX = 0, sizeY = 0, sample = false}

-- The sample list: with the settings window open or the layout edited, the list
-- shows wanted.wanted's sample entries whenever there is nothing live (nobody
-- wanted, no listing yet, no /wanted for this character, objects loading, the
-- list off - its leftovers are stale), so it can be placed. A real list shows as
-- it is. Only another copy owning the list keeps it hidden.
local function listLive()
    return Wanted.Enabled[0] and wanted.lawyer[0] and wanted.listReceived[0]
        and not stateM.loadingObjects()
end

local function placing()
    return Windows.states.Settings[0] or windowM.editing()
end

local function showSample()
    return placing() and not (listLive() and Wanted.List and #Wanted.List > 0)
end

-- Text can be measured only in a live frame: updateOverlay() runs from the
-- OnFrame draw callback, right before windows:render() - never from a sizer
-- (buildSizes runs at load, before the context and atlas exist: an access
-- violation at cimguidx9.dll+0x13655, not a catchable Lua error).
local function updateOverlay()
    local e = windows:get('Wanted')
    if not e then return end

    overlayCache.sample = showSample()
    overlayCache.lines = wantedM.overlayLines(overlayCache.sample)

    -- Measured under the face that draws it (between windows the current font is
    -- the menu's).
    local pushed = fontData.overlay.ptr ~= nil
    if pushed then imgui.PushFont(fontData.overlay.ptr) end
    -- Two return values, not a vector.
    overlayCache.sizeX, overlayCache.sizeY =
        imgui_funcs.calculateWindowSize(overlayCache.lines, Wanted.Padding)
    if pushed then imgui.PopFont() end

    -- Eased, mutated in place (the registry holds this vector).
    if e.size.x ~= overlayCache.sizeX then
        e.size.x = e.size.x + (overlayCache.sizeX - e.size.x) * 0.5
    end
    if e.size.y ~= overlayCache.sizeY then
        e.size.y = e.size.y + (overlayCache.sizeY - e.size.y) * 0.5
    end
end

windows:add('Wanted', {
    refresh = 15,   -- a list that changes on events; held in between
    open = Windows.states.Wanted,
    conditions = function()
        -- placing(): the sample list stands in while the menu is open or the
        -- layout edited.
        return claimSet:owns('wanted.render')
            and (listLive() or placing())
    end,
    pos = Windows.positions.Wanted,
    pivot = Wanted.Pivot,
    borderSize = Wanted.BorderSize,
    size = imgui.ImVec2(0, 0),
    -- Moved and resized only while the layout is edited; the wheel sets the List
    -- scale (a re-bake once it rests).
    movable = true, label = 'Wanted list',
    resize = {get = function() return Wanted.OverlayScale end, min = 0.5, max = 3.0,
        onCommit = function() app:requestScale() end},
    titlebarHeight = new.int(-1),
    overlay = new.bool(true),
    role = windowM.ROLE_OVERLAY,
    allowCursor = new.bool(false),
    -- No sizer: measured from its text, inside a frame (updateOverlay()).
    style = function(p)
        p:color(imgui.Col.WindowBg, Wanted.ShowBackground[0] and Wanted.BackgroundColor or noBackground)
        p:color(imgui.Col.Border, Wanted.ShowBorder[0] and Wanted.BorderColor
            or (Wanted.ShowBackground[0] and Wanted.BackgroundColor or noBackground))
        p:varFloat(imgui.StyleVar.WindowBorderSize, Wanted.BorderSize[0])
        p:varFloat(imgui.StyleVar.WindowRounding, Wanted.Rounding[0])
        p:varVec2(imgui.StyleVar.WindowPadding, Wanted.Padding)
        -- ImGui's default WindowMinSize is 32x32: a one-line list would be a
        -- padded box. Per window, so the settings windows keep the floor.
        p:varVec2(imgui.StyleVar.WindowMinSize, overlayMinSize)
        -- The list's own face (Wanted.OverlayScale). PushFont(nil) faults after
        -- a failed atlas rebuild.
        if fontData.overlay.ptr then p:font(fontData.overlay.ptr) end
    end,
    draw = function()
        local e = windows:get('Wanted')
        wantedM.renderOverlay(overlayCache.lines, e and e.size or imgui.ImVec2(0, 0), overlayCache.sample)
    end,
})

-- ---------------------------------------------------------------------------
-- Charges menu
-- ---------------------------------------------------------------------------
local CHARGES_DESIGN = {w = 575, h = 420}

windows:add('Charges', {
    refresh = 15,
    open = Windows.states.Charges,
    pos = Windows.positions.Charges,
    pivot = imgui.ImVec2(0.5, 0.5),
    size = imgui.ImVec2(CHARGES_DESIGN.w, CHARGES_DESIGN.h),
    flags = imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoTitleBar
        + imgui.WindowFlags.NoSavedSettings,
    borderSize = new.float(1),
    dragging = new.bool(true),
    titlebarHeight = new.int(30),
    overlay = new.bool(false),
    role = windowM.ROLE_WINDOW,
    allowCursor = new.bool(true),
    sizer = function(size)
        size.x = scaleM.i(CHARGES_DESIGN.w)
        size.y = scaleM.i(CHARGES_DESIGN.h)
        scaleM.clampToScreen(size, 0.92)
    end,
    draw = function()
        chargesM.render()
        imgui.Separator()
        if imgui.Button('Close') then Windows.states.Charges[0] = false end
    end,
})

-- ---------------------------------------------------------------------------
-- Settings window
-- ---------------------------------------------------------------------------
-- Sized by the tallest tab, List (~375px of body at 1.00x in moondev), plus
-- ~180px of title, card, tabs and footer: 568 leaves ~18px. The Preview tab
-- scrolls when the list is scaled up far enough.
local SETTINGS_DESIGN = {w = 640, h = 568}

-- ---------------------------------------------------------------------------
-- The status card
-- ---------------------------------------------------------------------------
-- The overlay's visibility has five conditions, and each failing looks the same
-- (no list): the card says which. Strings cached on what decides them.

local cardCache = {onFor = nil, on = '', srcFor = nil, src = '', statusFor = nil, status = ''}

local function cardTitle()
    local on = Wanted.Enabled[0]
    if cardCache.onFor ~= on then
        cardCache.onFor = on
        cardCache.on = on and 'WANTED LIST ON' or 'WANTED LIST OFF'
    end
    return cardCache.on
end

--- Which acquisition source is live (which server this mod thinks it is on).
local function cardRight()
    local text = sources:describe()
    if cardCache.srcFor ~= text then
        cardCache.srcFor = text
        cardCache.src = text
    end
    return cardCache.src
end

--- The most disabling reason wins: another owner, then permission, then the
--- server, then no data yet.
local function cardStatus()
    local taken = claimSet:deferring('wanted.render')
    local count = Wanted.List and #Wanted.List or 0
    local key = taken
        or (not Wanted.Enabled[0] and 'off')
        or (not wanted.lawyer[0] and 'nolawyer')
        or (not sources:current() and 'nosource')
        or (not wanted.listReceived[0] and 'waiting')
        or count

    if cardCache.statusFor ~= key then
        cardCache.statusFor = key
        if taken then
            cardCache.status = ('%s owns the list; this copy is standing down'):format(taken)
        elseif key == 'off' then
            cardCache.status = 'The overlay is switched off - showing a sample list'
        -- The overlay shows the sample list in these five cases while this
        -- window is open: say so.
        elseif key == 'nolawyer' then
            cardCache.status = 'This character cannot use /wanted - showing a sample list'
        elseif key == 'nosource' then
            cardCache.status = 'No wanted source for this server - showing a sample list'
        elseif key == 'waiting' then
            cardCache.status = 'Waiting for the first listing - showing a sample list'
        elseif count == 0 then
            cardCache.status = 'No current wanted suspects - showing a sample list'
        else
            cardCache.status = ('%d suspect(s) listed'):format(count)
        end
    end
    return cardCache.status
end

local CARD = {
    title = cardTitle,
    right = cardRight,
    status = cardStatus,
    tooltip = 'Click to switch the wanted list overlay on or off.\n' ..
        'While this window is open it shows a sample list when off, to place it by.',
    onClick = function() Wanted.Enabled[0] = not Wanted.Enabled[0] end,
}

-- The Interface tab (akacross.interface): the menu slider (pending behind Apply,
-- a re-bake) and the overlay multiplier (live, one re-bake when the drag ends).
local INTERFACE_OPTS = {
    uiScale = Settings.uiScale,
    -- Raises the flag: the re-bake runs in the before-frame hook.
    onApply = function() app:requestScale() end,
    scaleTooltip = 'Size of the settings window, the charges menu and every\n' ..
        'tooltip. The wanted list itself has its own scale below.',
    overlays = {
        {
            label = 'List scale',
            id = 'wtdOverlay',
            cdata = Wanted.OverlayScale,
            min = 0.5, max = 3.0,
            tooltip = 'Size of the on-screen wanted list, independent of the menu.\n' ..
                'It already grows with your resolution; this is on top of that.',
            -- Drag end only: one re-bake.
            onCommit = function() app:requestScale() end,
        },
    },
    factors = {
        {label = 'Menu', value = scaleM.get},
        {label = 'List', value = function() return scaleM.auto() * Wanted.OverlayScale[0] end},
    },
    notes = {
        'Each scale bakes its own face; the list ignores the menu slider by design.',
        "The list's border, padding and alignment are on the Window tab.",
    },
}

-- The settings tabs: List, Expiry and Window from wanted.settings; Keybinds,
-- Interface and Updates are shared modules wired here (the entry holds the bind set and
-- the scales).
local TABS = {}
for _, tab in ipairs(settingsM.TABS) do TABS[#TABS + 1] = tab end
TABS[#TABS + 1] = {
    id = 'keys', label = 'Keybinds',
    draw = function() bindSet:render() end,
}
TABS[#TABS + 1] = {
    id = 'iface', label = 'Interface',
    draw = function()
        -- Re-pointed each frame: a config reset can swap the cdata.
        INTERFACE_OPTS.uiScale = Settings.uiScale
        INTERFACE_OPTS.overlays[1].cdata = Wanted.OverlayScale
        interfaceM.render(INTERFACE_OPTS)
    end,
}
TABS[#TABS + 1] = {
    id = 'upd', label = 'Updates',
    draw = function() updateUiM.tab(release) end,
}

-- Point the window specs back at the config's cdata after a reset: cjc REPLACES
-- an object when the type changed, and the registry holds Wanted.Pivot,
-- Wanted.BorderSize, Windows.positions.* and Windows.states.* directly.
local function rebindWindowConfig()
    if not windows then return end
    local overlay = windows:get('Wanted')
    if overlay then
        overlay.pos        = Windows.positions.Wanted
        overlay.open       = Windows.states.Wanted
        overlay.pivot      = Wanted.Pivot
        overlay.borderSize = Wanted.BorderSize
    end
    for name, key in pairs({Charges = 'Charges', ['Wanted Settings'] = 'Settings'}) do
        local e = windows:get(name)
        if e then
            e.pos  = Windows.positions[key]
            e.open = Windows.states[key]
        end
    end
end

-- Save / Reset to defaults / Close (akacross.style).
local settingsFooter = styleM.footer{
    save = function()
        cfg:save()
        notification.Notification(scriptName, "Settings saved.", "success", 5.0)
    end,
    reset = function()
        cfg:reset()
        bindSet:reset()   -- cjc cannot reset binds; the set restores its own
        settingsM.resync()   -- the scratch buffers still hold the old colours
        interfaceM.resync(Settings.uiScale) -- and so does the pending scale
        rebindWindowConfig() -- and the registry may hold replaced cdata
        -- Keep this window open (the reset closes states.Settings).
        Windows.states.Settings[0] = true
        app:requestScale()
        notification.Notification(scriptName, "Settings reset to defaults.", "warn", 6.0)
    end,
    close = function() Windows.states.Settings[0] = false end,
}

windows:add('Wanted Settings', {
    open = Windows.states.Settings,
    pos = Windows.positions.Settings,
    pivot = imgui.ImVec2(0.5, 0.5),
    size = imgui.ImVec2(SETTINGS_DESIGN.w, SETTINGS_DESIGN.h),
    flags = imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoTitleBar
        + imgui.WindowFlags.NoSavedSettings,
    borderSize = new.float(1),
    dragging = new.bool(true),
    titlebarHeight = new.int(30),
    overlay = new.bool(false),
    role = windowM.ROLE_WINDOW,
    allowCursor = new.bool(true),
    sizer = function(size)
        size.x = scaleM.i(SETTINGS_DESIGN.w)
        size.y = scaleM.i(SETTINGS_DESIGN.h)
        scaleM.clampToScreen(size, 0.92)
    end,
    draw = function()
        styleM.card(CARD)
        updateUiM.banner(release)

        styleM.tabBodies("##wtdTabs", "##wtdBody_", TABS, styleM.tabBodySize)

        settingsFooter()
    end,
})

-- The List tab names the server, and drops Refresh and APB where the list is
-- never asked for.
settingsM.setSourceRegistry(sources)

-- After anything that changes geometry behind the registry: the panel's tab
-- reset (OverlayScale: a re-bake) and the alignment combo (a reclamp).
settingsM.setSizeCallback(function() app:requestScale() end)
settingsM.resync()
buildScaledConstants()
scaleM.onRebuild(buildScaledConstants)   -- before app:start()'s buildSizes

-- Inside the frame, so measuring text is legal here and only here.
updateUiM.attach(release, app)
app:start{prepare = function() updateOverlay() end}

-- ---------------------------------------------------------------------------
-- Server messages
-- ---------------------------------------------------------------------------
-- One onServerMessage per Lua state: the wiring stays here; the handlers and
-- the /wanted refresher are lib/wanted/source/hrp.lua's (docs/WANTED_SOURCES.md).
function sampev.onServerMessage(color, text)
    -- Shared roleplay facts (SPLIT_RP.md A3), first: only observes, never
    -- suppresses.
    local key = rpM.feed(color, text)
    loginM.feedRp(key)
    if key == 'welcome' then
        wanted.lawyer[0], wanted.listReceived[0], wanted.lastUpdate[0] = false, false, 0
    end
    -- The reply to the login /stats this script sent: hidden through the gate
    -- only (scripts after us need its org line).
    if chatGate and loginM.ownStatsLine(text) and chatGate:hide(color, text) then return end

    -- A hidden or rewritten line still reaches every later script as sent; the
    -- gate applies it for the client only.
    local result = sources:feedMessage(color, text)
    if chatGate then return chatGate:route(color, text, result) end
    return result
end

-- What the player typed, for a source whose server state the same command
-- changes (a toggled panel). Never blocks it.
function sampev.onSendCommand(command)
    if command == '/stats' and not loginM.sendingStats() then loginM.manualStatsSent() end
    sources:feedCommand(command)
end

function sampev.onShowDialog() loginM.feedDialog() end
function sampev.onSendDialogResponse() loginM.dialogClosed() end
function sampev.onConnectionRejected() loginM.reset() end

-- Facts this state derives for itself rather than receiving (wanted.state).
function sampev.onShowTextDraw(id, data)
    stateM.feedTextDraw(data.text)
    -- For a textdraw source. A returned table EDITS the textdraw, so observers
    -- return nil (the command source has no feedTextDraw: nil).
    return sources:feedTextDraw(id, data)
end

function sampev.onTogglePlayerSpectating(state)
    stateM.feedSpectating(state)
end

-- ---------------------------------------------------------------------------
-- Keybinds
-- ---------------------------------------------------------------------------
local keyFunctions = {
    WantedList = function()
        Wanted.Enabled[0] = not Wanted.Enabled[0]
        formattedAddChatMessage(("Wanted list: {%06x}%s"):format(
            Wanted.Enabled[0] and clr_REALGREEN or clr_RED,
            Wanted.Enabled[0] and "on" or "off"))
    end,
    ChargesMenu = function()
        Windows.states.Charges[0] = not Windows.states.Charges[0]
    end,
}

-- Key capture for the Keybinds tab (consumed, so binding W does not also toggle
-- the list), and the focus changes wanted.state needs (WM_SETFOCUS 7,
-- WM_KILLFOCUS 8).
function onWindowMessage(msg, wparam, lparam)
    -- An armed rebind takes the key first (Escape cancels it).
    if bindSet:message(msg, wparam) then return end
    -- Escape closes the focused menu instead of opening the game's pause screen.
    if windowM.escapeKey(msg, wparam, lparam) then return end

    if msg == 7 then
        stateM.feedFocus(true)
    elseif msg == 8 then
        stateM.feedFocus(false)
    end
end

-- ---------------------------------------------------------------------------
-- Staleness: after a 600 s alt-tab every expiry ran unseen, so the list is
-- dropped.
-- ---------------------------------------------------------------------------
local PAUSE_STALE_AFTER = 600

local function dropStaleListAfterPause()
    local paused = stateM.pausedLength()
    if paused < PAUSE_STALE_AFTER then return end

    stateM.clearPausedLength()
    wantedM.clearWantedList()
    -- The SOURCE re-arms (call() is a no-op for a source without armRefresh, or
    -- no source).
    sources:call('armRefresh')
    formattedAddChatMessage(
        ("Wanted list cleared - you were paused for %s.")
            :format(formatTimeSeconds(paused)), clr_YELLOW)
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
function main()
    if not isSampLoaded() then return end
    -- the SA-MP API is SAMPFUNCS' (and it needs CLEO for its opcodes)
    if not isSampfuncsLoaded() then log.error('SAMPFUNCS (with CLEO) is required - not starting') return end
    while not isSampAvailable() do wait(100) end
    release:start()   -- the post-update notice, then the startup check when turned on


    -- /wanted prints the list to chat; with the overlay off it falls through to
    -- the server's own /wanted.
    cmdM.register("wanted", function()
        if not Wanted.Enabled[0] or not wanted.lawyer[0] then
            sampSendChat("/wanted")
            return
        end

        sampAddChatMessage("__________WANTED LIST__________", clr_ORANGE)
        if Wanted.List and #Wanted.List > 0 then
            for _, entry in ipairs(Wanted.List) do
                sampAddChatMessage(wantedM.formatWantedString(entry, false, false), clr_WHITE)
            end
        else
            sampAddChatMessage("No current wanted suspects.", clr_WHITE)
        end
        sampAddChatMessage("________________________________", clr_ORANGE)
    end)

    cmdM.register("wtd", function(params)
        params = (params or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
        local logArgs = params:match('^%s*[Ll][Oo][Gg]%f[%A]%s*(.-)%s*$')
        if logArgs then log.reply(logArgs, '/wtd log') return end
        if release:command(params) then return end   -- /wtd update
        if params == "charges" then
            Windows.states.Charges[0] = not Windows.states.Charges[0]
        elseif params == "list" then
            Wanted.Enabled[0] = not Wanted.Enabled[0]
            formattedAddChatMessage(("Wanted list: {%06x}%s"):format(
                Wanted.Enabled[0] and clr_REALGREEN or clr_RED,
                Wanted.Enabled[0] and "on" or "off"))
        elseif params == "help" then
            formattedAddChatMessage(("v%s - the LEO wanted list."):format(scriptVersion))
            formattedAddChatMessage("{6BB6E8}/wtd{FFFFFF} - settings window")
            formattedAddChatMessage("{6BB6E8}/wtd list{FFFFFF} - show or hide the overlay")
            formattedAddChatMessage("{6BB6E8}/wtd charges{FFFFFF} - the charges menu")
            formattedAddChatMessage("{6BB6E8}/wtd log{FFFFFF} - what wanted shows in chat")
        else
            Windows.states.Settings[0] = not Windows.states.Settings[0]
        end
    end)

    log.info("ready - /wanted, /wtd, /wtd list, /wtd charges, /wtd log, /wtd help")
    -- a config file the schema had to reset was backed up first; say where
    for _, note in ipairs(cfg:notes()) do formattedAddChatMessage(note, clr_YELLOW) end

    -- Login, /stats, claims, the source and config count in seconds: 20 times
    -- a second. Only the binds need every frame.
    local SLOW_EVERY, slowAt = 0.05, -math.huge
    while true do
        wait(0)
        bindSet:poll(keyFunctions)
        local now = os.clock()
        if now - slowAt >= SLOW_EVERY then
            slowAt = now
            claimSet:tick()   -- claims refresh every 2 s
            cfg:poll(getGameTimer())
            rpM.tick()   -- server detection, once a second until a profile is known
            if chatGate then chatGate:pump() end
            loginM.tick()
            stateM.tick()
            loginM.tickStats()
            wantedM.sweep()
            dropStaleListAfterPause()
            sources:tick(now)
        end
    end
end

-- ---------------------------------------------------------------------------
-- Teardown
-- ---------------------------------------------------------------------------
function onScriptTerminate(scr, quitGame)
    if scr ~= thisScriptRef then return end
    -- Close the exit gate first.
    terminating = true
    pcall(cmdM.release, quitGame)   -- our chat commands; none while the game quits
    -- Pending settings only (the suspect list is never persisted), on a quit
    -- too: file I/O, staged with a .bak.
    pcall(function() cfg:flush() end)
    claimSet:shutdown()
end

-- A superseding or superseded script appearing/leaving changes who owns what.
function onScriptLoad() claimSet:loaded() end   -- another script came up: look now

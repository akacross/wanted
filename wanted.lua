script_name("wanted")
script_description("Live wanted list for LEO. Reads Horizon's /wanted listing or Paraiso's wanted textdraw, and draws either as one overlay.")
script_version("0.2.3")
script_authors("akacross")
script_url("https://akacross.net/")

--[[
    wanted - the LEO wanted list, extracted from autobind (SPLIT_RP.md B3).

    Scaffolded from driving.lua, which is the template the previous two
    extractions settled on: self-heal, akacross.deps, a namespaced config set,
    akacross.window, and an owns() predicate over akacross.claims.

    WHAT MAKES THIS ONE DIFFERENT FROM DRIVING AND FASTMAP
    ------------------------------------------------------
    Those were overlays. They read the game and drew on it. This one lives on
    the CHAT STREAM, and that brings two problems neither of them had:

    1. It has to derive facts autobind used to hand it as globals - am I
       muted, am I a lawyer, am I AFK, is the game focused. Solved by
       akacross.rp (mute + identity, SPLIT_RP.md A3) and wanted.state (the
       player-state facts, new here).

    2. It has to SEND. sampSendChat('/wanted') on a timer is a chat line every
       eight seconds, and two copies sending it is a double refresh and a
       mute. That is what the `wanted.refresh` claim below is for. Note this
       is a stronger requirement than driving's: a duplicated gearbox tick was
       a fight over a pointer, but a duplicated chat send is visible to the
       whole server.

    COEXISTENCE. autobind still owns its copy - nothing has been deleted from
    it yet, per the rule that has held for every extraction here: the old
    implementation stays until the new one is confirmed running in game. While
    both are loaded, this script supersedes autobind for `wanted.refresh` and
    `wanted.render`, so autobind goes quiet with no flag to remember to flip
    back, and unloading this hands the feature straight back.

    Settings live in config/wanted/.
]]

local thisScriptRef = thisScript()
local scriptName    = thisScriptRef.name
local scriptVersion = thisScriptRef.version

-- Exit gate. Set true in onScriptTerminate so the OnFrame draw callback stops
-- before the D3D teardown. docs/CRASH_ANALYSIS.md step 0 (the #7/#8/#9 family):
-- the fault fires on a plain /q quit, drawing into a device that is being
-- released, so a renderer that keeps running through teardown is the exposure.
-- carbCrosshair.lua:824 is the reference implementation.
local terminating = false
local shortName     = "wtd"

-- ---------------------------------------------------------------------------
-- Dependencies
-- ---------------------------------------------------------------------------
local DEPENDENCIES = {
    {name = 'moonloader',         var = 'moonloader'},
    {name = 'ffi',                var = 'ffi'},
    {name = 'bit',                var = 'bit'},
    {name = 'mimgui',             var = 'imgui'},
    {name = 'game.keys',          var = 'gkeys'},
    {name = 'samp.events',        var = 'sampev'},
    {name = 'akacross.colors',    var = 'colors'},     -- clr_* globals (a load side effect)
    {name = 'akacross.functions', var = 'extra_funcs'},
    {name = 'akacross.scale',     var = 'scaleM'},
    {name = 'akacross.config',    var = 'configM'},
    {name = 'akacross.window',    var = 'windowM'},
    {name = 'akacross.cursor',    var = 'cursorM'},
    {name = 'akacross.keybinds',  var = 'keybindsM'},
    {name = 'akacross.imgui_funcs', var = 'imgui_funcs'},
    {name = 'akacross.interface', var = 'interfaceM'}, -- the shared UI-scale tab
    {name = 'akacross.source',    var = 'sourceM'},    -- the acquisition registry
    -- Declared but NOT bound to a local: wanted.state requires it directly for
    -- strip(), and the prp source will use the rest of it. Listing it here
    -- anyway means a missing lib\akacross\textdraw.lua is reported by name at
    -- startup instead of blowing up inside another module. Same reason
    -- reports.lua lists vkeys.
    {name = 'akacross.textdraw'},
    {name = 'akacross.rp',        var = 'rpM'},        -- mute + identity, derived locally
    {name = 'akacross.claims',    var = 'claimsM', required = false},
    {name = 'wanted.ui',          var = 'uiM'},
    {name = 'wanted.state',       var = 'stateM'},
    {name = 'wanted.wanted',      var = 'wantedM'},
    {name = 'wanted.charges',     var = 'chargesM'},
    {name = 'wanted.settings',    var = 'settingsM'},
    -- acquisition, per server. Phase 2 turns this into a registry selected by
    -- rp.profileId(); today there is one and it is required by name.
    {name = 'wanted.source.hrp',  var = 'sourceHrpM'},
    {name = 'wanted.source.prp',  var = 'sourcePrpM'},
}

--[[
    Self-heal: the files this mod ships, and where to refetch them. Same
    contract as driving's - a plain path list checked BEFORE anything is
    required, using nothing but MoonLoader natives, because the point is to
    repair the very files require() is about to look for.

    Third-party libraries (mimgui, vkeys, game.keys, samp.events, fAwesome)
    are excluded: not ours to redistribute, and a missing one is a broken
    install rather than a missing update.
]]
local LIB_URL = 'https://gitlab.com/akacross/wanted/-/raw/main/lib/'
local OWN_FILES = {
    'akacross/claims.lua', 'akacross/colors.lua', 'akacross/config.lua',
    'akacross/cursor.lua', 'akacross/deps.lua', 'akacross/hash.lua', 'akacross/functions.lua',
    'akacross/imgui_funcs.lua', 'akacross/interface.lua', 'akacross/keybinds.lua',
    'akacross/rp.lua', 'akacross/scale.lua', 'akacross/source.lua',
    'akacross/style.lua', 'akacross/textdraw.lua', 'akacross/ui.lua',
    'akacross/window.lua',
    'wanted/charges.lua', 'wanted/settings.lua', 'wanted/state.lua',
    'wanted/ui.lua', 'wanted/wanted.lua',
    'wanted/source/hrp.lua', 'wanted/source/prp.lua',
}

-- BOOTSTRAP: fetch the healer itself, if the healer is what is missing.
-- deps.selfHeal repairs lib/, and it lives in lib/akacross/deps.lua, so it is
-- the one file it cannot restore - and it is exactly the file a partial
-- extraction drops. Twelve lines of natives, then reload. This is the only
-- part that cannot be shared, because it is what makes the shared thing
-- loadable. See lib/akacross/deps.lua.
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end
    local path = getWorkingDirectory() .. '\\lib\\akacross\\deps.lua'
    local probe = io.open(path, 'rb')
    local text = probe and probe:read('*a') or ''
    if probe then probe:close() end
    -- Present AND able to resolve release manifests (deps 0.5.0 `sync`). An
    -- older copy is replaced at most once per script version: the marker stops
    -- a branch still serving the old file from being refetched every launch.
    if text:find('function deps.sync', 1, true) then return false end
    if #text > 0 then
        local markerDir = getWorkingDirectory() .. '\\config\\wanted'
        local mf = io.open(markerDir .. '\\.depsboot', 'rb')
        local seen = mf and mf:read('*a')
        if mf then mf:close() end
        if seen == scriptVersion then return false end
        createDirectory(markerDir)
        mf = io.open(markerDir .. '\\.depsboot', 'wb')
        if mf then mf:write(scriptVersion); mf:close() end
    end

    print('[' .. shortName:upper() .. '] lib/akacross/deps.lua is ' .. (#text > 0 and 'too old' or 'missing') .. ' - fetching it, then repairing the rest')
    createDirectory(getWorkingDirectory() .. '\\lib')
    createDirectory(getWorkingDirectory() .. '\\lib\\akacross')
    local staging = path .. '.new'
    os.remove(staging)
    downloadUrlToFile(LIB_URL .. 'akacross/deps.lua', staging, function(_, status)
        -- Reload rather than continue: everything below this point has already
        -- decided what deps is.
        if status == 6 then
            lua_thread.create(function()
                wait(750)   -- settle: status 6 fires before the handle closes
                if not loadfile(staging) then os.remove(staging) return end
                os.remove(path)
                if not os.rename(staging, path) then
                    -- Wine/Windows: rename fails while any handle is open
                    local src = io.open(staging, 'rb')
                    local dst = src and io.open(path, 'wb')
                    if dst then dst:write(src:read('*a')); dst:close() end
                    if src then src:close() end
                    os.remove(staging)
                end
                thisScriptRef:reload()
            end)
        end
    end)
    return true
end

if bootstrapDeps() then
    function main() wait(-1) end
    return
end

--[[
    SELF-HEAL, through akacross.deps.

    This was ~90 lines here, and the same ~90 lines in four other entries. The
    implementation is deps.selfHeal now; what stays is the only part that was
    ever per-mod - which files, from where, and where to put the loop-guard
    marker.

    SOFT-REQUIRED, and it has to be: deps.lua is itself one of the files a
    broken install may be missing, so a healer that cannot be loaded simply
    does not run. That is the honest answer rather than a fallback copy, which
    is what the five copies were.
]]
local function selfHeal()
    local okHeal, healer = pcall(require, 'akacross.deps')
    if not (okHeal and type(healer) == 'table') then return false end
    --[[
        deps 0.5.0 resolves this release's manifest (lib/wanted/manifest.lua)
        against every other installed mod's: missing, stale and incompatible
        libraries are repaired, and a library another mod needs older is left
        alone. It falls back to the missing-files-only heal below when no
        manifest for this version can be had (a working copy).
    ]]
    if healer.sync then
        return healer.sync{
            label        = shortName:upper(),
            mod          = 'wanted',
            version      = scriptVersion,
            manifestUrls = {
                'https://gitlab.com/akacross/wanted/-/raw/main/lib/wanted/manifest.lua',
                'https://gitlab.com/akacross/wanted/-/raw/v' .. scriptVersion .. '/lib/wanted/manifest.lua',
            },
            files        = OWN_FILES,
            baseUrl      = LIB_URL,
            markerDir    = getWorkingDirectory() .. '\\config\\wanted',
            reinstallUrl = 'https://gitlab.com/akacross/wanted/-/releases',
            reload       = function() thisScriptRef:reload() end,
        }
    end
    if not healer.selfHeal then return false end
    return healer.selfHeal{
        label        = shortName:upper(),
        files        = OWN_FILES,
        baseUrl      = LIB_URL,
        markerDir    = getWorkingDirectory() .. '\\config\\wanted',
        reinstallUrl = 'https://gitlab.com/akacross/wanted/-/releases',
        reload       = function() thisScriptRef:reload() end,
    }
end
if selfHeal() then
    function main() wait(-1) end
    return
end

-- akacross.deps is OPTIONAL: deleting lib/akacross/deps.lua must never stop a
-- script loading (docs/SHARED_RUNTIME.md).
local modules, depReport
local okDeps, deps = pcall(require, 'akacross.deps')
if okDeps and type(deps) == 'table' and deps.load then
    modules, depReport = deps.load(DEPENDENCIES, {label = shortName:upper()})
else
    modules, depReport = {}, {ok = true, missing = {}}
    for _, dep in ipairs(DEPENDENCIES) do
        local ok, result = pcall(require, dep.name)
        if ok and result then
            modules[dep.var] = result
        elseif dep.required ~= false then
            depReport.ok = false
            depReport.missing[#depReport.missing + 1] = dep.name
        end
    end
    if not depReport.ok then
        print(("[%s] cannot start - missing required module(s): %s")
            :format(shortName:upper(), table.concat(depReport.missing, ", ")))
    end
end
if not depReport.ok then return end

local imgui       = modules.imgui
local sampev      = modules.sampev
local scaleM      = modules.scaleM
local configM     = modules.configM
local windowM     = modules.windowM
local cursorM     = modules.cursorM
local keybindsM   = modules.keybindsM
local imgui_funcs = modules.imgui_funcs
local interfaceM  = modules.interfaceM
local sourceM     = modules.sourceM
local uiM         = modules.uiM
local rpM         = modules.rpM
local claimsM     = modules.claimsM
local stateM      = modules.stateM
local wantedM     = modules.wantedM
local chargesM    = modules.chargesM
local settingsM   = modules.settingsM
local sourceHrpM  = modules.sourceHrpM
local sourcePrpM  = modules.sourcePrpM

local new = imgui.new

--[[
    THE ACCENT, AND THE TITLE BAR FILL - the whole theme change for this mod.

    akacross.style 0.5.0 takes the accent pair as parameters, and deriveAccentColors
    pushes it through the section headings, the card edge and title, the
    checkmarks, the slider grabs, the tab highlights and the registry's default
    title bar. The metrics, the greys and the rounding stay the shared theme's,
    so this mod keeps tracking that file rather than drifting from a copy. There
    is no palette here.

    TWO COLOURS, BECAUSE THERE ARE TWO JOBS. ACCENT is the LIVE mark - check
    marks, slider grabs, the section headings, the card edge - and it is meant
    to be bright, because those are small. ACCENT_DIM is the RESTING FILL:
    tabs, headers, hover states, borders, separators. Those are large areas,
    and painting them at full accent turns a selected tab into a solid bar of
    pure colour with the label sitting on top of it. #1C6E78 is autofps's own
    dim half of the same pair, so this is that palette rather than a guess.

    style.apply takes both (0.5.0); pass one and it behaves like 0.4.0, pass
    none and the shared purple pair is unchanged.

    {r,g,b} floats: that is what style.toAccent takes (it also accepts an ImVec4
    out of a colour picker, which is how autobind feeds it a user setting). A
    hex integer is silently ignored and the shared purple comes back. Each mod
    declares its own pair rather than reading one from akacross.style, because
    autobind's accent is a USER SETTING - the shared module owns the role split,
    not the hue.

    TITLEBAR_FILL is the second argument. window 0.3.0's default onTitleBar lets
    the bar fill default to the ACTIVE ACCENT, which renders as a solid cyan
    strip; the look this matches puts the dark panel colour there and keeps the
    accent for things that are actually live.
]]
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78
local TITLEBAR_FILL = imgui.ImVec4(0x1A / 255, 0x20 / 255, 0x29 / 255, 1.0)  -- #1A2029

-- akacross.functions does setfenv(1, extra_funcs), so everything that LOOKS
-- like a global definition in that file (keycheck, PressTypes, formatTimeSeconds,
-- string:upperFirst, ...) actually lands on the module table. Requiring it is
-- not enough; this call publishes the helpers into _G. Without it `keycheck` is
-- nil and the keybind poll dies on the first press.
require('akacross.functions').install_globals()

-- ---------------------------------------------------------------------------
-- Chat helper
-- ---------------------------------------------------------------------------
--[[
    The chat tag.

    `formattedAddChatMessage` used to be written out here, and identically in
    four other entries - the shared runtime owns it now (akacross.functions).
    All this does is tell it which name to print.
]]
setChatTag(scriptName)

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------
--[[
    Read at call time by the modules as globals, exactly as they were under
    autobind - which is why lib/wanted/wanted.lua moved across essentially
    untouched. Same keys and the same defaults, so autobind's wanted.json
    loads here unchanged.

    Values stay cdata because that is what carbJsonConfig persists and rebuilds
    ({"cdata","<ctype>",[value]}); a plain-value table would have it construct
    cdata INTO the table, and a cdata `false` is truthy.
]]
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
    --[[
        The overlay's own size multiplier, independent of Settings.uiScale on
        purpose. The settings window is a menu you lean into; the list is read
        at a glance from across the screen, and the two want different sizes.

        Like driving's Speedo.Scale and reports' Reports.OverlayScale, it rides
        the RESOLUTION factor (scaleM.auto) and never the UI-scale slider, so
        making the menu bigger does not drag the list up with it.
    ]]
    OverlayScale = new.float[1](1.0),
    --[[
        Hide the server's own wanted panel where there is one, since this mod
        draws the same list. Paraiso only - Horizon puts its listing in chat,
        which the handlers already suppress.

        Restorable: switching this off puts the panel back on the next sweep
        rather than waiting for the server to redraw it, which is why the
        source blanks those textdraws instead of dropping their RPCs.
    ]]
    HidePanel = new.bool(true),
    --[[
        Fold the APB reporter into the report. The server sends a charge as two
        lines - "HQ: All units APB - Reporter: X" then "HQ: Suspect: Y - Crime:
        Z" - and an arrest likewise. On, the first line is held and merged into
        the second, so one line names both parties instead of two.

        These were `Faction.hideChargeReporter` / `hideArrestReporter` in
        autobind, driven by /hidechargereporter and /hidearrestreporter. Their
        only readers were the APB handlers, so they came here with them rather
        than being left behind as toggles nothing consults. Migrated in
        migrateFromAutobind() below, so the setting survives the move.
    ]]
    HideChargeReporter = new.bool(false),
    HideArrestReporter = new.bool(false),
    Expiry = {
        disconnected = new.float[1](10.0),
        lawyerd = new.float[1](10.0),
        processed = new.float[1](10.0),
        cleared = new.float[1](10.0)
    }
}

-- Persisted but inert: nothing populates it. See lib/wanted/charges.lua for
-- the full finding - it was inert in autobind too. Carried so the file keeps
-- loading and the feature has somewhere to land when it is finished.
Charges = {
    List = {}
}

--[[
    The runtime table, distinct from the `Wanted` config above and deliberately
    lowercase - autobind carried the same pair and the shadowing hazard is
    real, so the naming is kept identical rather than "improved".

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
        -- not persisted open: a settings window that reopens itself every
        -- launch is a nuisance, and it is one command away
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

-- Captured before any config machinery has touched the table: the clear hook
-- empties these lists before cjc snapshots them, so cjc's own "default" for a
-- bind is no keys at all. See akacross.keybinds.
local KEYBIND_DEFAULTS = keybindsM.captureDefaults(Keybinds)
local function restoreDefaultKeybinds()
    keybindsM.restoreDefaults(Keybinds, KEYBIND_DEFAULTS)
end

-- ---------------------------------------------------------------------------
-- Config migration: autobind -> wanted
-- ---------------------------------------------------------------------------
--[[
    Adopt the user's tuned wanted settings on first run instead of handing them
    defaults. COPY, never move: autobind still reads its own copy until the
    feature is deleted from it, and a user who unloads this mod must find their
    old settings intact.

    Idempotent by construction - it only ever writes a file that does not
    exist, so a second run is a no-op and this can never clobber settings
    changed on this side since.

    Window position is deliberately NOT migrated. autobind stores it inside
    config/autobind/windows.json alongside seven other windows, so taking it
    would mean per-key surgery on a file another script is actively writing.
    The list re-anchors itself from the pivot on first draw; that is a
    one-time reposition against a data-loss risk.
]]
local function migrateFromAutobind()
    local wd = getWorkingDirectory()
    local from = wd .. '\\config\\autobind\\'
    local to = wd .. '\\config\\wanted\\'
    for _, name in ipairs({'wanted.json', 'charges.json'}) do
        local dst = to .. name
        local probe = io.open(dst, 'r')
        if probe then
            probe:close()
        else
            local src = io.open(from .. name, 'rb')
            if src then
                local body = src:read('*a')
                src:close()
                if body and #body > 0 then
                    local out = io.open(dst, 'wb')
                    if out then
                        out:write(body)
                        out:close()
                        print(("[%s] migrated %s from autobind"):format(shortName:upper(), name))
                    end
                end
            end
        end
    end
end

--[[
    The two APB reporter toggles were `Faction.hideChargeReporter` and
    `hideArrestReporter`, so they live inside autobind's faction.json next to
    a dozen keys that are still autobind's. A whole-file copy is therefore
    wrong here; these two values have to be lifted out on their own.

    Read-only, and text-only. cjc writes each key as a three-element array -
    the string "cdata", the ctype "bool [1]", and a one-element array holding
    the value - so the value is the first true/false after the key name, which
    a pattern can take without pulling in a JSON parser to read two booleans.
    autobind's file is only ever read, never written.

    Runs AFTER cfg:load(), unlike the file copies, and this ordering matters.
    cjc snapshots the config table on its first load to implement reset, so a
    table mutated BEFORE load() bakes the mutation in as its permanent factory
    default - "Reset to defaults" would then restore the migrated value instead
    of `false`. Applying it after load leaves cjc's defaults pristine and makes
    the migrated value an ordinary live setting.

    Gated on first run only (no wanted.json of ours before we started), so a
    value the user has since changed on this side is never overwritten.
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
            print(("[%s] migrated %s from autobind (%s)")
                :format(shortName:upper(), key, value))
        end
    end
end

-- register() must see the defaults: cjc snapshots them for reset on first load
local cfg = configM.open('wanted')
    :register('wanted', Wanted, {
        -- Wanted.List is live runtime data, not settings. cjc would otherwise
        -- merge a stale suspect list out of the file on load and then persist
        -- whoever happened to be wanted at exit.
        clear = function(t) t.List = {} end
    })
    :register('charges', Charges, {clear = function(t) t.List = {} end})
    :register('settings', Settings)
    :register('windows', Windows)
    :register('keybinds', Keybinds, {
        -- Lists must replace, not merge, or a rebound key accumulates - but
        -- clear ONLY the binds the file will restore, or a bind added in a
        -- later version loads with no keys at all.
        clear = function(t, raw)
            for name, bind in pairs(t) do
                if type(bind) == 'table' and raw:find('"' .. name .. '"', 1, true) then
                    bind.Keys, bind.Types = {}, {}
                end
            end
        end
    })

-- "Is this our first run?" must be answered BEFORE migrateFromAutobind, which
-- creates the very file being probed for.
local firstRun
do
    local probe = io.open(getWorkingDirectory() .. '\\config\\wanted\\wanted.json', 'r')
    firstRun = probe == nil
    if probe then probe:close() end
end

-- must run after open() has created config/wanted/ and before load()
migrateFromAutobind()
cfg:load()

-- After load, so cjc's captured defaults stay pristine. See the note on
-- migrateReporterToggles.
if firstRun then
    migrateReporterToggles()
    cfg:save('wanted')
end

-- A suspect list is never restored from disk (see the clear hook), and the
-- settings window is never restored open.
Wanted.List = {}
Windows.states.Settings[0] = false

if keybindsM.noneBound(Keybinds) then
    restoreDefaultKeybinds()
    cfg:save('keybinds')
end

-- ---------------------------------------------------------------------------
-- Ownership
-- ---------------------------------------------------------------------------
--[[
    Declared before anything is driven, so autobind's copy stands down on its
    next check rather than fighting us for a frame.

    Two claims, because the two halves fail differently:

      wanted.refresh  who sends /wanted. A duplicate here is a doubled chat
                      line and a probable mute - the one that MUST arbitrate.
      wanted.render   who draws the overlay. A duplicate is two lists stacked
                      on the same pixels: ugly, not harmful.

    Splitting them means a user who wants autobind's rendering and this
    script's parsing (or the reverse, during verification) gets a coherent
    result either way.
]]
local function owns(what)
    if not claimsM then return true end
    return claimsM.owns(what)
end

if claimsM then
    claimsM.setup{script = scriptName, supersedes = {'autobind'}}
    claimsM.claim('wanted.refresh', 'wanted.render')
    local taken = claimsM.deferring('wanted.refresh')
    if taken then
        print(("[%s] %s owns wanted.refresh; standing down"):format(shortName:upper(), taken))
    end
end

-- Shared roleplay facts. `script` is what claims uses to arbitrate the /stats
-- request: this mod parses the reply for lawyer status but does not need to be
-- the one that asks.
rpM.setup{script = scriptName, claims = claimsM}

--[[
    Server detection, and it is not optional here.

    No profile is passed above, so akacross.rp starts on its hrp fallback. On
    any other server that fallback's welcome pattern never matches, so /stats
    is never asked for, the org line is never parsed, and onIdentity below
    never fires - which means `wanted.lawyer[0]` stays false and the overlay's
    lawyer gate never opens. The list would simply never appear, with nothing
    in chat or the log to say why.

    RETRIED, not called once: sampGetCurrentServerName() is empty until the
    connection completes, and a single attempt at load would leave the default
    profile in place for the whole session - indistinguishable from having no
    detection at all. attach() returns nil until it has a real answer, so this
    just keeps asking.

    Guarded on the API existing: akacross.rp gained detection in 0.2.0 and an
    install carrying an older copy must still load and run, just without it.
]]
local DETECT_RETRY = 1.0
local lastDetect = 0

local function detectServer()
    if not (rpM.attach and rpM.detected) or rpM.detected() then return end
    local now = os.clock()
    if (now - lastDetect) < DETECT_RETRY then return end
    lastDetect = now

    local profile = rpM.attach()
    if profile then
        print(("[%s] server: %s (%s)"):format(shortName:upper(), profile.name, profile.id))
    end
end

--[[
    Seed the lawyer flag from the org line as well as from the two explicit
    chat lines below. autobind sets `wanted.lawyer` in three places - the
    "You are now a Lawyer" line, the "You're not a Lawyer / Cop / FBI!"
    rejection, and the /stats org line where any faction member counts. Only
    the first two are wanted-specific handlers; the third is exactly what
    akacross.rp already derives, so take it from there rather than re-parsing.
]]
rpM.onIdentity(function(me)
    wanted.lawyer[0] = me.lawyer and true or false
end)

-- The overlay's AFK/spectating text: injected rather than required, so the
-- list logic stays testable without a game.
wantedM.bindState(stateM.afk, stateM.spectating)

-- ---------------------------------------------------------------------------
-- The acquisition source
-- ---------------------------------------------------------------------------
--[[
    HOW THIS CLIENT LEARNS WHO IS WANTED - the one server-specific part of the
    mod, behind a seam. Horizon answers /wanted in chat; Paraiso has no such
    command and puts the data in a textdraw (docs/WANTED_SOURCES.md).

    PHASE 2 REPLACES THIS ASSIGNMENT, and nothing else: a registry picks the
    source from rp.profileId(). Every call site below is already in its final
    shape, which is the point of doing the move first.

    Everything the guard chain needs is injected rather than reached for. Each
    fact names where it comes from, and none of them is the source's to derive:

      owns            akacross.claims - only one script may send this
      muted           akacross.rp     - from the server's mute line
      afk/focused/... wanted.state    - from window messages and textdraws
      gamestate/send  natives
]]
sourceHrpM.setup{
    owns           = owns,
    muted          = rpM.muted,
    afk            = stateM.afk,
    spectating     = stateM.spectating,
    focused        = stateM.focused,
    loadingObjects = stateM.loadingObjects,
    gamestate      = sampGetGamestate,
    send           = sampSendChat,
    log            = print,
}

--[[
    Paraiso's panel is a toggle, not a listing: this source sends the command
    ONCE to open the display and then only reads it. The guards it needs are a
    subset of Horizon's, because it does not spend a chat line periodically.
]]
sourcePrpM.setup{
    owns      = owns,
    muted     = rpM.muted,
    lawyer    = function() return wanted.lawyer[0] end,
    gamestate = sampGetGamestate,
    send      = sampSendChat,
    log       = print,
}

local sources = sourceM.new{label = shortName:upper()}
sources:register(sourceHrpM)
sources:register(sourcePrpM)

--[[
    Selection follows the server, and the initial call is not redundant:
    rp.profileId() is 'hrp' before detection because that is the default
    profile, so the mod behaves exactly as it did on Horizon from the first
    frame, and onProfile only ever has to correct that.

    A server with no source registered goes INERT rather than falling back to
    whichever one happens to exist - running Horizon's source on Paraiso would
    send a /wanted on a timer, which there does not refresh anything, it flips
    the display on and off every eight seconds.
]]
sources:selectFor(rpM.profileId())
if rpM.onProfile then
    rpM.onProfile(function(profile) sources:selectFor(profile.id) end)
end

-- ---------------------------------------------------------------------------
-- Fonts
-- ---------------------------------------------------------------------------
--[[
    THREE faces from one file, baked at sizes that come from TWO different
    scales, because the two surfaces are read differently:

      menu     the settings window, its popups and tooltips. Follows the shared
               UI-scale slider (scaleM.font -> the full factor).
      overlay  the wanted list itself. Follows the RESOLUTION factor times
               Wanted.OverlayScale, never the slider - see the config note.
      xsmall   the refresh checkmark, so it tucks into the list's top-right
               corner without setting the line height. Sized off the overlay
               face, at the same 8:14 ratio it had when both were baked from
               the slider, so the tick grows with the list it sits in.

    Baked, not stretched: FontGlobalScale resizes every face at once, which is
    the thing being separated here.

    ORDER IS LOAD-BEARING, so this is a list and not the `pairs(fontData)` loop
    it replaces. ImGui draws with Fonts[0] whenever nothing is pushed - that is
    the settings window, every combo popup and every tooltip - and Fonts[0] is
    simply whichever face was added first. Under pairs() that was whichever one
    the hash order happened to yield, so a build could come up with the whole
    menu rendering in the 8px tick face.
]]
local UI_FONT_PX   = 14.0
local TICK_RATIO   = 8.0 / 14.0

fontData = {
    menu    = {size = new.float(scaleM.font(UI_FONT_PX)), ptr = nil},
    overlay = {size = new.float(scaleM.font(UI_FONT_PX)), ptr = nil},
    xsmall  = {size = new.float(scaleM.font(UI_FONT_PX * TICK_RATIO)), ptr = nil},
}
local FONT_ORDER = {'menu', 'overlay', 'xsmall'}

--- The overlay's pixel size: the resolution factor (so it grows on a bigger
--- display like everything else) times its own multiplier, with the same
--- readability floor scaleM.font applies. Never the UI-scale slider.
local function overlayFontPx()
    return math.max(8, UI_FONT_PX * scaleM.auto() * Wanted.OverlayScale[0])
end

--- Push the three faces' pixel sizes for the current scales.
local function measureFonts()
    fontData.menu.size[0]    = scaleM.font(UI_FONT_PX)
    fontData.overlay.size[0] = overlayFontPx()
    fontData.xsmall.size[0]  = math.max(8, overlayFontPx() * TICK_RATIO)
end

local fontPaths = {
    getWorkingDirectory() .. '\\resource\\fonts\\SamsungSans-Medium.ttf',
    getFolderPath(0x14) .. '\\trebucbd.ttf', -- CSIDL_FONTS, autobind's fallback
}
local fontDefaultPath, fontBakedFactor
local fontRebuildDisabled = false

--[[
    Merge the Font Awesome glyphs into the atlas, immediately after the text
    face they belong beside.

    THIS IS NOT OPTIONAL DECORATION. The fAwesome table gives codepoints; the
    glyphs live in fa-solid-900.ttf, and ImGui draws its fallback character -
    '?' - for any codepoint with no glyph behind it. Skipping this merge is
    what filled the first in-game wanted list with question marks instead of
    stars.

    MergeMode folds the icon ranges into the font that was added last, so this
    must be called after each AddFontFromFileTTF, at that font's size, every
    time the atlas is built - both here and in the initial bake below.
]]
local function mergeIconFont(sizePx)
    if not uiM.available then return end
    imgui_funcs.loadFontIcons(true, sizePx, uiM.minRange, uiM.maxRange, uiM.iconFont)
end

-- Forward declaration: commitUIScale rebuilds the window sizes and is defined
-- before the registry exists. Without this it resolves `windows` as a nil
-- global and silently skips the resize.
local windows

--[[
    Re-bake the atlas at the current factor so text is crisp rather than a
    stretched 1.0x bake. Ordering matters: release the D3D texture BEFORE
    building the new one, because re-creating without releasing crashes the DX9
    backend.

    MUST run on the render thread - only ever called from the OnFrame
    before-frame hook via uiScaleDirty. Calling it from a lua_thread crashes
    the game.
]]
--- Add the three faces, in order, with the icons merged beside each. Assumes
--- the atlas has just been cleared: it appends, it does not replace.
local function bakeFonts()
    local fonts = imgui.GetIO().Fonts
    measureFonts()
    for _, key in ipairs(FONT_ORDER) do
        local f = fontData[key]
        if fontDefaultPath then
            f.ptr = fonts:AddFontFromFileTTF(fontDefaultPath, f.size[0])
        else
            f.ptr = fonts:AddFontDefault()
        end
        mergeIconFont(f.size[0])
    end
end

local function rebuildFontAtlas()
    if fontRebuildDisabled then
        if fontBakedFactor then
            imgui.GetIO().FontGlobalScale = scaleM.get() / fontBakedFactor
        end
        return
    end
    local ok, err = pcall(function()
        imgui.InvalidateFontsTexture()
        imgui.GetIO().Fonts:Clear()
        bakeFonts()
        imgui.CreateFontsTexture()
    end)
    if ok then
        fontBakedFactor = scaleM.get()
        imgui.GetIO().FontGlobalScale = 1.0 -- baked at the exact factor: crisp
    else
        fontRebuildDisabled = true
        if fontBakedFactor then
            imgui.GetIO().FontGlobalScale = scaleM.get() / fontBakedFactor
        end
        print(("[%s] font atlas rebuild failed, fell back to FontGlobalScale: %s")
            :format(shortName:upper(), tostring(err)))
    end
end

local function buildScaledConstants()
    settingsM.buildScaledConstants()
    chargesM.buildScaledConstants(imgui.ImVec2(scaleM.i(575), scaleM.i(420)))
end

uiScaleDirty = false
function commitUIScale()
    scaleM.recompute(Settings.uiScale[0])
    rebuildFontAtlas()
    pcall(function() require('akacross.style').apply(ACCENT, ACCENT_DIM) end)
    buildScaledConstants()
    if windows then windows:buildSizes() end
end

imgui.OnInitialize(function()
    imgui.GetIO().IniFilename = nil

    -- Seed the scale, fold in the OS DPI, THEN record what the atlas is about
    -- to bake at. Order matters: the bake below reads the factor AFTER the DPI
    -- fold, so recording fontBakedFactor first would apply DPI twice - once in
    -- the baked pixel size and again in FontGlobalScale.
    scaleM.recompute(Settings.uiScale[0])
    local okDpi, d = pcall(function() return imgui.GetDpiScale() end)
    scaleM.setDpi(okDpi and d or 1.0)
    fontBakedFactor = scaleM.get()
    -- Explicit, not inherited: mimgui's own init sets FontGlobalScale to the
    -- DPI scale under scaling modes 1 and 2.
    imgui.GetIO().FontGlobalScale = 1.0

    for _, path in ipairs(fontPaths) do
        if doesFileExist(path) then fontDefaultPath = path break end
    end
    if not fontDefaultPath then
        print(("[%s] no usable font found; the list will draw with the default face")
            :format(shortName:upper()))
    end

    --[[
        A full REBUILD, not an append, and that is the point.

        mimgui has already added trebucbd@14 as font #1 by the time script
        initialisers run (lib/mimgui/init.lua), and ImGui draws with Fonts[0].
        Appending our faces here therefore left every menu rendering in
        mimgui's font at mimgui's size - and only the windows that PUSH a face
        (the overlay) ever looked right, which is also why the boot state and
        the post-Apply state could disagree.

        Clearing first makes `menu` - with the icons merged into it - font #0
        at boot, so boot looks exactly like every rebuild after it.
    ]]
    rebuildFontAtlas()

    if not uiM.available then
        print(("[%s] icons unavailable - %s; the list will use plain text")
            :format(shortName:upper(), uiM.unavailableReason() or 'unknown reason'))
    end

    require('akacross.style').apply(ACCENT, ACCENT_DIM)
end)

local mousePos = imgui.ImVec2(0, 0)
local noBackground = imgui.ImVec4(0, 0, 0, 0)
local overlayMinSize = imgui.ImVec2(0, 0)

windows = windowM.new{
    screenRes = screenRes,
    mousePos = mousePos,
    -- The registry's own bar, with the fill passed in - see TITLEBAR_FILL above.
    -- Overlays never reach this: the registry only calls the hook for windows
    -- whose `overlay` flag is false.
    onTitleBar = function(name, title)
        local e = windows and windows:get(name)
        if not e then return end
        local h = e.titlebarHeight and e.titlebarHeight[0]
        require('akacross.style').titleBar{
            title = title,
            color = TITLEBAR_FILL,
            -- the number the drag zone uses, so what you can see and what you
            -- can grab stay one rectangle
            scaledHeight = (h and h > 0) and h or nil,
            onClose = function() e.open[0] = false end,
        }
    end,
}

-- ---------------------------------------------------------------------------
-- The wanted overlay
-- ---------------------------------------------------------------------------
--[[
    Auto-sized, and the size is MEASURED from the same lines the draw callback
    renders. autobind kept a `wantedOverlayCache` for this and lerped the
    window toward the new size so a list that gains an entry grows smoothly
    rather than snapping; both are carried over.

    The lines are built once per frame in the sizer and handed to the draw
    callback, because the two must agree - measuring one list and drawing
    another is how you get text clipped at the window edge.
]]
local overlayCache = {lines = {}, sizeX = 0, sizeY = 0}

--[[
    MEASURING TEXT REQUIRES A LIVE IMGUI FRAME. This must never be called from
    a window sizer.

    calculateWindowSize goes through GetTextLineHeightWithSpacing and
    CalcTextSize, both of which dereference the global ImGui context and the
    current font. Registry:buildSizes() runs at LOAD time - before
    imgui.OnInitialize, so before the context and the font atlas exist - and it
    wraps sizers in pcall, which catches Lua errors but not a null dereference
    inside cimguidx9.dll. The first build of this mod measured here and took
    the game down with an ACCESS_VIOLATION at cimguidx9.dll+0x13655, 743 ms
    into launch.

    driving's and fastmap's sizers are pure arithmetic, which is why neither
    ever hit this. autobind measured the wanted overlay inside its render pass,
    and so does this: updateOverlay() is called from the OnFrame draw callback,
    inside the frame, immediately before windows:render().
]]
local function updateOverlay()
    local e = windows:get('Wanted')
    if not e then return end

    overlayCache.lines = wantedM.overlayLines()

    --[[
        MEASURE UNDER THE FACE THAT WILL DRAW IT. calculateWindowSize reads the
        CURRENT font, and the current font out here - between windows - is the
        menu face. Once the overlay got a face of its own, measuring without
        this push sized the window for menu-sized text and then drew
        overlay-sized text into it: at any OverlayScale above 1.0 the list ran
        straight off the right edge.
    ]]
    local pushed = fontData.overlay.ptr ~= nil
    if pushed then imgui.PushFont(fontData.overlay.ptr) end
    -- TWO return values, not a vector - indexing the result is a nil-arith
    -- error on the first frame the list draws.
    overlayCache.sizeX, overlayCache.sizeY =
        imgui_funcs.calculateWindowSize(overlayCache.lines, Wanted.Padding)
    if pushed then imgui.PopFont() end

    -- Lerp, so a list that gains or loses an entry eases into its new height
    -- instead of snapping. Mutates in place: the registry holds this vector.
    if e.size.x ~= overlayCache.sizeX then
        e.size.x = e.size.x + (overlayCache.sizeX - e.size.x) * 0.5
    end
    if e.size.y ~= overlayCache.sizeY then
        e.size.y = e.size.y + (overlayCache.sizeY - e.size.y) * 0.5
    end
end

windows:add('Wanted', {
    open = Windows.states.Wanted,
    conditions = function()
        return owns('wanted.render')
            and Wanted.Enabled[0]
            and wanted.lawyer[0]
            and wanted.listReceived[0]
            and not stateM.loadingObjects()
    end,
    pos = Windows.positions.Wanted,
    pivot = Wanted.Pivot,
    borderSize = Wanted.BorderSize,
    size = imgui.ImVec2(0, 0),
    dragging = new.bool(true),
    titlebarHeight = new.int(-1),
    overlay = new.bool(true),
    allowCursor = new.bool(false),
    -- NO sizer: this window is measured from its text, and that can only
    -- happen inside a frame. See updateOverlay() above.
    style = function(p)
        p:color(imgui.Col.WindowBg, Wanted.ShowBackground[0] and Wanted.BackgroundColor or noBackground)
        p:color(imgui.Col.Border, Wanted.ShowBorder[0] and Wanted.BorderColor
            or (Wanted.ShowBackground[0] and Wanted.BackgroundColor or noBackground))
        p:varFloat(imgui.StyleVar.WindowBorderSize, Wanted.BorderSize[0])
        p:varFloat(imgui.StyleVar.WindowRounding, Wanted.Rounding[0])
        p:varVec2(imgui.StyleVar.WindowPadding, Wanted.Padding)
        -- ImGui's default WindowMinSize is 32x32 and akacross.style does not
        -- override it, so a one-line list ("No current wanted suspects.") was
        -- padded out to a 32px-tall box with the text floating in it. Pushed
        -- per window, so the settings windows keep the floor.
        p:varVec2(imgui.StyleVar.WindowMinSize, overlayMinSize)
        -- the overlay's own face, so Wanted.OverlayScale sizes the list
        -- without touching the menu. Guarded: a failed atlas rebuild leaves
        -- the pointers nil and PushFont(nil) faults.
        if fontData.overlay.ptr then p:font(fontData.overlay.ptr) end
    end,
    draw = function()
        local e = windows:get('Wanted')
        wantedM.renderOverlay(overlayCache.lines, e and e.size or imgui.ImVec2(0, 0))
    end,
})

-- ---------------------------------------------------------------------------
-- Charges menu
-- ---------------------------------------------------------------------------
local CHARGES_DESIGN = {w = 575, h = 420}

windows:add('Charges', {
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
--[[
    Sized by the Window tab, which is the tallest: seven rows of overlay
    appearance and then a LIVE preview of the overlay drawn at the overlay's own
    baked face. 600 no longer covered it - the fifth demo line and the row of
    stars under it sat below the fold behind a scrollbar - so this is measured
    again rather than inherited.

    The preview's height follows Wanted.OverlayScale and Wanted.Padding, so no
    fixed height can promise it always fits; 650 covers the defaults, and a user
    who scales the list up gets the scrollbar that case actually wants. The
    other four tabs carry dead space under their last row, which is what a
    fixed-size tabbed window costs when one panel holds a variable-height
    element.
]]
local SETTINGS_DESIGN = {w = 640, h = 650}
local settingsBody = imgui.ImVec2(0, 0)

-- ---------------------------------------------------------------------------
-- The status card
-- ---------------------------------------------------------------------------
--[[
    What the window is configuring, live, at the top of it - the pattern autofps
    settled on and akacross.style.card now carries for every mod here.

    This mod needs it more than most, because the overlay's visibility gate has
    FIVE conjuncts (the window `conditions` above) and every one of them fails
    the same way from the user's side: the list simply is not there. Being told
    "waiting for the first listing" rather than nothing is the difference
    between a setting to check and a bug to report.

    Every string is cached on the value that decides it. style.card calls these
    once per frame.
]]
local styleM = require('akacross.style')

local cardCache = {onFor = nil, on = '', srcFor = nil, src = '', statusFor = nil, status = ''}

local function cardTitle()
    local on = Wanted.Enabled[0]
    if cardCache.onFor ~= on then
        cardCache.onFor = on
        cardCache.on = on and 'WANTED LIST ON' or 'WANTED LIST OFF'
    end
    return cardCache.on
end

--- Which acquisition source is live, which is also the clearest statement of
--- which server this mod thinks it is on.
local function cardRight()
    local text = sources:describe()
    if cardCache.srcFor ~= text then
        cardCache.srcFor = text
        cardCache.src = text
    end
    return cardCache.src
end

--- The most disabling reason wins. Ordered by how far it is from the user's
--- control: something else owning the feature first, then permission, then the
--- server, then merely not having data yet.
local function cardStatus()
    local taken = claimsM and claimsM.deferring('wanted.render') or nil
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
            cardCache.status = 'The overlay is switched off'
        elseif key == 'nolawyer' then
            cardCache.status = 'This character cannot use /wanted'
        elseif key == 'nosource' then
            cardCache.status = 'No wanted source for this server'
        elseif key == 'waiting' then
            cardCache.status = 'Waiting for the first listing'
        elseif count == 0 then
            cardCache.status = 'No current wanted suspects'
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
    tooltip = 'Click to show or hide the wanted list overlay.',
    onClick = function() Wanted.Enabled[0] = not Wanted.Enabled[0] end,
}

--[[
    The Interface tab, as data - the same shape reports and driving pass, so
    the three mods' Interface tabs are literally the same tab.

    Two scales, because there are two surfaces: the MENU slider (pending behind
    Apply, since committing re-bakes the atlas) and the OVERLAY multiplier,
    which is live geometry with one re-bake when the drag ends.
]]
local INTERFACE_OPTS = {
    uiScale = Settings.uiScale,
    -- onApply raises the flag rather than committing: re-baking the font atlas
    -- is D3D work and must happen in the before-frame hook, on the render
    -- thread.
    onApply = function() uiScaleDirty = true end,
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
            -- drag-END only: this re-bakes the font atlas, and one re-bake per
            -- frame of a slider drag would stutter
            onCommit = function() uiScaleDirty = true end,
        },
    },
    factors = {
        {label = 'Menu', value = scaleM.get},
        {label = 'List', value = function() return scaleM.auto() * Wanted.OverlayScale[0] end},
    },
    notes = {
        'Each scale bakes its own face; the list ignores the menu slider by design.',
        "The list's border, padding and alignment are on the Wanted List tab.",
    },
}

local KEYBIND_ROWS = {
    {key = 'WantedList', label = 'Toggle Wanted List', trigger = 'KeyPressed',
     desc = 'Shows or hides the wanted list overlay. Defaults to ALT + W.'},
    {key = 'ChargesMenu', label = 'Open Charges Menu', trigger = 'KeyPressed',
     desc = 'Opens the charge selection menu. Unbound by default.'},
}

--[[
    The settings window's tab bar, in order.

    The first three (List, Expiry, Window) come from wanted.settings, which
    owns everything they edit. Keybinds and Interface are SHARED modules and
    are wired here instead, because only the entry holds the tables they need -
    the bind set and the two scales.

    A table rather than five copies of the BeginTabItem / BeginChild /
    EndChild / EndTabItem dance, so the draw callback is a loop and adding a
    tab is one entry. Same shape reports uses.
]]
local TABS = {}
for _, tab in ipairs(settingsM.TABS) do TABS[#TABS + 1] = tab end
TABS[#TABS + 1] = {
    id = 'keys', label = 'Keybinds',
    draw = function() keybindsM.render(Keybinds, KEYBIND_ROWS) end,
}
TABS[#TABS + 1] = {
    id = 'iface', label = 'Interface',
    draw = function()
        -- Re-pointed each frame: a config reset is free to hand back a
        -- different cdata object for the same field.
        INTERFACE_OPTS.uiScale = Settings.uiScale
        INTERFACE_OPTS.overlays[1].cdata = Wanted.OverlayScale
        interfaceM.render(INTERFACE_OPTS)
    end,
}

--[[
    Point the window specs back at the config's cdata after a reset.

    cjc copies a cdata field IN PLACE whenever the on-disk type matches the
    in-memory one, which is the normal case and keeps every reference valid.
    Its fallback path (nil target, or a changed type) does
    `target[k] = ffi.new(...)` and REPLACES the object - and the registry holds
    direct references to Wanted.Pivot, Wanted.BorderSize, Windows.positions.*
    and Windows.states.*. A replaced object there detaches a window from its
    own settings silently: it keeps drawing, at the old anchor, ignoring the
    panel. Cheap to re-point, and it makes the failure impossible rather than
    unlikely.
]]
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

--- Height for a tab body: measured, never guessed. GetContentRegionAvail is
--- already past the title and tab bar inside a tab item, so the only thing to
--- reserve is one button row plus the padding under it.
local function bodySize()
    local avail = imgui.GetContentRegionAvail()
    local st = imgui.GetStyle()
    local footer = imgui.GetFrameHeightWithSpacing() + st.ItemSpacing.y + st.WindowPadding.y
    settingsBody.x = 0
    settingsBody.y = math.max(avail.y - footer, scaleM.i(120))
    return settingsBody
end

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
    allowCursor = new.bool(true),
    sizer = function(size)
        size.x = scaleM.i(SETTINGS_DESIGN.w)
        size.y = scaleM.i(SETTINGS_DESIGN.h)
        scaleM.clampToScreen(size, 0.92)
    end,
    draw = function()
        styleM.card(CARD)

        if imgui.BeginTabBar("##wtdTabs") then
            for _, tab in ipairs(TABS) do
                if imgui.BeginTabItem(tab.label) then
                    if imgui.BeginChild("##wtdBody_" .. tab.id, bodySize(), false) then
                        tab.draw()
                    end
                    imgui.EndChild()
                    imgui.EndTabItem()
                end
            end
            imgui.EndTabBar()
        end

        -- Footer outside every child, so it cannot be scrolled away from.
        imgui.Separator()
        if imgui.Button("Save") then
            cfg:save()
            formattedAddChatMessage("Settings saved.", clr_REALGREEN)
        end
        imgui.SameLine()
        if imgui.Button("Reset to defaults") then
            cfg:reset()
            -- cjc cannot reset the binds: the clear hook emptied them before it
            -- captured its defaults, so its "default" is no keys at all.
            restoreDefaultKeybinds()
            keybindsM.cancel()   -- an armed rebind now points at a stale chord
            settingsM.resync()   -- the scratch buffers still hold the old colours
            interfaceM.resync(Settings.uiScale) -- and so does the pending scale
            rebindWindowConfig() -- and the registry may hold replaced cdata
            -- the reset restores states.Settings to its default (closed), which
            -- would slam this window shut mid-tweak
            Windows.states.Settings[0] = true
            uiScaleDirty = true
            windows:buildSizes()
            formattedAddChatMessage("Settings reset to defaults.", clr_YELLOW)
        end
        imgui.SameLine()
        if imgui.Button("Close") then Windows.states.Settings[0] = false end
    end,
})

-- So the List tab can say which server it is on, and stop offering the
-- Refresh and APB controls on one that is never asked for the list.
settingsM.setSourceRegistry(sources)

-- The panel calls this after anything that changes geometry behind the
-- registry's back: its own "reset this tab" (which restores OverlayScale, so
-- the atlas has to be re-baked too) and the alignment combo, which needs a
-- reclamp or the list can end up anchored off-screen.
settingsM.setSizeCallback(function()
    uiScaleDirty = true
    windows:buildSizes()
end)
settingsM.resync()
buildScaledConstants()
windows:buildSizes()
scaleM.onRebuild(function()
    buildScaledConstants()
    windows:buildSizes()
end)

-- THREE arguments: imgui.OnFrame(cond, beforeFrame, draw). The atlas rebuild
-- MUST go in the before-frame hook, which runs on the render thread BEFORE
-- NewFrame; doing it from the draw callback tears the font out from under the
-- frame ImGui is already building and faults inside cimguidx9.dll.
local mainFrame = imgui.OnFrame(function() return not terminating end,
function()
    if uiScaleDirty then
        uiScaleDirty = false
        commitUIScale()
    end
end,
function(player)
    -- Do NOT touch player.HideCursor / .LockPlayer here: attach() below hands
    -- both fields to akacross.cursor, which rewrites them every update from the
    -- live consumer set.
    mousePos.x, mousePos.y = getCursorPos()
    -- Inside the frame, so measuring text is legal here and only here.
    updateOverlay()
    windows:render()
end)

cursorM.setup{guards = {spawned = false}}
cursorM.attach(mainFrame)
windows:attachCursor(cursorM, scriptName)

-- ---------------------------------------------------------------------------
-- Server messages
-- ---------------------------------------------------------------------------
--[[
    The 13 HRP handlers and the /wanted refresher now live in
    lib/wanted/source/hrp.lua. What stays here is the wiring, because only the
    entry can see all of it: samp.events allows ONE onServerMessage per Lua
    state, and the facts the guard chain needs are spread across claims,
    akacross.rp and wanted.state.

    See docs/WANTED_SOURCES.md - Paraiso has no /wanted command (the data is a
    textdraw), so acquisition is the one part of this mod that is
    server-specific and it is now behind a seam.
]]
function sampev.onServerMessage(color, text)
    -- Shared roleplay facts (SPLIT_RP.md A3): mute, name, org, lawyer. Only
    -- observes - never returns, never suppresses, contains its own errors.
    -- Ahead of the source, and NOT part of it: these are facts every mod
    -- derives from the same stream, not anything to do with wanted lists.
    rpM.feed(color, text)

    return sources:feedMessage(color, text)
end

--[[
    What the player typed. Forwarded because a source may use the same command
    the player does: Paraiso's wanted panel is a toggle, so a hand-typed
    command flips it and the source has to know. Never blocks the command.
]]
function sampev.onSendCommand(command)
    sources:feedCommand(command)
end

-- Facts this state derives for itself rather than receiving (wanted.state).
function sampev.onShowTextDraw(id, data)
    stateM.feedTextDraw(data.text)
    -- Forwarded so a textdraw source sees it. Whatever comes back is passed
    -- on: returning a table here EDITS the textdraw, so a source that only
    -- observes must return nil, and the command source has no feedTextDraw at
    -- all - the registry answers nil for it.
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

-- Longest chord first, so Alt+W cannot be shadowed by a bare-W bind.
local bindOrder = {}
for name in pairs(Keybinds) do bindOrder[#bindOrder + 1] = name end
table.sort(bindOrder, function(a, b) return #Keybinds[a].Keys > #Keybinds[b].Keys end)

local BIND_DEBOUNCE = 0.1
local lastFired = {}

--[[
    Key capture for the Keybinds tab. onWindowMessage is the only place a press
    arrives exactly once, with its virtual-key code, before the game acts on
    it. The message is CONSUMED while capturing, so binding W does not also
    toggle the list on the press that bound it.

    This handler also feeds wanted.state the focus changes it needs -
    WM_SETFOCUS (7) and WM_KILLFOCUS (8) - because a script gets one
    onWindowMessage and this is it.
]]
function onWindowMessage(msg, wparam, lparam)
    -- Escape closes the top menu instead of opening the game's pause screen.
    if windowM.escapeKey(msg, wparam, lparam) then return end

    if msg == 7 then
        stateM.feedFocus(true)
    elseif msg == 8 then
        stateM.feedFocus(false)
    end

    -- WM_KEYDOWN / WM_SYSKEYDOWN only: KEYUP would bind on release, and CHAR
    -- gives a character rather than a key.
    if msg == 256 or msg == 260 then
        -- Never steal keys destined for chat or a dialog, even mid-rebind: the
        -- capture consumes the message, so arming a rebind and then typing
        -- would swallow the user's text.
        if not checkChatDialogScoreboardConsolePause(true, true, false, true, false) then
            return
        end
        if keybindsM.isCapturing() and keybindsM.captureKey(wparam) then
            consumeWindowMessage(true, false)
        end
    end
end

local function pollKeybinds()
    if keybindsM.isCapturing() then return end
    -- All five guards: typing in chat, a dialog, the scoreboard, the SAMPFUNCS
    -- console and the pause menu all mean the keypress belongs to something
    -- else.
    if not checkChatDialogScoreboardConsolePause(true, true, true, true, true) then
        return
    end
    local now = os.clock()
    for _, name in ipairs(bindOrder) do
        local bind = Keybinds[name]
        if bind.Toggle[0] and #bind.Keys > 0 and #bind.Types > 0 and keycheck(bind) then
            if not lastFired[name] or (now - lastFired[name]) >= BIND_DEBOUNCE then
                local fn = keyFunctions[name]
                if fn then
                    local ok, err = pcall(fn)
                    if not ok then
                        print(("[%s] bind %s error: %s"):format(shortName:upper(), name, tostring(err)))
                    end
                end
                lastFired[name] = now
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Staleness
-- ---------------------------------------------------------------------------
--[[
    A long alt-tab makes the whole list stale: every entry's expiry ran while
    the client was not receiving updates, so what is on screen is a snapshot of
    ten minutes ago. autobind dropped the list when the pause exceeded 600
    seconds; same threshold here.
]]
local PAUSE_STALE_AFTER = 600

local function dropStaleListAfterPause()
    local paused = stateM.pausedLength()
    if paused < PAUSE_STALE_AFTER then return end

    stateM.clearPausedLength()
    wantedM.clearWantedList()
    -- the SOURCE re-arms, not the timer: a source that does not send has
    -- nothing to re-arm, and this must not have to know which one is live -
    -- call() is a no-op when the active source has no such method, or when
    -- there is no active source at all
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
    while not isSampAvailable() do wait(100) end

    if claimsM then claimsM.refresh() end

    --[[
        /wanted is ours now: autobind stopped registering it when its slice was
        deleted. sampRegisterChatCommand does not arbitrate - a second
        registration silently shadows the first - so this could only be claimed
        once no other script was registering it, exactly as /manual and /speedo
        were for driving (EXTRACTION.md step 7).

        Prints the list to chat rather than toggling the overlay: that is what
        the command did under autobind, and with the overlay off it falls
        through to the server's own /wanted so the reply still arrives.
    ]]
    sampRegisterChatCommand("wanted", function()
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

    sampRegisterChatCommand("wtd", function(params)
        params = (params or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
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
        else
            Windows.states.Settings[0] = not Windows.states.Settings[0]
        end
    end)

    print(("[%s] ready - /wanted, /wtd, /wtd list, /wtd charges, /wtd help"):format(shortName:upper()))

    while true do
        wait(0)
        detectServer()
        stateM.tick()
        pollKeybinds()
        wantedM.sweep()
        dropStaleListAfterPause()
        sources:tick(os.clock())
    end
end

-- ---------------------------------------------------------------------------
-- Teardown
-- ---------------------------------------------------------------------------
function onScriptTerminate(scr, quitGame)
    if scr ~= thisScriptRef then return end
    -- Close the exit gate first: everything below can yield or fault, and the
    -- renderer must not still be drawing while it does.
    terminating = true
    -- The suspect list is runtime data and is never persisted (the config
    -- clear hook drops it), so this saves settings only.
    if not quitGame then pcall(function() cfg:save() end) end
    if claimsM then pcall(claimsM.shutdown) end
end

-- A superseding or superseded script appearing/leaving changes who owns what.
function onScriptLoad() if claimsM then claimsM.refresh() end end

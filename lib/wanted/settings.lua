--[[
    wanted.settings - the settings window body.

    Carried over from autobind's renderWanted (lib/autobind/wanted.lua), which
    was one section of the Wanted tab in the big settings window. Same
    controls, same ranges, same tooltips, so the knobs are where a user of
    autobind expects to find them.

    WHAT MOVED, AND WHY IT HAD TO
    -----------------------------
    autobind kept eleven scratch buffers for this panel as ENTRY globals -
    wantedRefreshClr, wantedAFKClr, wantedBgClr, wantedBgAlpha, wantedBorderClr,
    wantedBorderAlpha, mostWantedClr, paddingWanted, and the three
    wantedPreview* vectors - built at autobind.lua:3065-3196 and read here.
    They are scratch for THIS panel and nothing else touches them, so they are
    module state now. That is eleven fewer globals for the GGET audit to have
    to resolve, and it is why this module needs a resync().

    resync() exists because the buffers are copies. Anything that changes the
    config behind the panel's back - a factory reset, a config reload - has to
    push the new values back into them, or the next frame draws the panel from
    stale scratch and the first click writes the stale value back into the
    config.

    WHAT THE 0.2 LAYOUT PASS CHANGED, AND WHY
    -----------------------------------------
    The controls are the same controls; the layout is not. autobind's version
    was a run of bare imgui.Text headings, Indent blocks and SameLine chains
    with per-widget PushItemWidth values as small as 25 scaled pixels - a
    DragFloat you had to hit a 25px target to move. Read next to reports' panel
    (the other mod on this runtime) it did not look like the same family.

    So this now uses akacross.style's three helpers, exactly as reports does:
    section() for a titled divider, labelled() for a fixed label gutter with a
    uniform control width, and toggle() for On/Off checkboxes on a column grid.
    Nothing about what the knobs DO changed.

    The one control that went: the two standalone alpha sliders. Both colour
    editors already carry an AlphaBar, so alpha had two widgets - and the extra
    slider is what forced the cramped three-widget rows in the first place.
]]

local M = { _VERSION = '0.2.3' }

local imgui  = require('akacross.mimgui')
local scaleM = require('akacross.scale')
local styleM = require('akacross.style')
local colors = require('akacross.colors')
local imgui_funcs = require('akacross.imgui_funcs')
local uiM     = require('wanted.ui')
local wantedM = require('wanted.wanted')
local loginM = require('akacross.login')

local new = imgui.new

-- --------------------------------------------------------------- scratch
local refreshClr   = new.float[3](0, 0, 0)
local afkClr       = new.float[3](0, 0, 0)
local mostWantedClr = new.float[3](0, 0, 0)
local bgClr        = new.float[4](0, 0, 0, 0)
local borderClr    = new.float[4](0, 0, 0, 0)
local padding      = new.float[2](0, 0)

-- autobind positioned the preview at an absolute offset inside its settings
-- tab; here it is the last thing in a window of its own, so it just flows.
local previewSize
local previewLines = {}
local noBackground = imgui.ImVec4(0, 0, 0, 0)

-- Where a swatch that pairs with a toggle sits, so the On/Off box and the
-- colour beside it line up down the whole panel. Same x reports uses.
local SWATCH_X = 195

local onSizeChanged  -- optional callback, set by the entry

function M.setSizeCallback(fn) onSizeChanged = fn end

--[[
    The acquisition registry (akacross.source), so the panel can say which
    server it thinks it is on and stop offering controls that do nothing there.

    The registry itself rather than a snapshot table: `describe()` and
    `current()` are cheap reads, and a per-frame snapshot would allocate for
    nothing. Optional - without it the panel behaves exactly as it did, which
    is what the tests and any older entry get.
]]
local sources

function M.setSourceRegistry(registry) sources = registry end

--- The active source, or nil when nothing is selected.
local function activeSource()
    return sources and sources:current() or nil
end

--[[
    Does the live source refresh on a timer?

    Horizon asks for the list every few seconds; Paraiso pushes it into a
    textdraw and is asked nothing. `periodic` is how a source says which, and
    the default is true so a source predating the field, or no registry at all,
    keeps the old panel.
]]
local function isPeriodic()
    local src = activeSource()
    if not src then return true end
    return src.periodic ~= false
end

--- Copy an ARGB config colour into a float[3] scratch buffer.
local function loadRGB(buf, packed)
    local c = colors.convertColor(packed, true, false)
    buf[0], buf[1], buf[2] = c.r, c.g, c.b
end

--- Push every scratch buffer back in line with the config. Call after any
--- change made outside this panel (reset, reload).
function M.resync()
    loadRGB(refreshClr, Wanted.RefreshColor)
    loadRGB(afkClr, Wanted.AFKTextColor)
    loadRGB(mostWantedClr, Wanted.MostWantedColor)

    bgClr[0], bgClr[1] = Wanted.BackgroundColor.x, Wanted.BackgroundColor.y
    bgClr[2], bgClr[3] = Wanted.BackgroundColor.z, Wanted.BackgroundColor.w

    borderClr[0], borderClr[1] = Wanted.BorderColor.x, Wanted.BorderColor.y
    borderClr[2], borderClr[3] = Wanted.BorderColor.z, Wanted.BorderColor.w

    padding[0], padding[1] = Wanted.Padding.x, Wanted.Padding.y
    return M
end

--- Allocate the preview's size vector. Its VALUES are measured per frame in
--- render() - the preview draws at the overlay's own scale now, so a fixed
--- design size would clip the moment that scale left 1.0 - but the vector
--- itself is built here, once, because ImVec2 allocates.
function M.buildScaledConstants()
    previewSize = previewSize or imgui.ImVec2(0, 0)
end

-- ------------------------------------------------------------ demo entries
--[[
    The preview list. One entry per state the formatter can produce, so the
    user can see what a colour or a toggle actually does without waiting for a
    real suspect to hit that state.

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

local EXPIRY_DESC = {
    cleared      = 'Set the expiry time for cleared wanted entries.',
    disconnected = 'Set the expiry time for disconnected players.',
    lawyerd      = 'Set the expiry time for lawyerd players.',
    processed    = 'Set the expiry time for processed wanted entries.'
}

-- The config keys are the server's words; these are English. "Lawyerd" in
-- particular is a status name, not a spelling anyone should have to read off a
-- settings row.
local EXPIRY_LABEL = {
    disconnected = 'Disconnected',
    lawyerd      = 'Lawyered',
    processed    = 'Processed',
    cleared      = 'Cleared',
}

-- Stable order: pairs() over Wanted.Expiry reshuffled these four rows every
-- session, so the slider under the cursor was not the same one next launch.
local EXPIRY_ORDER = {'disconnected', 'lawyerd', 'processed', 'cleared'}

-- ------------------------------------------------------------------ render
--- A packed-ARGB colour (the config stores these three as numbers, not as
--- ImVec4) as a swatch in the label gutter. `apply` writes the new number back,
--- because the field is a plain value and cannot be mutated in place.
local RGB_FLAGS = imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel

--- The same, as a swatch-then-label pair on the current line - for the colours
--- that sit beside an On/Off toggle rather than in the label gutter.
local function packedSwatch(id, buf, label, apply)
    if imgui.ColorEdit3('##' .. id, buf, RGB_FLAGS) then
        apply(colors.joinARGB(0, buf[0], buf[1], buf[2], true))
    end
    imgui.SameLine()
    imgui.Text(label)
end

local function packedColor(id, buf, label, apply, tooltip)
    styleM.labelled(label)
    if imgui.ColorEdit3('##' .. id, buf, RGB_FLAGS) then
        apply(colors.joinARGB(0, buf[0], buf[1], buf[2], true))
    end
    styleM.endLabelled()
    if tooltip then imgui_funcs.CustomTooltip(tooltip) end
end

--- The preview box: the real formatter, the real style values and the real
--- overlay font face, so what it shows is what the list will look like.
local function renderPreview()
    if not previewSize then return end

    -- The overlay has its own baked face (Wanted.OverlayScale), and a preview
    -- drawn in the menu face would be a preview of a different thing. Pushed
    -- BEFORE the measurement, because calculateWindowSize reads the current
    -- font.
    local pushed = fontData and fontData.overlay and fontData.overlay.ptr
    if pushed then imgui.PushFont(fontData.overlay.ptr) end

    for i = #previewLines, 1, -1 do previewLines[i] = nil end
    for _, entry in ipairs(demoEntries) do
        previewLines[#previewLines + 1] =
            wantedM.formatWantedString(entry, Wanted.Ping[0], Wanted.Stars[0])
    end

    local w, h = imgui_funcs.calculateWindowSize(previewLines, Wanted.Padding)
    --[[
        Plus the outline pixel. TextColoredRGB draws a 1px black outline by
        re-drawing each segment offset by one, so an item is one pixel wider and
        taller than CalcTextSize measured it. The real overlay absorbs that in
        its padding (the lines are centred, so the extra pixel lands inside);
        a child sized to exactly the measurement does not, and overflows by one
        pixel in both axes - which ImGui answers with two scrollbars, and the
        vertical one then covers the refresh tick in the corner.
    ]]
    local OUTLINE_SLACK = 2
    local avail = imgui.GetContentRegionAvail()
    -- Never wider than the tab: at a large list scale the demo lines are wider
    -- than the settings window, and a child that overflows its parent draws a
    -- horizontal scrollbar over the panel instead of clipping politely.
    previewSize.x = math.min(w + OUTLINE_SLACK, avail.x)
    previewSize.y = h + OUTLINE_SLACK

    imgui.PushStyleColor(imgui.Col.ChildBg,
        Wanted.ShowBackground[0] and Wanted.BackgroundColor or noBackground)
    imgui.PushStyleColor(imgui.Col.Border,
        Wanted.ShowBorder[0] and Wanted.BorderColor or noBackground)
    imgui.PushStyleVarFloat(imgui.StyleVar.ChildBorderSize, Wanted.BorderSize[0])
    imgui.PushStyleVarFloat(imgui.StyleVar.ChildRounding, Wanted.Rounding[0])
    imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, Wanted.Padding)

    if imgui.BeginChild('##previewwanted', previewSize, true) then
        for _, line in ipairs(previewLines) do
            imgui_funcs.TextColoredRGB(line)
        end

        if Wanted.ShowRefresh[0] and uiM.available then
            local icon = ('{%06x}%s'):format(Wanted.RefreshColor, uiM.icon('CHECK'))
            -- the tick face, as the overlay draws it, so the corner mark in the
            -- preview is the size it will actually be
            local tick = fontData and fontData.xsmall and fontData.xsmall.ptr
            if tick then imgui.PushFont(tick) end
            local size = imgui_funcs.calcTextSize(icon)
            imgui.SetCursorPosX(imgui.GetWindowWidth() - size.x * 1.5 - Wanted.BorderSize[0] / 2)
            imgui.SetCursorPosY(size.y / 2 + Wanted.BorderSize[0] / 2)
            imgui_funcs.TextColoredRGB(icon)
            if tick then imgui.PopFont() end
        end
    end
    imgui.EndChild()

    imgui.PopStyleVar(3)
    imgui.PopStyleColor(2)

    if pushed then imgui.PopFont() end
end


--[[
    THE TABS

    One long scroll became four bodies. The Wanted List tab had six sections in
    it and a scrollbar from the second section down, so half the panel was
    below the fold and the preview - the thing you want in view WHILE you edit
    colours - was the furthest from every control that changes it.

    Split by what you are doing rather than by what the setting is:

      List    what the list contains and how often it refreshes
      Expiry  how long a suspect lingers after they come off it
      Window  what the box looks like
      Preview the box itself, in every state, with those settings applied
      (Keybinds and Interface stay with the entry - they are shared modules)

    Exported as data, the same shape reports uses, so the entry's tab bar is a
    loop and adding a tab is one table entry rather than another copy of the
    BeginTabItem/BeginChild/EndChild/EndTabItem dance.
]]

local function renderList()
    styleM.section('Wanted list')

    --[[
        WHICH SERVER, AND HOW. Without this line, "my list is empty" has no
        answer anywhere in the UI - not whether the mod recognised the server,
        not whether it has a source for it, not whether that source has found
        anything yet.
    ]]
    if sources then
        imgui.TextDisabled(('Source: %s'):format(sources:describe()))
        local src = activeSource()
        if src and src.visible then
            local up = src.visible()
            imgui.SameLine()
            imgui.TextDisabled(up and '(panel open)' or '(panel not open yet)')
        end
        imgui.Spacing()
    end

    styleM.toggle('Show list', 'wtdEnabled', Wanted.Enabled, 1)
    imgui_funcs.CustomTooltip('Draw the wanted list on screen and keep the /wanted\n' ..
        'listing out of chat. Off, /wanted behaves as the server sends it.')
    styleM.toggle('Stars', 'wtdStars', Wanted.Stars, 2)
    imgui_funcs.CustomTooltip('Show wanted levels as stars rather than plain text.')
    styleM.toggle('Ping', 'wtdPing', Wanted.Ping, 3)
    imgui_funcs.CustomTooltip("Show each suspect's ping in the list.")

    styleM.toggle('AFK notice', 'wtdAfk', Wanted.ShowAFK, 1)
    imgui_funcs.CustomTooltip('Replace the list with "You are AFK." while you are away,\n' ..
        'so an untended list cannot be mistaken for a live one.')
    imgui.SameLine(scaleM.f(SWATCH_X))
    packedSwatch('wtdAfkClr', afkClr, 'AFK text colour',
        function(v) Wanted.AFKTextColor = v end)
    imgui_funcs.CustomTooltip('The colour of the AFK message.')

    packedColor('wtdMostWanted', mostWantedClr, 'Most wanted colour',
        function(v) Wanted.MostWantedColor = v end,
        'The colour of the suspect at the top of the list.')

    --[[
        Only where the server HAS a panel to hide. On Horizon the listing
        arrives in chat and the handlers already suppress it, so the toggle
        would be a control with nothing behind it.
    ]]
    local src = activeSource()
    if src and src.hidesPanel then
        styleM.toggle("Hide server's panel", 'wtdHidePanel', Wanted.HidePanel, 1)
        imgui_funcs.CustomTooltip(
            "This server draws its own wanted panel, and this mod draws the same\n" ..
            'list. Hide theirs so there is one list on screen instead of two.\n' ..
            'Turning this off puts their panel back.')
    end

    --[[
        THE WHOLE SECTION IS ABOUT SENDING, so it only exists on a server this
        mod sends to. On Paraiso the list arrives in a textdraw the server keeps
        up to date; the timer would control nothing and the tick - which flashes
        when a command goes out - would never flash. Two dead controls and a
        setting that silently does nothing is worse than an explanation.
    ]]
    styleM.section('Refresh')
    if isPeriodic() then
        styleM.labelled('First /wanted after login')
        imgui.SliderFloat('##wtdLoginDelay', Wanted.LoginDelay,
            loginM.constants.LOGIN_DELAY_MIN, loginM.constants.LOGIN_DELAY_MAX, '%.0f s')
        styleM.endLabelled()

        styleM.labelled('Refresh every')
        imgui.SliderFloat('##wtdTimer', Wanted.Timer, 8.0, 15.0, '%.0f s')
        styleM.endLabelled()
        imgui_funcs.CustomTooltip('How often /wanted is sent to resynchronise the list.\n' ..
            'Lower is fresher and costs more chat lines.')

        styleM.toggle('Show tick', 'wtdRefresh', Wanted.ShowRefresh, 1)
        imgui_funcs.CustomTooltip('Flash a checkmark in the corner each time /wanted goes out,\n' ..
            'so the list visibly proves it is still being refreshed.')
        imgui.SameLine(scaleM.f(SWATCH_X))
        packedSwatch('wtdRefreshClr', refreshClr, 'Tick colour',
            function(v) Wanted.RefreshColor = v end)
    else
        imgui.TextDisabled('This server pushes the list to the client and is never')
        imgui.TextDisabled('asked for it, so there is nothing to refresh. The timer')
        imgui.TextDisabled('and the refresh tick do not apply here.')
    end

    --[[
        APB traffic is Horizon's chat, and these two fold a pair of its lines
        into one. A textdraw source never sees them.

        Skipped with an `if`, NOT an early return: everything below this point
        used to be unreachable on Paraiso, which took the reset button with it.
        A control that is merely irrelevant should disappear; one that still
        works must not.
    ]]
    if isPeriodic() then
        styleM.section('APB reports')
        styleM.toggle('Combine charge', 'wtdChargeRep', Wanted.HideChargeReporter, 1)
        imgui_funcs.CustomTooltip(
            'Folds "HQ: All units APB - Reporter: X" into the Suspect line that\n' ..
            'follows, so a charge reads as one line naming both parties.\n' ..
            'Was /hidechargereporter in autobind.')
        styleM.toggle('Combine arrest', 'wtdArrestRep', Wanted.HideArrestReporter, 2)
        imgui_funcs.CustomTooltip(
            'Same, for the officer line that precedes an arrest.\n' ..
            'Was /hidearrestreporter in autobind.')
    end

    imgui.Spacing()
    imgui.Separator()
    imgui.Spacing()
    if imgui.Button('Reset all wanted settings') then
        Wanted('reset')
        M.resync()
        -- the reset restores OverlayScale too, so the atlas needs re-baking and
        -- the windows re-measuring - both of which this callback covers
        if onSizeChanged then onSizeChanged() end
    end
    -- Named for what it resets, not for where it sits: it restores the whole
    -- Wanted config, which is this tab AND the other two AND the list scale on
    -- the Interface tab. "Reset this tab" would have been a lie on any of them.
    imgui_funcs.CustomTooltip('Restores every wanted setting - list, expiry, window\n' ..
        'appearance and the list scale - to its default.\n' ..
        'Keybinds and the menu scale are not touched.')
end

local function renderExpiry()
    styleM.section('Expiry')
    imgui.TextDisabled('How long a suspect stays on the list once they are off it.')
    imgui.TextDisabled('The row counts down in place, so the removal is readable after the fact.')
    imgui.Spacing()

    for _, name in ipairs(EXPIRY_ORDER) do
        local expiry = Wanted.Expiry[name]
        if expiry then
            styleM.labelled(EXPIRY_LABEL[name] or name)
            imgui.SliderFloat('##wtdExp_' .. name, expiry, 5.0, 60.0, '%.0f s')
            styleM.endLabelled()
            imgui_funcs.CustomTooltip(EXPIRY_DESC[name]
                or ('Set the expiry time for %s wanted entries.'):format(name))
        end
    end
end

local function renderWindow()
    styleM.section('Window')

    styleM.toggle('Background', 'wtdBg', Wanted.ShowBackground, 1)
    imgui_funcs.CustomTooltip('Draw a filled panel behind the list.')
    imgui.SameLine(scaleM.f(SWATCH_X))
    uiM.editColor('##wtdBgClr', bgClr, Wanted.BackgroundColor, 'Background colour', true)

    styleM.toggle('Border', 'wtdBorder', Wanted.ShowBorder, 1)
    imgui_funcs.CustomTooltip('Outline the list.')
    imgui.SameLine(scaleM.f(SWATCH_X))
    uiM.editColor('##wtdBorderClr', borderClr, Wanted.BorderColor, 'Border colour', true)

    styleM.labelled('Border size')
    imgui.SliderFloat('##wtdBorderSize', Wanted.BorderSize, 0.0, 5.0, '%.0f px')
    styleM.endLabelled()

    styleM.labelled('Rounding')
    imgui.SliderFloat('##wtdRounding', Wanted.Rounding, 0.0, 10.0, '%.0f px')
    styleM.endLabelled()

    styleM.labelled('Padding')
    if imgui.DragFloat2('##wtdPadding', padding, 0.1, 1.0, 20.0, '%.1f') then
        Wanted.Padding.x, Wanted.Padding.y = padding[0], padding[1]
    end
    styleM.endLabelled()
    imgui_funcs.CustomTooltip('Space between the border and the text, in pixels.')

    styleM.labelled('Anchor')
    if imgui.BeginCombo('##wtdPivot', uiM.findPivotIndex(Wanted.Pivot)) then
        for _, pivot in ipairs(uiM.pivotTypes) do
            if imgui.Selectable(pivot.name .. ' ' .. pivot.icon,
                    uiM.comparePivots(Wanted.Pivot, pivot.value)) then
                Wanted.Pivot.x, Wanted.Pivot.y = pivot.value.x, pivot.value.y
                -- reclamp: the anchor decides which corner the saved position
                -- pins, so changing it can put the list off-screen
                if onSizeChanged then onSizeChanged() end
            end
        end
        imgui.EndCombo()
    end
    styleM.endLabelled()
    imgui_funcs.CustomTooltip('Which corner of the window its saved position pins,\n' ..
        'and therefore which way the list grows as suspects are added.')

    imgui.Spacing()
    imgui.TextDisabled('Drag the list with the mouse while this window is open.')
end

--[[
    The preview has a tab of its own. Sharing the Window tab made that tab the
    tallest thing in the menu, so the whole menu was sized for it and every
    other tab carried the dead space. The Preview tab itself is the on/off
    switch, so Wanted.ShowPreview is no longer shown; the field stays in the
    config so older files still load.
]]
local function renderPreviewTab()
    styleM.section('Preview')
    imgui.TextDisabled('A sample list in every state the formatter can produce,\n' ..
        'drawn at the list scale with the real colours and spacing.')
    imgui.Spacing()
    renderPreview()
end

--- The tabs this module owns, in bar order. The entry adds Keybinds and
--- Interface (both shared modules) after these.
M.TABS = {
    {id = 'list',    label = 'List',    draw = renderList},
    {id = 'expiry',  label = 'Expiry',  draw = renderExpiry},
    {id = 'window',  label = 'Window',  draw = renderWindow},
    {id = 'preview', label = 'Preview', draw = renderPreviewTab},
}

return M

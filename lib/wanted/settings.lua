--[[
    wanted.settings - the settings window body, laid out with
    akacross.style's section(), labelled() and toggle(). Its scratch buffers
    (colour editors want float arrays, the config holds numbers and ImVec4s)
    are module state, so anything that changes the config behind the panel -
    a reset, a reload - must call resync().
]]

local M = { _VERSION = '0.2.7' }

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

-- The preview's size vector, built once (values measured per frame).
local previewSize
local previewLines = {}
local noBackground = imgui.ImVec4(0, 0, 0, 0)

-- Where a swatch beside a toggle sits, so they line up down the panel.
local SWATCH_X = 195

local onSizeChanged  -- optional callback, set by the entry

function M.setSizeCallback(fn) onSizeChanged = fn end

-- The acquisition registry (akacross.source), so the panel names the server and
-- drops controls that do nothing there. Optional: without it the full panel.
local sources

function M.setSourceRegistry(registry) sources = registry end

--- The active source, or nil when nothing is selected.
local function activeSource()
    return sources and sources:current() or nil
end

-- Does the live source refresh on a timer? `periodic`, default true (a source
-- without the field, or no registry).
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

--- Push every scratch buffer back in line with the config (after a reset or a
--- reload).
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

--- Allocate the preview's size vector once; its values are measured per frame
--- (it draws at the overlay's own scale).
function M.buildScaledConstants()
    previewSize = previewSize or imgui.ImVec2(0, 0)
end

-- The preview uses wanted.wanted's sample list (the overlay's, while placed).
local demoEntries = wantedM.demoEntries

local EXPIRY_DESC = {
    cleared      = 'Set the expiry time for cleared wanted entries.',
    disconnected = 'Set the expiry time for disconnected players.',
    lawyerd      = 'Set the expiry time for lawyerd players.',
    processed    = 'Set the expiry time for processed wanted entries.'
}

-- The config keys are the server's words; these are the labels.
local EXPIRY_LABEL = {
    disconnected = 'Disconnected',
    lawyerd      = 'Lawyered',
    processed    = 'Processed',
    cleared      = 'Cleared',
}

-- A stable row order.
local EXPIRY_ORDER = {'disconnected', 'lawyerd', 'processed', 'cleared'}

-- ------------------------------------------------------------------ render
--- A packed-ARGB colour (these three are numbers, not ImVec4) as a swatch in the
--- label gutter; `apply` writes the new number back.
local RGB_FLAGS = imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel

--- The same as a swatch-then-label pair beside an On/Off toggle.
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

--- The preview box: the real formatter, style values and overlay face.
local function renderPreview()
    if not previewSize then return end

    -- The overlay's own face, pushed before measuring (calculateWindowSize reads
    -- the current font).
    local pushed = fontData and fontData.overlay and fontData.overlay.ptr
    if pushed then imgui.PushFont(fontData.overlay.ptr) end

    for i = #previewLines, 1, -1 do previewLines[i] = nil end
    for _, entry in ipairs(demoEntries) do
        previewLines[#previewLines + 1] =
            wantedM.formatWantedString(entry, Wanted.Ping[0], Wanted.Stars[0])
    end

    local w, h = imgui_funcs.calculateWindowSize(previewLines, Wanted.Padding)
    -- TextColoredRGB's 1px outline makes each item a pixel wider and taller than
    -- measured: without the slack the child grows two scrollbars.
    local OUTLINE_SLACK = 2
    local avail = imgui.GetContentRegionAvail()
    -- Never wider than the tab (an overflowing child scrolls the panel).
    previewSize.x = math.min(w + OUTLINE_SLACK, avail.x)
    previewSize.y = h + OUTLINE_SLACK

    imgui.PushStyleColor(imgui.Col.ChildBg,
        Wanted.ShowBackground[0] and Wanted.BackgroundColor or noBackground)
    imgui.PushStyleColor(imgui.Col.Border,
        Wanted.ShowBorder[0] and Wanted.BorderColor or noBackground)
    imgui.PushStyleVar(imgui.StyleVar.ChildBorderSize, Wanted.BorderSize[0])
    imgui.PushStyleVar(imgui.StyleVar.ChildRounding, Wanted.Rounding[0])
    imgui.PushStyleVar(imgui.StyleVar.WindowPadding, Wanted.Padding)

    if imgui.BeginChild('##previewwanted', previewSize, imgui.ChildFlags.Borders) then
        for _, line in ipairs(previewLines) do
            imgui_funcs.TextColoredRGB(line)
        end

        if Wanted.ShowRefresh[0] and uiM.available then
            local icon = ('{%06x}%s'):format(Wanted.RefreshColor, uiM.icon('CHECK'))
            -- The tick face, as the overlay draws it.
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
    The tabs, split by what you are doing:

      List    what the list contains and how often it refreshes
      Expiry  how long a suspect lingers after they come off it
      Window  what the box looks like
      Preview the box itself, in every state, with those settings applied
      (Keybinds and Interface stay with the entry - they are shared modules)
]]

local function renderList()
    styleM.section('Wanted list')

    -- Which server, and whether its source has found anything: otherwise "my
    -- list is empty" has no answer.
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

    -- Only where the server has a panel to hide.
    local src = activeSource()
    if src and src.hidesPanel then
        styleM.toggle("Hide server's panel", 'wtdHidePanel', Wanted.HidePanel, 1)
        imgui_funcs.CustomTooltip(
            "This server draws its own wanted panel, and this mod draws the same\n" ..
            'list. Hide theirs so there is one list on screen instead of two.\n' ..
            'Turning this off puts their panel back.')
    end

    -- Refresh is about sending: only on a server this mod sends to.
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

    -- The two APB folds are Horizon's chat; skipped with an `if`, not an early
    -- return, so the reset below stays reachable.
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
        -- The reset restores OverlayScale too: a re-bake and a re-measure.
        if onSizeChanged then onSizeChanged() end
    end
    -- It restores the whole Wanted config, every tab and the list scale.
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
                -- Reclamp: the anchor decides which corner the position pins.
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

-- The preview has a tab of its own (the tab is its switch; Wanted.ShowPreview
-- stays in the config so older files load).
local function renderPreviewTab()
    styleM.section('Preview')
    imgui.TextDisabled('A sample list in every state the formatter can produce,\n' ..
        'drawn at the list scale with the real colours and spacing.')
    imgui.Spacing()
    renderPreview()
end

--- This module's tabs in bar order; the entry adds Keybinds and Interface.
M.TABS = {
    {id = 'list',    label = 'List',    draw = renderList},
    {id = 'expiry',  label = 'Expiry',  draw = renderExpiry},
    {id = 'window',  label = 'Window',  draw = renderWindow},
    {id = 'preview', label = 'Preview', draw = renderPreviewTab},
}

return M

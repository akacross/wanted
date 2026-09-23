--[[
    wanted.charges - the charge-selection menu.

    ============================ READ THIS FIRST ============================
    THIS FEATURE IS INERT, AND IT WAS INERT IN AUTOBIND TOO.

    The audit for this extraction (SPLIT_RP.md B3) found that nothing anywhere
    in autobind ever populates it:

      * `chargeList = {Charges = {}}` is declared once at autobind.lua:963 and
        read three times, all of them inside renderChargeMenu. There is no
        writer, in any file.
      * the `Charges` config table is `{List = {}}`. It is registered with
        core.lua and persisted to config/autobind/charges.json every save, and
        `Charges.List` is never read - not once, in 13,700 lines.
      * the settings button that opens it is labelled "Charges [WIP]".

    So the window opens, draws "No charges found.", and closes. The conflict
    logic, the fine/time totals and the six-charge cap below have never run
    against real data.

    It is carried across anyway, unchanged, for two reasons. SPLIT_RP.md scopes
    wanted + charges as one LEO mod because they share an audience and a dialog
    source, and an extraction that quietly deleted a half-built feature would
    be a redesign wearing a move's clothes. Deleting it is a decision for
    whoever finishes it, and it is one `git rm` away once that call is made.

    What DID change: `chargeList` was a global the entry declared and the menu
    read. It is module state now, with a documented shape and a setter, so
    whoever wires up the data source has somewhere to write to.
    =========================================================================
]]

local M = { _VERSION = '0.1.1' }

local imgui  = require('akacross.mimgui')
local scaleM = require('akacross.scale')

--[[
    The charge catalogue. Shape, for whoever fills it in:

        {name = 'Murder', fine = 5000, time = 30, active = false,
         stacks = {'Attempted Murder'}}

      name    what the server calls the charge
      fine    dollars, added to the running total when ticked
      time    minutes, likewise
      active  currently selected
      stacks  charges this one CANNOT be combined with (mutual - the conflict
              check below reads both directions, so listing it on either side
              is enough)
]]
local charges = {}

--- Running totals for the selected set. Six is the server's own cap.
local MAX_CHARGES = 6
local totals = { count = 0, fine = 0, time = 0 }

function M.list() return charges end
function M.totals() return totals end

--- Replace the catalogue. Resets the selection, because indices into the old
--- list mean nothing against the new one.
function M.setList(list)
    charges = list or {}
    M.clearSelection()
    return M
end

function M.clearSelection()
    for _, charge in ipairs(charges) do charge.active = false end
    totals.count, totals.fine, totals.time = 0, 0, 0
end

--[[
    isConflicting(charge) -> bool, otherName

    A charge conflicts when any OTHER selected charge names it in `stacks`, or
    when it names any other selected charge. Both directions are checked so the
    catalogue only has to record each pair once.
]]
local function isConflicting(current)
    for _, other in ipairs(charges) do
        if other ~= current and other.active then
            for _, name in ipairs(other.stacks or {}) do
                if name == current.name then return true, other.name end
            end
            for _, name in ipairs(current.stacks or {}) do
                if name == other.name then return true, other.name end
            end
        end
    end
    return false
end

M.isConflicting = isConflicting

-- Scratch cdata for the disabled checkbox: a conflicting row draws as an
-- unticked, greyed box that ignores clicks, so it needs a bool to point at
-- that nothing ever reads back.
local disabledCheckbox
local frameBg, frameBgActive, frameBgHovered, frameCheckMark, frameText
local childSize, columns, columnWidth, winPadding

--- Built once the imgui context and the scale factor exist; re-run from the
--- entry's scale rebuild so the columns re-measure.
function M.buildScaledConstants(windowSize)
    local new = imgui.new
    disabledCheckbox = disabledCheckbox or new.bool(false)
    columns = columns or new.int(2)

    -- The five greys that make a conflicting row read as unavailable. All the
    -- same value on purpose: the box must not light up on hover or click.
    local grey = imgui.ImVec4(0.200, 0.216, 0.259, 1.00)
    frameBg, frameBgActive, frameBgHovered = grey, grey, grey
    frameCheckMark, frameText = grey, grey

    childSize = imgui.ImVec2(windowSize.x - scaleM.f(20), windowSize.y - scaleM.f(30))
    columnWidth = new.float(childSize.x / columns[0])
    winPadding = scaleM.v2(8, 4)
end

--[[
    render() - the menu body. Carried over from autobind's renderChargeMenu
    with its behaviour intact; read the two subtleties before editing it.

    ONE: `disabled` is `conflict and not active`, NOT just `conflict`. A charge
    that is already ticked and now conflicts with a later pick must stay
    clickable, or the only way out of a conflicting pair is to close the menu.
    Greying every conflict traps the user.

    TWO: the conflict is re-tested INSIDE the click branch. The row was drawn
    against the selection as it stood earlier this frame, and a click on an
    earlier row has already changed it.

    The per-row `new.bool` is autobind's. It allocates a cdata per row per
    frame, which is worth knowing but not worth diverging for while the
    catalogue is empty and the loop never runs.
]]
function M.render()
    if not childSize then return end
    local new = imgui.new

    if imgui.BeginChild('charges', childSize, false) then
        if #charges > 0 then
            imgui.Columns(columns[0], 'ChargesColumns', false)
            for i = 0, columns[0] - 1 do
                imgui.SetColumnWidth(i, columnWidth[0])
            end

            for _, charge in ipairs(charges) do
                local conflict, conflictName = isConflicting(charge)
                local disabled = conflict and (not charge.active)
                local isActive = new.bool(charge.active)

                if disabled then
                    imgui.PushStyleColor(imgui.Col.FrameBg, frameBg)
                    imgui.PushStyleColor(imgui.Col.FrameBgActive, frameBgActive)
                    imgui.PushStyleColor(imgui.Col.FrameBgHovered, frameBgHovered)
                    imgui.PushStyleColor(imgui.Col.CheckMark, frameCheckMark)
                    imgui.PushStyleColor(imgui.Col.Text, frameText)
                    imgui.Checkbox(charge.name, disabledCheckbox)
                    imgui.PopStyleColor(5)
                elseif imgui.Checkbox(charge.name, isActive) then
                    if isActive[0] then
                        if isConflicting(charge) then
                            isActive[0] = false
                        elseif totals.count < MAX_CHARGES then
                            totals.count = totals.count + 1
                            totals.fine = totals.fine + (charge.fine or 0)
                            totals.time = totals.time + (charge.time or 0)
                            charge.active = true
                        else
                            isActive[0] = false
                        end
                    else
                        totals.count = totals.count - 1
                        totals.fine = totals.fine - (charge.fine or 0)
                        totals.time = totals.time - (charge.time or 0)
                        charge.active = false
                    end
                end

                if imgui.IsItemHovered() and charge.description then
                    local tip = ('%s\n\n$%d - %d minutes')
                        :format(charge.description, charge.fine or 0, charge.time or 0)
                    if conflict then
                        tip = tip .. ('\n\n[Conflict with: %s]'):format(tostring(conflictName))
                    end
                    imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, winPadding)
                    imgui.PushStyleVarFloat(imgui.StyleVar.WindowRounding, 5)
                    imgui.SetTooltip(tip)
                    imgui.PopStyleVar(2)
                end

                imgui.NextColumn()
            end
        else
            imgui.Text('No charges found.')
            imgui.Spacing()
            imgui.TextDisabled('The charge catalogue has no data source yet.')
        end

        -- Outside the branch, as in the original: Columns(1) must run whether
        -- or not any columns were opened, to restore the single-column layout.
        imgui.Columns(1)
    end
    imgui.EndChild()
end

return M

--[[
    wanted.charges - the charge-selection menu. INERT: nothing populates the
    catalogue (it never did in autobind either), so the window shows "No
    charges found." The conflict logic, the fine/time totals and the
    six-charge cap have never run against real data. setList() is where a
    data source would write.
]]

local M = { _VERSION = '0.1.2' }

local imgui  = require('akacross.mimgui')
local scaleM = require('akacross.scale')

--[[
    The charge catalogue:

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

--- Replace the catalogue and reset the selection.
function M.setList(list)
    charges = list or {}
    M.clearSelection()
    return M
end

function M.clearSelection()
    for _, charge in ipairs(charges) do charge.active = false end
    totals.count, totals.fine, totals.time = 0, 0, 0
end

-- isConflicting(charge) -> bool, otherName: another selected charge names it in
-- `stacks`, or it names one (both directions, so each pair is listed once).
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

-- Scratch cdata for the disabled checkbox (greyed, unticked, never read back).
local disabledCheckbox
local frameBg, frameBgActive, frameBgHovered, frameCheckMark, frameText
local childSize, columns, columnWidth, winPadding

--- Built once the context and scale exist; re-run on a scale rebuild.
function M.buildScaledConstants(windowSize)
    local new = imgui.new
    disabledCheckbox = disabledCheckbox or new.bool(false)
    columns = columns or new.int(2)

    -- One grey for every state, so a conflicting row never lights up.
    local grey = imgui.ImVec4(0.200, 0.216, 0.259, 1.00)
    frameBg, frameBgActive, frameBgHovered = grey, grey, grey
    frameCheckMark, frameText = grey, grey

    childSize = imgui.ImVec2(windowSize.x - scaleM.f(20), windowSize.y - scaleM.f(30))
    columnWidth = new.float(childSize.x / columns[0])
    winPadding = scaleM.v2(8, 4)
end

--[[
    render() - the menu body.
    `disabled` is `conflict and not active`: an already ticked charge stays
    clickable, or a conflicting pair could not be undone. The conflict is
    re-tested inside the click branch (an earlier row's click this frame
    changed the selection). The per-row `new.bool` allocates; harmless while
    the catalogue is empty.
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

        -- Outside the branch: Columns(1) restores the single-column layout either
        -- way.
        imgui.Columns(1)
    end
    imgui.EndChild()
end

return M

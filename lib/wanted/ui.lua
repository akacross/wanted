--[[
    wanted.ui - a re-export of akacross.ui.

    The implementation moved to lib/akacross/ui.lua when vstorage needed the
    same three things this file has always been (an icon lookup, the nine
    overlay pivots, a colour editor). None of it was ever wanted-specific.

    This file stays so wanted's ~30 `uiM.*` call sites, its DEPENDENCIES entry
    and its self-heal manifest are untouched, and so an install that updates
    lib/wanted/ but not lib/akacross/ fails loudly at require time rather than
    silently drawing question marks. Same shape autobind/ui/scale.lua took when
    akacross.scale was promoted out of it (EXTRACTION.md step 1).

    ONE INSTANCE, deliberately: `available` is decided once at load and the
    glyph cache is only valid for as long as that answer holds, so both require
    paths must return the same table.
]]

return require('akacross.ui')

--[[
    AbsorbTPTracker
    Windower 4 Addon

    Monitors party members for Absorb-TP casts,
    displaying who cast it, when, and how much TP was absorbed.

    Only shown while the character is in Sortie (the "Outer Ra'Kaznar [U1]"
    instanced zone). The tracked data is cleared automatically on leaving.

    Usage:
        //atp         - toggle the display on/off
        //atp reset   - clear all tracked data
        //atp pos save        - save current dragged position
        //atp pos set <x> <y> - move to exact coords and save
        //atp help    - show commands
--]]

_addon.name     = 'AbsorbTPTracker'
_addon.author   = 'Custom'
_addon.version  = '1.3.0'
_addon.commands = {'absorbtp', 'atp'}

require('logger')
require('coroutine')

local texts  = require('texts')
local config = require('config')

------------------------------------------------------------
-- Constants
------------------------------------------------------------

local ABSORB_TP_SPELL_ID = 275  -- Absorb-TP spell ID
local MSG_ABSORB         = 454  -- "X absorbs N TP from target."
local MSG_RESIST         = 236  -- "No effect."

-- Sortie takes place in the instanced zone "Outer Ra'Kaznar [U1]" (zone id 275).
-- Note: that same instance is also used for Skirmish and Vagary, so this check
-- can only tell "in that shared instanced zone" apart from "everywhere else" —
-- it can't distinguish Sortie specifically from Skirmish/Vagary.
local SORTIE_ZONE_ID     = 275

-- Notable NMs: when Absorb-TP hits one of these, announce TP drained to party chat
local NOTABLE_NMS = {
    ['Lady Lilith']      = true,
    ['Aminon']           = true,
    ['Eschan Tarichuk']  = true,
    ['Mboze']            = true,
    ['Locus Camelopard'] = true,
}

local ROW_HEIGHT         = 16   -- pixels between each row
local MAX_ROWS           = 18   -- max party/alliance size

-- Recast timer defaults (seconds).
-- Used until we learn the character's actual recast from two consecutive casts.
local DEFAULT_RECAST     = 60   -- assumed base recast before we know better
local YELLOW_THRESHOLD   = 0.75 -- fraction of recast elapsed before showing yellow

------------------------------------------------------------
-- Config / State
------------------------------------------------------------

local tracker         = {}   -- keyed by caster name: { time, amount }
local display_visible = true
local in_sortie        = false

local defaults = { pos_x = 10, pos_y = 100 }
local settings = config.load(defaults)

------------------------------------------------------------
-- Display — one text object for the header, one per data row
------------------------------------------------------------

local function make_base_settings(x, y, r, g, b)
    return {
        pos  = { x = x, y = y },
        text = {
            font  = 'Consolas',
            size  = 11,
            color = { alpha = 255, red = r, green = g, blue = b },
        },
        bg = {
            alpha = 0,  -- rows share the header's background
            red   = 0,
            green = 0,
            blue  = 0,
        },
        flags   = { bold = false, draggable = false },
        padding = 0,
    }
end

-- Background box — sits behind header and rows, sized to fit all active rows
local bg_settings = {
    pos  = { x = settings.pos_x, y = settings.pos_y },
    text = {
        font  = 'Consolas',
        size  = 11,
        color = { alpha = 0, red = 0, green = 0, blue = 0 },
    },
    bg = {
        alpha = 180,
        red   = 0,
        green = 0,
        blue  = 0,
    },
    flags   = { bold = false, draggable = false },
    padding = 6,
}

local bg = texts.new('', bg_settings)

-- Header box — white title text, no background (bg provides it), draggable anchor
local header_settings = {
    pos  = { x = settings.pos_x, y = settings.pos_y },
    text = {
        font  = 'Consolas',
        size  = 11,
        color = { alpha = 255, red = 255, green = 255, blue = 255 },
    },
    bg = {
        alpha = 0,
        red   = 0,
        green = 0,
        blue  = 0,
    },
    flags   = { bold = false, draggable = true },
    padding = 6,
}

local header = texts.new('[Absorb-TP Tracker]', header_settings)

-- Pool of row text objects, positioned relative to the header
local rows = {}
for i = 1, MAX_ROWS do
    local y_offset = settings.pos_y + 20 + (i - 1) * ROW_HEIGHT
    local s = make_base_settings(settings.pos_x + 6, y_offset, 255, 255, 255)
    rows[i] = texts.new('', s)
end

------------------------------------------------------------
-- Position helpers
------------------------------------------------------------

local function apply_position(x, y)
    bg:pos(x, y)
    header:pos(x, y)
    for i = 1, MAX_ROWS do
        rows[i]:pos(x + 6, y + 20 + (i - 1) * ROW_HEIGHT)
    end
end

local function save_position()
    local x, y = header:pos()
    if x and y then
        settings.pos_x = x
        settings.pos_y = y
        config.save(settings)
    end
end

------------------------------------------------------------
-- Helpers
------------------------------------------------------------

local function format_time_ago(t)
    local diff = os.time() - t
    if diff < 60 then
        return string.format('%ds ago', diff)
    elseif diff < 3600 then
        return string.format('%dm%02ds ago', math.floor(diff / 60), diff % 60)
    else
        return string.format('%dh%02dm ago', math.floor(diff / 3600), math.floor((diff % 3600) / 60))
    end
end

------------------------------------------------------------
-- Display refresh
------------------------------------------------------------

local function refresh_display()
    if not display_visible or not in_sortie then
        bg:hide()
        header:hide()
        for i = 1, MAX_ROWS do rows[i]:hide() end
        return
    end

    -- Sort tracker entries by most recent cast
    local sorted = {}
    for name, data in pairs(tracker) do
        sorted[#sorted + 1] = { name = name, data = data }
    end
    table.sort(sorted, function(a, b)
        return a.data.time > b.data.time
    end)

    local active = #sorted

    -- Resize background to cover header + all active rows
    -- Each blank line in bg text adds one row of height
    if active == 0 then
        bg:text('[Absorb-TP Tracker]\n  No data yet.')
        header:text('[Absorb-TP Tracker]')
    else
        local spacer = '\n' .. string.rep(' ', 52)
        bg:text('[Absorb-TP Tracker]' .. string.rep(spacer, active))
        header:text('[Absorb-TP Tracker]')
    end

    bg:show()
    header:show()

    for i = 1, MAX_ROWS do
        local entry = sorted[i]
        if entry then
            local d      = entry.data
            local ago    = format_time_ago(d.time)
            local elapsed = os.time() - d.time
            local recast  = d.recast or DEFAULT_RECAST
            local txt    = string.format('%-16s %4d TP   %s', entry.name, d.amount, ago)
            rows[i]:text(txt)

            -- Color by recast progress:
            --   red    = just cast, still on cooldown (< yellow threshold)
            --   yellow = approaching ready (>= yellow threshold of recast)
            --   green  = ready to cast again (>= full recast)
            if elapsed >= recast then
                rows[i]:color(100, 255, 100)   -- green: ready
            elseif elapsed >= recast * YELLOW_THRESHOLD then
                rows[i]:color(255, 255, 100)   -- yellow: almost ready
            else
                rows[i]:color(255, 80, 80)     -- red: on cooldown
            end

            rows[i]:show()
        else
            rows[i]:text('')
            rows[i]:hide()
        end
    end
end

------------------------------------------------------------
-- Sortie zone tracking
------------------------------------------------------------

-- Updates in_sortie for the given zone id. If we were in Sortie and just left,
-- clear the tracked data so the next session starts fresh.
local function set_sortie_state(zone_id)
    local was_in_sortie = in_sortie
    in_sortie = (zone_id == SORTIE_ZONE_ID)

    if was_in_sortie and not in_sortie then
        tracker = {}
        log('Left Sortie — tracker data cleared.')
    end

    refresh_display()
end

------------------------------------------------------------
-- Coroutine ticker
------------------------------------------------------------

local function start_ticker()
    coroutine.schedule(function()
        while true do
            refresh_display()
            coroutine.sleep(1)
        end
    end, 1)
end

------------------------------------------------------------
-- Packet handling
------------------------------------------------------------

windower.register_event('action', function(act)
    if not in_sortie then return end
    if act.category ~= 4 then return end
    if act.param ~= ABSORB_TP_SPELL_ID then return end

    local actor = windower.ffxi.get_mob_by_id(act.actor_id)
    if not actor then return end

    -- Check self first, then party slots by name
    local in_party = false
    local self = windower.ffxi.get_player()
    if self and self.id == act.actor_id then
        in_party = true
    end
    if not in_party then
        local party = windower.ffxi.get_party()
        for i = 0, 17 do
            local slot = party['p' .. i]
            if slot and slot.name and slot.name == actor.name then
                in_party = true
                break
            end
        end
    end
    if not in_party then return end

    local total_absorbed = 0
    local had_effect     = false

    for _, target in ipairs(act.targets) do
        for _, action in ipairs(target.actions) do
            if action.message == MSG_ABSORB then
                total_absorbed = total_absorbed + action.param
                had_effect = true
            elseif action.message == MSG_RESIST then
                had_effect = true
            end
        end
    end

    if not had_effect then return end

    tracker[actor.name] = {
        time   = os.time(),
        amount = total_absorbed,
        -- Learn recast from the gap between this cast and the previous one.
        -- Keep the previously learned recast if we don't have a prior cast yet.
        recast = (tracker[actor.name] and tracker[actor.name].time)
                 and (os.time() - tracker[actor.name].time)
                 or  (tracker[actor.name] and tracker[actor.name].recast)
                 or  DEFAULT_RECAST,
    }

    windower.add_to_chat(104, string.format(
        '[AbsorbTP] %s absorbed %d TP.', actor.name, total_absorbed
    ))

    -- If any target is a notable NM, announce the drained amount to party chat
    for _, target in ipairs(act.targets) do
        local mob = windower.ffxi.get_mob_by_id(target.id)
        if mob and NOTABLE_NMS[mob.name] then
            for _, action in ipairs(target.actions) do
                if action.message == MSG_ABSORB then
                    windower.send_command('input /p ' .. action.param .. ' TP absorbed from ' .. mob.name)
                end
            end
        end
    end

    refresh_display()
end)

------------------------------------------------------------
-- Commands
------------------------------------------------------------

windower.register_event('addon command', function(cmd, ...)
    cmd = (cmd or ''):lower()
    local args = {...}

    if cmd == '' or cmd == 'toggle' then
        display_visible = not display_visible
        refresh_display()
        log(display_visible and 'Display shown.' or 'Display hidden.')

    elseif cmd == 'reset' then
        tracker = {}
        refresh_display()
        log('Tracker data cleared.')

    elseif cmd == 'pos' then
        local sub = (args[1] or ''):lower()
        if sub == 'save' then
            save_position()
            log(string.format('Position saved: x=%d, y=%d', settings.pos_x, settings.pos_y))
        elseif sub == 'set' and args[2] and args[3] then
            local x, y = tonumber(args[2]), tonumber(args[3])
            if x and y then
                apply_position(x, y)
                settings.pos_x = x
                settings.pos_y = y
                config.save(settings)
                log(string.format('Position set and saved: x=%d, y=%d', x, y))
            else
                log('Usage: //atp pos set <x> <y>  (numbers only)')
            end
        else
            log('Usage:')
            log('  //atp pos save        - save current dragged position')
            log('  //atp pos set <x> <y> - move and save to exact coords')
        end

    elseif cmd == 'help' then
        log('AbsorbTPTracker commands:')
        log('  //atp              - toggle display')
        log('  //atp reset        - clear tracked data')
        log('  //atp pos save     - save current dragged position')
        log('  //atp pos set x y  - move box to exact coordinates')
        log('  //atp help         - show this help')

    else
        log('Unknown command: ' .. cmd .. '. Type //atp help for usage.')
    end
end)

------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------

windower.register_event('load', function()
    apply_position(settings.pos_x, settings.pos_y)
    set_sortie_state(windower.ffxi.get_info().zone)
    start_ticker()
    log('AbsorbTPTracker loaded. Type //atp help for commands.')
end)

windower.register_event('unload', function()
    save_position()
    bg:destroy()
    header:destroy()
    for i = 1, MAX_ROWS do rows[i]:destroy() end
end)

windower.register_event('login', function()
    tracker = {}
    set_sortie_state(windower.ffxi.get_info().zone)
end)

windower.register_event('logout', function()
    save_position()
    tracker = {}
    refresh_display()
end)

-- Fires whenever the character zones. This is what detects entering/leaving
-- Sortie during a play session (login/load only cover session start).
windower.register_event('zone change', function(new_zone_id, old_zone_id)
    set_sortie_state(new_zone_id)
end)

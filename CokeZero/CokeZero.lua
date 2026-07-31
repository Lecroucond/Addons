--[[
    CokeZero - Windower 4 addon for FFXI
    Tracks Frontier Sodas in inventory and automatically uses another
    when the Regain effect wears off. Shows an on-screen status window.
    If an attempt is blocked (mid-cast, mid-weaponskill), it retries
    every few seconds until Regain actually lands.

    Install: put this file in Windower4/addons/CokeZero/CokeZero.lua
    Load:    //lua load cokezero

    Commands:
        //soda          - show status (on/off, soda count, Regain up/down)
        //soda on       - enable auto-use
        //soda off      - disable auto-use
        //soda use      - use a soda right now
        //soda warn <n> - warn when soda count drops to n or below (default 2)
        //soda show     - show the on-screen window
        //soda hide     - hide the on-screen window

    Auto-use disables itself once Aminon is defeated (detected from the
    battle log "defeats Aminon" line). Use //soda on to re-arm it.

    The window is draggable with the mouse; its position is saved.
]]

_addon.name     = 'CokeZero'
_addon.author   = 'Lecro'
_addon.version  = '1.2'
_addon.commands = {'cokezero','zero'}

local texts  = require('texts')
local config = require('config')

local SODA_ID      = 5944  -- Frontier Soda
local REGAIN_ID    = 170   -- Regain status effect
local BOSS_NAME    = 'Aminon'        -- stop auto-using sodas once this mob dies
local BOSS_PATTERN = 'efeats ' .. BOSS_NAME  -- matches "<attacker> defeats Aminon."
local USE_DELAY    = 2     -- seconds to wait after buff drops before first attempt
local RETRY_DELAY  = 3     -- seconds between attempts until Regain lands
local MAX_ATTEMPTS = 10    -- give up after this many tries per cycle
local INVENTORY    = 0     -- main inventory bag (items must be here to use)

local enabled     = true
local boss_dead   = false  -- set true once Aminon's defeat message is seen
local warn_at     = 2
local pending_use = false  -- a use/verify/retry cycle is in progress
local attempts    = 0

-- ---------------------------------------------------------------- GUI setup
local defaults = {}
defaults.pos     = {x = 100, y = 300}
defaults.padding = 6
defaults.text    = {size = 10, font = 'Consolas', red = 255, green = 255, blue = 255}
defaults.bg      = {alpha = 180, red = 20, green = 20, blue = 30}
defaults.flags   = {draggable = true}
defaults.visible = true

local settings = config.load(defaults)
local display  = texts.new('', settings)
display:show()

local function msg(text)
    windower.add_to_chat(207, '[CokeZero] ' .. text)
end

-- Count Frontier Sodas in main inventory
local function soda_count()
    local count = 0
    local bag = windower.ffxi.get_items(INVENTORY)
    if not bag then return 0 end
    for _, item in ipairs(bag) do
        if type(item) == 'table' and item.id == SODA_ID then
            count = count + (item.count or 1)
        end
    end
    return count
end

-- Is Regain currently active?
local function has_regain()
    local player = windower.ffxi.get_player()
    if not player then return false end
    for _, buff in ipairs(player.buffs) do
        if buff == REGAIN_ID then return true end
    end
    return false
end

-- Safe to use an item? (not dead, zoning, or in a cutscene)
local function can_act()
    local player = windower.ffxi.get_player()
    if not player then return false end
    local s = player.status
    -- 0 = idle, 1 = engaged; 2/3 = dead, 4 = cutscene/event
    return s == 0 or s == 1
end

-- Build the window text with inline colors
local function update_display()
    if not settings.visible or not windower.ffxi.get_info().logged_in then
        display:hide()
        return
    end

    local count  = soda_count()
    local regain = has_regain()

    local count_col  = count == 0 and '\\cs(255,80,80)'
                    or count <= warn_at and '\\cs(255,200,80)'
                    or '\\cs(120,255,120)'
    local auto_col   = enabled and '\\cs(120,255,120)' or '\\cs(255,80,80)'
    local regain_col = regain  and '\\cs(120,220,255)' or '\\cs(160,160,160)'
    local regain_txt = regain and 'ACTIVE' or (pending_use and 'using...' or 'down')

    display:text(
        '\\cs(255,255,255)SodaWatch\\cr\n'
        .. 'Sodas:    ' .. count_col .. tostring(count) .. '\\cr\n'
        .. 'Auto-use: ' .. auto_col .. (enabled and 'ON' or 'OFF') .. '\\cr\n'
        .. 'Regain:   ' .. regain_col .. regain_txt .. '\\cr'
    )
    display:show()
end

-- Refresh the window twice a second (cheap; avoids event bookkeeping)
local last_update = 0
windower.register_event('prerender', function()
    local now = os.clock()
    if now - last_update >= 0.5 then
        last_update = now
        update_display()
    end
end)

-- ---------------------------------------------------------------- core logic
-- Attempt to drink a soda, then verify Regain landed; if something blocked
-- the item (casting, weaponskill animation), retry until it sticks.
local attempt_soda

attempt_soda = function(manual)
    if boss_dead and not manual then
        pending_use = false
        return
    end
    if not enabled and not manual then
        pending_use = false
        return
    end
    if has_regain() then
        pending_use = false
        if manual then msg('Regain is already active.') end
        return
    end

    local count = soda_count()
    if count == 0 then
        msg('Out of Frontier Sodas! Auto-use disabled.')
        enabled = false
        pending_use = false
        update_display()
        return
    end

    attempts = attempts + 1
    if attempts > MAX_ATTEMPTS then
        msg('Could not use a soda after ' .. MAX_ATTEMPTS .. ' tries. Use //soda use to retry.')
        pending_use = false
        return
    end

    if can_act() then
        windower.chat.input('/item "Frontier Soda" <me>')
        if attempts == 1 then
            msg('Using Frontier Soda...')
        end
    end

    -- Verify it landed; if not (mid-cast, mid-WS, etc.), try again.
    coroutine.schedule(function()
        if has_regain() then
            pending_use = false
            local remaining = soda_count()
            msg('Regain is up. ' .. remaining .. ' soda' .. (remaining == 1 and '' or 's') .. ' remaining.')
            if remaining <= warn_at and remaining > 0 then
                msg('Warning: only ' .. remaining .. ' left!')
            end
        else
            attempt_soda(manual)
        end
    end, RETRY_DELAY)
end

local function start_cycle(manual)
    if pending_use then
        if manual then msg('Already trying to use a soda.') end
        return
    end
    pending_use = true
    attempts = 0
    attempt_soda(manual)
end

-- Fires when any buff wears off
windower.register_event('lose buff', function(buff_id)
    if buff_id ~= REGAIN_ID or not enabled or pending_use then return end
    pending_use = true
    attempts = 0
    coroutine.schedule(function()
        -- re-check: another Regain source may have reapplied it
        if enabled and not has_regain() then
            attempt_soda(false)
        else
            pending_use = false
        end
    end, USE_DELAY)
end)

-- Reset state when zoning so a stale cycle can't linger
windower.register_event('zone change', function()
    pending_use = false
end)

-- Stop auto-using sodas once Aminon is defeated (battle log line
-- looks like "<attacker> defeats Aminon."). Manual //soda use still works.
windower.register_event('chat message', function(message, original_message, message_mode, gm_flag)
    if boss_dead then return end
    if message:find(BOSS_PATTERN, 1, true) then
        boss_dead = true
        enabled   = false
        pending_use = false
        msg(BOSS_NAME .. ' has been defeated. Auto-use disabled.')
        update_display()
    end
end)

windower.register_event('addon command', function(cmd, arg)
    cmd = cmd and cmd:lower() or 'status'
    if cmd == 'on' then
        enabled = true
        boss_dead = false
        msg('Auto-use enabled.')
    elseif cmd == 'off' then
        enabled = false
        msg('Auto-use disabled.')
    elseif cmd == 'use' then
        start_cycle(true)
    elseif cmd == 'warn' then
        warn_at = tonumber(arg) or warn_at
        msg('Will warn at ' .. warn_at .. ' sodas or fewer.')
    elseif cmd == 'show' then
        settings.visible = true
        settings:save()
        msg('Window shown.')
    elseif cmd == 'hide' then
        settings.visible = false
        settings:save()
        display:hide()
        msg('Window hidden.')
    else
        msg('Auto-use: ' .. (enabled and 'ON' or 'OFF')
            .. ' | Sodas in inventory: ' .. soda_count()
            .. ' | Regain: ' .. (has_regain() and 'active' or 'down'))
    end
    update_display()
end)

windower.register_event('load', function()
    if windower.ffxi.get_info().logged_in then
        msg('Loaded. ' .. soda_count() .. ' Frontier Sodas in inventory. Auto-use is ON.')
        update_display()
    end
end)

windower.register_event('login', update_display)
windower.register_event('logout', function() display:hide() end)

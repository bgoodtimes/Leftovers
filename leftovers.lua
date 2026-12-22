--[[
* leftovers - see what you can craft from the items gathering dust on your characters
* Copyright (C) 2026 bgoodtimes
*
* This program is free software: you can redistribute it and/or modify it under
* the terms of the GNU General Public License as published by the Free Software
* Foundation, either version 3 of the License, or (at your option) any later
* version. It comes with no warranty; see the LICENSE file for the full terms.
*
* It reads your bags and lists the recipes they can make. That is all: it never
* sends anything to the server and never uses, moves, buys or sells an item.
*
* Nothing is checked until Refresh is pressed. The bags are read once, then the
* recipe list is compared a small batch per frame so the game doesn't hitch.
*
* The client only knows the bags of the character that is logged in, so each
* character leaves a snapshot in config/addons/leftovers/bags_<Name>.txt (on
* refresh, zoning, logout and unload) for the others to read:
*
*   leftovers-bags 1
*   name <Name>
*   at <os.time()>
*   <container> <itemId> <count>      (one line per occupied slot)
*   end
]]--

addon.name    = 'leftovers'
addon.author  = 'bgoodtimes'
addon.version = '1.0'
addon.desc    = 'Lists what you can craft from the items your characters already have.'

require('common')
local bit = require('bit')
local imgui = require('imgui')
local settings = require('settings')
local recipesBySkill = require('data.recipesBySkill')

local BATCH      = 200     -- recipes compared per frame, at most...
local BATCH_TIME = 0.002   -- ...and stop early once a frame has spent this long (s)
local PER_PAGE   = 20      -- rows listed at once

-- wardrobes only hold gear, and temporary items can't be synthed, so neither is read
local BAGS = {
    { id = 0, name = 'bag' },
    { id = 1, name = 'Safe' },
    { id = 9, name = 'Safe 2' },
    { id = 2, name = 'Storage' },
    { id = 4, name = 'Locker' },
    { id = 5, name = 'Satchel' },
    { id = 6, name = 'Sack' },
    { id = 7, name = 'Case' },
}
local BAG_NAME = {}
for _, b in ipairs(BAGS) do BAG_NAME[b.id] = b.name end

-- HQ crystals work wherever the plain one does
local CRYSTALS = {
    [4238] = 4096, [4239] = 4097, [4240] = 4098, [4241] = 4099,
    [4242] = 4100, [4243] = 4101, [4244] = 4102, [4245] = 4103,
    [6506] = 4096, [6507] = 4097, [6508] = 4098, [6509] = 4099,
    [6510] = 4100, [6511] = 4101, [6512] = 4102, [6513] = 4103,
}

local SKILLS = {
    'Woodworking', 'Smithing', 'Goldsmithing', 'Clothcraft',
    'Leathercraft', 'Bonecraft', 'Alchemy', 'Cooking',
}
local SKILL_REACH = 14         -- a recipe up to this far above your skill is still listed

local SLOT_BAZAAR   = 25       -- slot flag: up for sale in your bazaar, so not usable
local F_MAILACCOUNT = 0x0010   -- item flag: may be delivered within one account
local F_NOSEND      = 0x6000   -- item flags: no delivery / no trade

-- level: whose items a group may use (1 main bag, 2 this character, 3 everyone ticked)
local GROUPS = {
    { key = 'ready', level = 1, label = 'Ready now',            hint = 'everything is in your main bag' },
    { key = 'move',  level = 2, label = 'Move items',           hint = 'you have it all, but some is in storage' },
    { key = 'alt',   level = 3, label = 'On another character', hint = 'needs items from a ticked character' },
}
local LEVEL = {}
for _, g in ipairs(GROUPS) do LEVEL[g.key] = g.level end

local GOOD = { 0.45, 0.85, 0.50, 1.0 }
local WARN = { 0.95, 0.75, 0.35, 1.0 }
local BAD  = { 0.95, 0.45, 0.45, 1.0 }
local DIM  = { 0.65, 0.65, 0.68, 1.0 }

-- per character: use / otherAccount are keyed by the other characters' names.
-- (don't name a field "sort", "map"...: T tables already have those as methods)
local defaults = T{
    use = T{},                 -- [name] = true: count their items
    otherAccount = T{},        -- [name] = true: they are on a different account
    ableOnly = T{ true },      -- hide what your skill / key items rule out
    sortBy = T{ 'slots' },     -- 'slots' = item slots freed, 'count' = how many you can make
}
local options = settings.load(defaults)

local isOpen = { true }
local flat = nil               -- every recipe in one array
local alts, altNames = {}, {}  -- [name] = { at, items = { { container, id, count } } }, and sorted names
local altsFor = nil            -- who was logged in when that list was made
local refs = {}                -- [label] = { bool } for the per-character checkboxes
local job = nil                -- the comparison in progress
local result = nil             -- the last finished one
local group = 'ready'
local page = 1
local view = nil               -- [groupKey] = filtered + sorted rows, nil = rebuild
local note = nil               -- one-line problem shown under the button

local loading = false          -- zoning / logging in: the bags are still arriving
local loadT, finishT = 0, nil
local bagPacketT = nil         -- os.clock() of the last bag change not yet looked at
local sigCheckT = 0
local kiTables = {}            -- [tableIndex] = 64-byte string of owned key item bits

--------------------------------------------------------------------------------
-- small helpers
--------------------------------------------------------------------------------

local function Dim(text) imgui.TextColored(DIM, text) end

local function Plural(n, word) return ('%i %s%s'):format(n, word, n == 1 and '' or 's') end

local function PlayerName()
    local e = GetPlayerEntity()
    local n = e and e.Name or nil
    if n == nil or n == '' then return nil end
    return n
end

local function AgeText(at)
    local s = math.max(0, os.time() - (tonumber(at) or 0))
    if s < 60 then return 'just now' end
    if s < 3600 then return ('%im ago'):format(math.floor(s / 60)) end
    if s < 86400 then return ('%ih ago'):format(math.floor(s / 3600)) end
    return ('%id ago'):format(math.floor(s / 86400))
end

local itemCache = {}
local function Item(id)
    local c = itemCache[id]
    if c ~= nil then return c end
    local it = AshitaCore:GetResourceManager():GetItemById(id)
    if it == nil then return { name = '#' .. tostring(id), flags = 0, stack = 1 } end
    c = {
        name  = (it.Name ~= nil and it.Name[1] ~= nil and it.Name[1] ~= '') and it.Name[1] or ('#' .. tostring(id)),
        flags = tonumber(it.Flags) or 0,
        stack = math.max(1, tonumber(it.StackSize) or 1),
    }
    itemCache[id] = c
    return c
end

-- can this item be sent to you from another character?
local function CanSend(id, sameAccount)
    local f = Item(id).flags
    return bit.band(f, F_NOSEND) == 0 or (sameAccount and bit.band(f, F_MAILACCOUNT) ~= 0)
end

local function SkillLevel(i)
    local ok, v = pcall(function()
        return AshitaCore:GetMemoryManager():GetPlayer():GetCraftSkill(i):GetSkill()
    end)
    return ok and tonumber(v) or 0
end

-- the game's own table first, then the lists the server sends (packet 0x055)
local function HasKeyItem(id)
    local ok, has = pcall(function()
        return AshitaCore:GetMemoryManager():GetPlayer():HasKeyItem(id)
    end)
    if ok and has == true then return true end
    local t = kiTables[math.floor(id / 512)]
    local b = t ~= nil and t:byte(math.floor((id % 512) / 8) + 1) or nil
    return b ~= nil and bit.band(bit.rshift(b, id % 8), 1) == 1
end

-- have the bags finished arriving since the last zone / login?
local function BagsReady()
    if loading then
        local now = os.clock()
        if (finishT ~= nil and now - finishT > 2) or now - loadT > 30 then loading = false end
    end
    return not loading
end

--------------------------------------------------------------------------------
-- reading bags, and the per-character snapshots
--------------------------------------------------------------------------------

local function Dir()
    return (tostring(AshitaCore:GetInstallPath()):gsub('[/\\]+$', '')) .. '/config/addons/leftovers'
end

-- every occupied slot as { container, id, count }, plus a fingerprint of the lot
local function ReadBags()
    local out, sig = {}, 0
    local inv = AshitaCore:GetMemoryManager():GetInventory()
    if inv == nil then return out, sig end
    for _, b in ipairs(BAGS) do
        for i = 1, (inv:GetContainerCountMax(b.id) or 0) do
            local slot = inv:GetContainerItem(b.id, i)
            if slot ~= nil then
                local id, n = slot.Id, slot.Count
                if id > 0 and id < 65535 and n > 0 and slot.Flags ~= SLOT_BAZAAR then
                    out[#out + 1] = { b.id, id, n }
                    sig = (sig + id * ((b.id + 3) * 1009 + n * 7919)) % 2147483647
                end
            end
        end
    end
    return out, sig
end

local function SnapshotPath(name)
    return Dir() .. '/bags_' .. name .. '.txt'
end

local function SaveSnapshot(name, items)
    if name == nil or not name:match('^%w+$') or #items == 0 then return end
    local lines = { 'leftovers-bags 1', 'name ' .. name, 'at ' .. os.time() }
    for _, it in ipairs(items) do
        lines[#lines + 1] = ('%i %i %i'):format(it[1], it[2], it[3])
    end
    lines[#lines + 1] = 'end'

    -- written beside the old one and swapped in, so a crash can't leave half a file
    if not ashita.fs.exists(Dir()) then ashita.fs.create_directory(Dir()) end
    local path = SnapshotPath(name)
    local f = io.open(path .. '.tmp', 'w')
    if f == nil then return end
    f:write(table.concat(lines, '\n') .. '\n')
    f:close()
    os.remove(path)
    os.rename(path .. '.tmp', path)
end

local function LoadSnapshot(name)
    local f = io.open(SnapshotPath(name), 'r')
    if f == nil then return nil end
    local text = f:read('*a')
    f:close()
    if not text:match('^leftovers%-bags 1') or not text:match('\nend%s*$') then return nil end
    local snap = { at = tonumber(text:match('\nat (%d+)')) or 0, items = {} }
    for c, id, n in text:gmatch('\n(%d+) (%d+) (%d+)') do
        snap.items[#snap.items + 1] = { tonumber(c), tonumber(id), tonumber(n) }
    end
    return snap
end

-- every other character with a snapshot in this game folder
local function LoadAlts(me)
    alts, altNames, altsFor = {}, {}, me
    local ok, files = pcall(ashita.fs.get_directory, Dir(), 'bags_.*\\.txt')
    if not ok or files == nil then return end
    for _, file in pairs(files) do
        local name = tostring(file):match('bags_(%w+)%.txt$')
        if name ~= nil and name ~= me and alts[name] == nil then
            local snap = LoadSnapshot(name)
            if snap ~= nil then
                alts[name] = snap
                altNames[#altNames + 1] = name
            end
        end
    end
    table.sort(altNames)
end

-- save the logged-in character's bags for the others; silent when it can't
local function Snapshot()
    pcall(function()
        local me = PlayerName()
        if me == nil or not BagsReady() then return end
        SaveSnapshot(me, (ReadBags()))
    end)
end

--------------------------------------------------------------------------------
-- the comparison
--------------------------------------------------------------------------------

-- what one synth of `r` uses: fills ids[] / cnt[] and returns how many entries
-- (the crystal is always the first)
local function Needs(r, ids, cnt)
    ids[1], cnt[1] = r.crystal, 1
    local n = 1
    for _, id in ipairs(r.ingredients) do
        local at = nil
        for k = 2, n do
            if ids[k] == id then at = k break end
        end
        if at ~= nil then
            cnt[at] = cnt[at] + 1
        else
            n = n + 1
            ids[n], cnt[n] = id, 1
        end
    end
    return n
end

local ids, cnt = {}, {}        -- scratch, reused for every recipe

local function Times(stock, n)
    local best = nil
    for k = 1, n do
        local t = math.floor((stock[ids[k]] or 0) / cnt[k])
        if best == nil or t < best then best = t end
        if best == 0 then return 0 end
    end
    return best or 0
end

-- item slots emptied by making all of them (smallest stacks first), less the
-- slots a normal-quality result takes up
local function SlotsFreed(r, n, times, level)
    local freed = 0
    for k = 1, n do
        local left = cnt[k] * times
        for _, s in ipairs(job.slots[ids[k]] or {}) do
            if s.level <= level then
                if left < s.count then break end
                left = left - s.count
                freed = freed + 1
            end
        end
    end
    return freed - math.ceil(r.count * times / Item(r.result).stack)
end

local function Able(r)
    for i, level in ipairs(r.skills) do
        if level > 0 and job.skills[i] + SKILL_REACH <= level then return false end
    end
    return r.keyItem == 0 or HasKeyItem(r.keyItem)
end

local function AddRow(r, key, n, times)
    local sorted = {}
    for i, id in ipairs(r.ingredients) do sorted[i] = id end
    table.sort(sorted)
    local uid = ('%i|%i|%s'):format(r.result, r.crystal, table.concat(sorted, ','))
    if job.seen[uid] then return end
    job.seen[uid] = true
    local list = job.rows[key]
    list[#list + 1] = {
        r = r, uid = uid, name = Item(r.result).name, times = times, able = Able(r),
        slots = SlotsFreed(r, n, times, LEVEL[key]),
        withStorage = key == 'ready' and Times(job.stock[2], n) or nil,
    }
end

local function Compare(r)
    local n = Needs(r, ids, cnt)
    for _, g in ipairs(GROUPS) do
        local t = Times(job.stock[g.level], n)
        if t > 0 then AddRow(r, g.key, n, t) return end
    end
end

local function Start()
    note = nil
    local me = PlayerName()
    if me == nil then note = 'log a character in first' return end
    if not BagsReady() then note = 'your bags are still loading - try again in a few seconds' return end

    if flat == nil then
        flat = {}
        for _, chunk in ipairs(recipesBySkill) do
            for _, r in ipairs(chunk) do flat[#flat + 1] = r end
        end
    end

    local items, sig = ReadBags()
    bagPacketT = nil
    pcall(SaveSnapshot, me, items)
    LoadAlts(me)

    job = {
        who = me, at = os.time(), sig = sig, i = 0, seen = {}, skills = {},
        stock = { {}, {}, {} },          -- per level: [itemId] = count
        slots = {},                      -- [itemId] = { { count, level } }
        where = {},                      -- [itemId] = { { text, count, sendable } }
        rows = { ready = {}, move = {}, alt = {} },
    }
    for i = 1, #SKILLS do job.skills[i] = SkillLevel(i) end

    local function add(rawId, n, level, text, usable)
        local id = CRYSTALS[rawId] or rawId
        if usable then
            for l = level, 3 do job.stock[l][id] = (job.stock[l][id] or 0) + n end
            local s = job.slots[id]
            if s == nil then s = {} job.slots[id] = s end
            s[#s + 1] = { count = n, level = level }
        end
        local w = job.where[id]
        if w == nil then w = {} job.where[id] = w end
        for _, p in ipairs(w) do
            if p.text == text and p.sendable == usable then p.count = p.count + n return end
        end
        w[#w + 1] = { text = text, count = n, sendable = usable }
    end

    for _, it in ipairs(items) do
        add(it[2], it[3], it[1] == 0 and 1 or 2, BAG_NAME[it[1]] or '?', true)
    end
    for _, name in ipairs(altNames) do
        if options.use[name] == true then
            local same = options.otherAccount[name] ~= true
            for _, it in ipairs(alts[name].items) do
                add(it[2], it[3], 3, ('%s (%s)'):format(name, BAG_NAME[it[1]] or '?'), CanSend(it[2], same))
            end
        end
    end
    for _, s in pairs(job.slots) do
        table.sort(s, function(a, b) return a.count < b.count end)
    end
end

-- called every frame; does nothing unless a refresh is under way
local function Tick()
    if job == nil then return end
    local t0, done = os.clock(), 0
    while job.i < #flat and done < BATCH do
        job.i = job.i + 1
        done = done + 1
        Compare(flat[job.i])
        if done % 25 == 0 and os.clock() - t0 > BATCH_TIME then return end
    end
    if job.i >= #flat then
        result, job = job, nil
        view, page = nil, 1
    end
end

--------------------------------------------------------------------------------
-- the window
--------------------------------------------------------------------------------

local function BuildView()
    local ableOnly = options.ableOnly[1]
    local first, second = 'slots', 'times'
    if options.sortBy[1] == 'count' then first, second = second, first end
    view = {}
    for _, g in ipairs(GROUPS) do
        local list = {}
        for _, row in ipairs(result.rows[g.key]) do
            if row.able or not ableOnly then list[#list + 1] = row end
        end
        table.sort(list, function(a, b)
            if a[first] ~= b[first] then return a[first] > b[first] end
            if a[second] ~= b[second] then return a[second] > b[second] end
            if a.name ~= b.name then return a.name < b.name end
            return a.uid < b.uid
        end)
        view[g.key] = list
    end
end

-- have the bags changed since the list was made? Only looked at after the game
-- has said so, once things go quiet, and at most every two seconds.
local function Stale()
    if result.stale then return true end
    local now = os.clock()
    if bagPacketT ~= nil and now - bagPacketT > 1 and now - sigCheckT > 2 and BagsReady() then
        sigCheckT, bagPacketT = now, nil
        local _, sig = ReadBags()
        result.stale = (sig ~= result.sig)
    end
    return result.stale
end

local function DrawRow(row)
    local r = row.r
    imgui.PushID(row.uid)
    local label = ('%s x%i   %s'):format(row.name, r.count, Plural(row.times, 'synth'))
    if row.withStorage ~= nil and row.withStorage > row.times then
        label = ('%s (%i with storage)'):format(label, row.withStorage)
    end
    local open = imgui.TreeNode(label .. '###row')
    if row.slots > 0 then
        imgui.SameLine()
        imgui.TextColored(GOOD, 'frees ' .. Plural(row.slots, 'slot'))
    end

    if open then
        for i, level in ipairs(r.skills) do
            if level > 0 then
                local have = result.skills[i]
                imgui.TextColored(have + SKILL_REACH > level and DIM or BAD,
                    ('%s %i (yours: %i)'):format(SKILLS[i], level, have))
            end
        end
        if r.keyItem > 0 then
            local name = AshitaCore:GetResourceManager():GetString('keyitems.names', r.keyItem)
            imgui.TextColored(HasKeyItem(r.keyItem) and DIM or BAD, 'key item: ' .. tostring(name or r.keyItem))
        end

        local need, per = {}, {}
        for k = 1, Needs(r, need, per) do
            local id = need[k]
            local places = {}
            for _, p in ipairs(result.where[id] or {}) do
                places[#places + 1] = ('%i %s%s'):format(p.count, p.text, p.sendable and '' or " - can't be sent")
            end
            local inBag = (result.stock[1][id] or 0) >= per[k]
            imgui.PushStyleColor(ImGuiCol_Text, inBag and GOOD or WARN)
            imgui.TextWrapped(('%i x %s:  %s'):format(per[k], Item(id).name, table.concat(places, ', ')))
            imgui.PopStyleColor()
        end
        imgui.TreePop()
    end
    imgui.PopID()
end

-- a checkbox bound to options[field][name]; true when clicked
local function NameCheckbox(label, field, name)
    local key = field .. name
    local ref = refs[key]
    if ref == nil then ref = { false } refs[key] = ref end
    ref[1] = options[field][name] == true
    if imgui.Checkbox(('%s##%s'):format(label, key), ref) then
        options[field][name] = ref[1]
        settings.save()
        return true
    end
    return false
end

local function DrawCharacters(me)
    local changed = false
    Dim('Counting items on:')
    imgui.Text(me or 'nobody logged in')
    for _, name in ipairs(altNames) do
        if NameCheckbox(name, 'use', name) then changed = true end
        imgui.SameLine()
        Dim('as of ' .. AgeText(alts[name].at))
        if options.use[name] == true then
            imgui.SameLine()
            if NameCheckbox('different account', 'otherAccount', name) then changed = true end
        end
    end
    if #altNames == 0 then
        imgui.PushStyleColor(ImGuiCol_Text, DIM)
        imgui.TextWrapped('Your other characters show up here once each has logged in with Leftovers loaded.')
        imgui.PopStyleColor()
    end
    if changed and (result ~= nil or job ~= nil) then Start() end
end

local function DrawList()
    if imgui.Checkbox('only what my skill and key items allow##able', options.ableOnly) then
        view, page = nil, 1
        settings.save()
    end
    Dim('sort by')
    imgui.SameLine()
    for i, s in ipairs({ { 'slots', 'slots freed' }, { 'count', 'how many' } }) do
        if i > 1 then imgui.SameLine() end
        if imgui.RadioButton(s[2] .. '##sort' .. i, options.sortBy[1] == s[1]) then
            options.sortBy[1] = s[1]
            view, page = nil, 1
            settings.save()
        end
    end
    imgui.Separator()

    if view == nil then BuildView() end
    for i, g in ipairs(GROUPS) do
        if imgui.RadioButton(('%s (%i)###group%i'):format(g.label, #view[g.key], i), group == g.key) then
            group, page = g.key, 1
        end
        imgui.SameLine()
        Dim(g.hint)
    end
    imgui.Separator()

    local list = view[group]
    if #list == 0 then Dim('nothing in this group') return end
    local pages = math.ceil(#list / PER_PAGE)
    page = math.max(1, math.min(page, pages))
    for i = (page - 1) * PER_PAGE + 1, math.min(#list, page * PER_PAGE) do
        DrawRow(list[i])
    end
    if pages > 1 then
        if imgui.SmallButton('< prev##prev') then page = math.max(1, page - 1) end
        imgui.SameLine()
        Dim(('page %i of %i'):format(page, pages))
        imgui.SameLine()
        if imgui.SmallButton('next >##next') then page = math.min(pages, page + 1) end
    end
end

local function DrawBody()
    local me = PlayerName()

    -- another character logged in: the old list isn't theirs
    if me ~= nil then
        if result ~= nil and result.who ~= me then result, view = nil, nil end
        if job ~= nil and job.who ~= me then job = nil end
        if altsFor ~= me then LoadAlts(me) end
    end

    DrawCharacters(me)
    imgui.Separator()

    if job ~= nil then
        Dim(('checking recipes... %i%%'):format(math.floor(100 * job.i / math.max(1, #flat))))
    else
        if imgui.Button('Refresh##refresh') then Start() end
        if result ~= nil then
            imgui.SameLine()
            if Stale() then
                imgui.TextColored(WARN, 'your bags have changed - refresh to update')
            else
                Dim('checked ' .. AgeText(result.at))
            end
        end
    end
    if note ~= nil then imgui.TextColored(WARN, note) end

    if result ~= nil then
        DrawList()
    elseif job == nil then
        Dim('Press Refresh to see what you can make.')
    end
end

--------------------------------------------------------------------------------
-- events
--------------------------------------------------------------------------------

settings.register('settings', 'settings_update', function(s)
    if s ~= nil then options = s end
end)

ashita.events.register('d3d_present', 'present_cb', function()
    Tick()
    if not isOpen[1] then return end
    imgui.SetNextWindowSize({ 540, 560 }, ImGuiCond_FirstUseEver)
    imgui.SetNextWindowSizeConstraints({ 460, 200 }, { FLT_MAX, FLT_MAX })
    if imgui.Begin('Leftovers', isOpen) then DrawBody() end
    imgui.End()
end)

-- watches zoning and bag changes; never blocks or alters a packet
ashita.events.register('packet_in', 'packet_in_cb', function(e)
    local id = e.id
    if id == 0x00B then
        Snapshot()               -- leaving the zone / logging out: the bags are still intact here
    elseif id == 0x00A then
        loading, loadT, finishT = true, os.clock(), nil
        kiTables = {}
    elseif id >= 0x01D and id <= 0x020 then
        bagPacketT = os.clock()
        if loading and id == 0x01D then finishT = bagPacketT end
    elseif id == 0x055 and #e.data >= 134 then
        kiTables[e.data:byte(133) + e.data:byte(134) * 256] = e.data:sub(5, 68)
    end
end)

ashita.events.register('command', 'command_cb', function(e)
    local cmd = (e.command:args()[1] or ''):lower()
    if cmd ~= '/leftovers' and cmd ~= '/lo' then return end
    e.blocked = true
    isOpen[1] = not isOpen[1]
end)

ashita.events.register('unload', 'unload_cb', function()
    settings.save()
    Snapshot()
end)

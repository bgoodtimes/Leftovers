--[[
* leftovers - which key items the character owns.
*
* Some servers have crafting key items the client doesn't know about, so the
* game's own answer (Player:HasKeyItem) is "no" even when you have one. The
* server does say: packet 0x055 carries the full lists (tables of 512, one bit
* each) on every zone-in, and again when one changes. They are only sent then, so
* they are kept in config/addons/leftovers/keyitems_<character id>.txt -
* otherwise they would be forgotten until the next zone whenever the addon loads.
*
* File: one "<table> <128 hex digits>" line per list.
]]--

local bit = require('bit')

local M = {}

local dir = '.'
local owner = nil          -- server id of the character the lists belong to
local tables = {}          -- [table index] = 64-byte string of "owned" bits
local dirtyAt = nil        -- os.clock() of the last change not saved yet
local version = 0          -- goes up whenever the lists change

local function Path(id) return ('%s/keyitems_%i.txt'):format(dir, id) end

local function Save()
    if dirtyAt == nil or owner == nil then return end
    dirtyAt = nil
    local lines = {}
    for i = 0, 15 do
        if tables[i] ~= nil then
            lines[#lines + 1] = ('%i %s'):format(i, (tables[i]:gsub('.', function(c) return ('%02x'):format(c:byte()) end)))
        end
    end
    if not ashita.fs.exists(dir) then ashita.fs.create_directory(dir) end
    local f = io.open(Path(owner), 'w')
    if f == nil then return end
    f:write(table.concat(lines, '\n') .. '\n')
    f:close()
end

-- switch to a character; anything the server has already sent for them wins
-- over what was saved
local function SetOwner(id, keep)
    if id == nil or id == 0 or id == owner then return end
    Save()
    if not keep then tables, dirtyAt = {}, nil end
    owner = id
    local f = io.open(Path(id), 'r')
    if f ~= nil then
        for line in f:lines() do
            local i, hex = line:match('^(%d+) (%x+)')
            i = tonumber(i)
            if i ~= nil and #hex == 128 and tables[i] == nil then
                tables[i] = hex:gsub('%x%x', function(h) return string.char(tonumber(h, 16)) end)
            end
        end
        f:close()
    end
    version = version + 1
end

--- true when either the game or the server says it is owned
function M.has(id)
    local ok, game = pcall(function()
        return AshitaCore:GetMemoryManager():GetPlayer():HasKeyItem(id)
    end)
    local t = tables[math.floor(id / 512)]
    local b = t ~= nil and t:byte(math.floor((id % 512) / 8) + 1) or nil
    if ok and game == true then return true end
    return b ~= nil and bit.band(bit.rshift(b, id % 8), 1) == 1
end

--- true once the server's lists are known for this character
function M.known() return next(tables) ~= nil end

function M.version() return version end

function M.packet_in(e)
    if e.id == 0x00A and #e.data >= 8 then
        -- zone-in: names the character before any list arrives
        local a, b, c, d = e.data:byte(5, 8)
        local id = a + b * 256 + c * 65536 + d * 16777216
        SetOwner(id, owner == nil)
    elseif e.id == 0x055 and #e.data >= 134 then
        local i = e.data:byte(133) + e.data:byte(134) * 256
        local bits = e.data:sub(5, 68)
        if i < 16 and tables[i] ~= bits then
            tables[i] = bits
            dirtyAt = os.clock()
            version = version + 1
        end
    end
end

--- every frame: picks up the character after a reload, saves once the lists settle
function M.tick()
    if owner == nil then
        local e = GetPlayerEntity()
        if e ~= nil then SetOwner(e.ServerId, true) end
    end
    if dirtyAt ~= nil and os.clock() - dirtyAt > 1 then Save() end
end

function M.flush() Save() end

function M.configure(path) dir = path end

return M

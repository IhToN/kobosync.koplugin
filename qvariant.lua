--[[ Reader/writer for the Qt QDataStream QVariantMap blobs that Kobo stores in
Event.ExtraData. Only the types seen there are supported; anything else
raises an error, and the caller then leaves the record alone.

A value is a table { t = <Qt type id>, v = <value>, null = 0|1 }.
A map is an array of { key, value } pairs, in the order of the stream. ]]
local bit = require("bit")

local QV = {}
QV.INVALID, QV.BOOL, QV.INT, QV.UINT, QV.MAP, QV.LIST, QV.STRING, QV.BYTES = 0, 1, 2, 3, 8, 9, 10, 12

local NULL_LEN = 4294967295

local function ru32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    if not d then error("qvariant: truncated data") end
    return ((a * 256 + b) * 256 + c) * 256 + d, i + 4
end

local function wu32(n)
    return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

-- UTF-16BE <-> UTF-8, basic plane and surrogate pairs
local function utf16_to_utf8(s)
    local out, i, n = {}, 1, #s
    while i < n do
        local cp = s:byte(i) * 256 + s:byte(i + 1)
        i = i + 2
        if cp >= 0xD800 and cp <= 0xDBFF and i < n then
            local lo = s:byte(i) * 256 + s:byte(i + 1)
            i = i + 2
            cp = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00)
        end
        if cp < 0x80 then
            out[#out + 1] = string.char(cp)
        elseif cp < 0x800 then
            out[#out + 1] = string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
        elseif cp < 0x10000 then
            out[#out + 1] = string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
        else
            out[#out + 1] = string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
                0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
        end
    end
    return table.concat(out)
end

local function utf8_to_utf16(s)
    local out, i, n = {}, 1, #s
    while i <= n do
        local c = s:byte(i)
        local cp
        if c < 0x80 then cp = c; i = i + 1
        elseif c < 0xE0 then cp = (c - 0xC0) * 64 + (s:byte(i + 1) - 0x80); i = i + 2
        elseif c < 0xF0 then cp = ((c - 0xE0) * 64 + (s:byte(i + 1) - 0x80)) * 64 + (s:byte(i + 2) - 0x80); i = i + 3
        else
            cp = (((c - 0xF0) * 64 + (s:byte(i + 1) - 0x80)) * 64 + (s:byte(i + 2) - 0x80)) * 64 + (s:byte(i + 3) - 0x80)
            i = i + 4
        end
        if cp >= 0x10000 then
            cp = cp - 0x10000
            local hi, lo = 0xD800 + math.floor(cp / 1024), 0xDC00 + cp % 1024
            out[#out + 1] = string.char(math.floor(hi / 256), hi % 256, math.floor(lo / 256), lo % 256)
        else
            out[#out + 1] = string.char(math.floor(cp / 256), cp % 256)
        end
    end
    return table.concat(out)
end

local function rstr(s, i)
    local n
    n, i = ru32(s, i)
    if n == NULL_LEN then return nil, i end
    if i + n - 1 > #s then error("qvariant: truncated string") end
    return utf16_to_utf8(s:sub(i, i + n - 1)), i + n
end

local function wstr(v)
    if v == nil then return wu32(NULL_LEN) end
    local e = utf8_to_utf16(v)
    return wu32(#e) .. e
end

local rmap

local function rvar(s, i)
    local t
    t, i = ru32(s, i)
    local null = s:byte(i)
    i = i + 1
    local v
    if t == QV.INVALID then
        v, i = rstr(s, i) -- an invalid variant is followed by an (empty) string
    elseif t == QV.BOOL then
        v = s:byte(i) ~= 0; i = i + 1
    elseif t == QV.INT then
        v, i = ru32(s, i)
        if v >= 2147483648 then v = v - 4294967296 end
    elseif t == QV.UINT then
        v, i = ru32(s, i)
    elseif t == QV.STRING then
        v, i = rstr(s, i)
    elseif t == QV.BYTES then
        local n
        n, i = ru32(s, i)
        if n ~= NULL_LEN then v = s:sub(i, i + n - 1); i = i + n end
    elseif t == QV.MAP then
        v, i = rmap(s, i)
    elseif t == QV.LIST then
        local n
        n, i = ru32(s, i)
        v = {}
        for k = 1, n do v[k], i = rvar(s, i) end
    else
        error("qvariant: unsupported type " .. t)
    end
    return { t = t, v = v, null = null }, i
end

function rmap(s, i)
    local n
    n, i = ru32(s, i)
    local m = {}
    for k = 1, n do
        local key, value
        key, i = rstr(s, i)
        value, i = rvar(s, i)
        m[k] = { key, value }
    end
    return m, i
end

function QV.loads(s)
    local m, i = rmap(s, 1)
    if i ~= #s + 1 then error("qvariant: trailing bytes") end
    return m
end

local wmap

local function wvar(x, out)
    out[#out + 1] = wu32(x.t)
    out[#out + 1] = string.char(x.null or 0)
    local t, v = x.t, x.v
    if t == QV.INVALID or t == QV.STRING then
        out[#out + 1] = wstr(v)
    elseif t == QV.BOOL then
        out[#out + 1] = string.char(v and 1 or 0)
    elseif t == QV.INT then
        out[#out + 1] = wu32(v < 0 and v + 4294967296 or v)
    elseif t == QV.UINT then
        out[#out + 1] = wu32(v)
    elseif t == QV.BYTES then
        out[#out + 1] = v == nil and wu32(NULL_LEN) or (wu32(#v) .. v)
    elseif t == QV.MAP then
        wmap(v, out)
    elseif t == QV.LIST then
        out[#out + 1] = wu32(#v)
        for k = 1, #v do wvar(v[k], out) end
    else
        error("qvariant: unsupported type " .. tostring(t))
    end
end

function wmap(m, out)
    out[#out + 1] = wu32(#m)
    for k = 1, #m do
        out[#out + 1] = wstr(m[k][1])
        wvar(m[k][2], out)
    end
end

function QV.dumps(m)
    local out = {}
    wmap(m, out)
    return table.concat(out)
end

function QV.get(m, key)
    for k = 1, #m do
        if m[k][1] == key then return m[k][2] end
    end
end

-- set a key; a new key is inserted at its place (Qt writes the keys in descending order)
function QV.put(m, key, value)
    for k = 1, #m do
        if m[k][1] == key then m[k][2] = value; return end
    end
    m[#m + 1] = { key, value }
    table.sort(m, function(a, b) return a[1] > b[1] end)
end

function QV.value(t, v, null) return { t = t, v = v, null = null or 0 } end

return QV

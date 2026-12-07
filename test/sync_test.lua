-- Runs the sync logic on database COPIES, twice (the second pass must push nothing).
--   luajit sync_test.lua <KoboReader.sqlite> <statistics.sqlite3> <books.tsv>
-- books.tsv: content_id <tab> md5 <tab> percent <tab> status <tab> xpointer
package.path = "../?.lua;./?.lua;" .. package.path
local ffi = require("ffi")
ffi.cdef("unsigned char *CC_MD5(const void *data, uint32_t len, unsigned char *md);")
local function md5(s)
    local out = ffi.new("unsigned char[16]")
    ffi.C.CC_MD5(s, #s, out)
    local hex = {}
    for i = 0, 15 do hex[#hex + 1] = ("%02x"):format(out[i]) end
    return table.concat(hex)
end
local SQ3 = require("lua-ljsqlite3/init")
local KoboDB = require("kobodb")
local kobo, stats = SQ3.open(arg[1]), SQ3.open(arg[2], "ro")
print(("checksums before: %d of %d"):format(KoboDB.verify(kobo, md5)))
local state = {}
for pass = 1, 2 do
    local pushed = 0
    for line in io.lines(arg[3]) do
        local cid, sum, percent, status, xp = line:match("^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
        local book = { content_id = cid, md5 = sum, percent = tonumber(percent), status = status ~= "" and status or nil, xpointer = xp ~= "" and xp or nil }
        local ok, msg, last = KoboDB.syncBook(kobo, stats, md5, book, state[cid] or 0)
        if ok and last ~= (state[cid] or 0) then pushed = pushed + 1 end
        if not ok and msg ~= "not in the Kobo database" then print("FAILED", cid, msg) end
        state[cid] = last
    end
    print(("pass %d: statistics pushed for %d books"):format(pass, pushed))
end
print(("checksums after: %d of %d"):format(KoboDB.verify(kobo, md5)))
kobo:close(); stats:close()

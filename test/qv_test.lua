package.path = "../?.lua;./?.lua;" .. package.path
local QV = require("qvariant")
local SQ3 = require("lua-ljsqlite3/init")
local conn = SQ3.open(arg[1], "ro")
local stmt = conn:prepare("select CAST(ExtraData AS BLOB) from Event")
local n, ok = 0, 0
local row = stmt:step()
while row do
    n = n + 1
    local m = QV.loads(row[1])
    if QV.dumps(m) == row[1] then ok = ok + 1 end
    row = stmt:step()
end
print(("round-trip identical: %d of %d"):format(ok, n))

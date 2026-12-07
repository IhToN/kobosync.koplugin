--[[ Pushes the KOReader progress and reading statistics of one book into
Kobo's database (KoboReader.sqlite). No KOReader dependencies: the SQLite
connections and the md5 function are passed in, so it can be tested on a
computer.

Kobo's statistics screen reads two records per book in the Event table:
  EventType 46  page turns        (EventCount = number of page turns)
  EventType 3   reading sessions
Both carry the same serialized map in ExtraData, with the total reading
seconds and sessions, and each record is guarded by an MD5 checksum.

Only the reading KOReader recorded after the last push is added, so reading
done in Kobo's own reader is preserved and nothing is counted twice. ]]
local QV = require("qvariant")

local KoboDB = {}

KoboDB.SESSION_GAP = 300 -- seconds without a page turn that end a reading session

local FORMATS = {
    ["application/epub+zip"] = "EPUB",
    ["application/x-kobo-epub+zip"] = "KEPUB",
    ["application/pdf"] = "PDF",
}

-- The records are read and written as hexadecimal text: SQLite bindings
-- differ in how they hand over binary values, text is the same everywhere.
local function from_hex(hex)
    if not hex then return nil end
    return (hex:gsub("%x%x", function(byte) return string.char(tonumber(byte, 16)) end))
end

local function to_hex(bytes)
    return (bytes:gsub(".", function(c) return ("%02X"):format(c:byte()) end))
end

local function occurrence(ts) return os.date("!%Y-%m-%dT%H:%M:%S.000", ts) end
local function iso(ts) return os.date("!%Y-%m-%dT%H:%M:%SZ", ts) end

-- run a prepared statement and return its first row (an array), or nil
local function first_row(conn, sql, ...)
    local stmt = conn:prepare(sql)
    local row = stmt:reset():bind(...):step()
    stmt:close()
    return row
end

local function run(conn, sql, ...)
    local stmt = conn:prepare(sql)
    stmt:reset():bind(...):step()
    stmt:close()
end

function KoboDB.checksum(md5, content_id, count, etype, blob, first, last)
    return md5(table.concat({
        content_id or "", ("%d"):format(count), ("%d"):format(etype), blob or "", first or "", last or "",
    }) .. "kobo.rules")
end

local function new_map(content_id, mime)
    local ga4 = {
        { "orientation", QV.value(QV.STRING, "Portrait") },
        { "book_type", QV.value(QV.STRING, "NotSet") },
        { "book_id", QV.value(QV.STRING, content_id) },
        { "book_format", QV.value(QV.STRING, FORMATS[mime] or "EPUB") },
    }
    local m = {}
    QV.put(m, "ViewType", QV.value(QV.STRING, "ReadingView"))
    QV.put(m, "StartPercentage", QV.value(QV.INVALID, nil, 1))
    QV.put(m, "PagesTurnedThisSession", QV.value(QV.INT, 0))
    QV.put(m, "Orientation", QV.value(QV.STRING, "Portrait"))
    QV.put(m, "GA4", QV.value(QV.MAP, ga4))
    QV.put(m, "ContentType", QV.value(QV.STRING, mime))
    QV.put(m, "ButtonPressCount", QV.value(QV.INVALID, nil, 1))
    return m
end

--- The page turns KOReader recorded for a book after the timestamp `after`.
-- @return list of start times, total seconds, number of sessions
function KoboDB.koreaderReading(stats, id_book, after)
    local times, seconds, sessions, prev_end = {}, 0, 0, nil
    local stmt = stats:prepare("SELECT start_time, duration FROM page_stat_data WHERE id_book = ? AND start_time > ? ORDER BY start_time")
    stmt:reset():bind(id_book, after)
    local row = stmt:step()
    while row do
        local start, duration = tonumber(row[1]), tonumber(row[2])
        if not prev_end or start - prev_end > KoboDB.SESSION_GAP then sessions = sessions + 1 end
        prev_end = start + duration
        seconds = seconds + duration
        times[#times + 1] = start
        row = stmt:step()
    end
    stmt:close()
    return times, seconds, sessions
end

local EVENT_SELECT = "SELECT EventCount, FirstOccurrence, LastOccurrence, hex(ExtraData) FROM Event WHERE EventType = ? AND ContentID = ?"
-- %s: the record as a hexadecimal literal. Kobo stores it with the text type.
local EVENT_WRITE = "INSERT OR REPLACE INTO Event (EventType, FirstOccurrence, LastOccurrence, EventCount, ContentID, ExtraData, Checksum) VALUES (?, ?, ?, ?, ?, CAST(X'%s' AS TEXT), ?)"
local MAX_RECORD = 400000 -- bytes; keeps the statement far below SQLite's length limit

--- Add reading to the two statistics records of a book.
function KoboDB.pushStatistics(kobo, md5, content_id, mime, times, seconds, sessions)
    local r46 = first_row(kobo, EVENT_SELECT, 46, content_id)
    local r3 = first_row(kobo, EVENT_SELECT, 3, content_id)
    local m
    if r46 and r46[4] then m = QV.loads(from_hex(r46[4]))
    elseif r3 and r3[4] then m = QV.loads(from_hex(r3[4]))
    else m = new_map(content_id, mime) end

    local stamps = QV.get(m, "eventTimestamps"); stamps = stamps and stamps.v or {}
    local counts = QV.get(m, "wordCounts"); counts = counts and counts.v or {}
    for _, t in ipairs(times) do
        stamps[#stamps + 1] = QV.value(QV.UINT, t)
        counts[#counts + 1] = QV.value(QV.INT, 0)
    end
    local old_seconds, old_sessions = QV.get(m, "ExtraDataReadingSeconds"), QV.get(m, "ExtraDataReadingSessions")
    QV.put(m, "ExtraDataReadingSeconds", QV.value(QV.INT, (old_seconds and old_seconds.v or 0) + seconds))
    QV.put(m, "ExtraDataReadingSessions", QV.value(QV.INT, (old_sessions and old_sessions.v or 0) + sessions))
    if not QV.get(m, "ExtraDataDateCreated") then QV.put(m, "ExtraDataDateCreated", QV.value(QV.STRING, iso(times[1]))) end
    if not QV.get(m, "wordsRead") then QV.put(m, "wordsRead", QV.value(QV.INT, 0)) end
    QV.put(m, "wordCounts", QV.value(QV.LIST, counts))
    local last = occurrence(times[#times])

    -- the page-turn record
    QV.put(m, "eventTimestamps", QV.value(QV.LIST, stamps))
    local blob46 = QV.dumps(m)
    local count46 = (r46 and tonumber(r46[1]) or 0) + #times
    local first46 = r46 and r46[2] or occurrence(times[1])
    -- the session record holds one more timestamp
    stamps[#stamps + 1] = QV.value(QV.UINT, times[#times])
    local blob3 = QV.dumps(m)
    local count3 = (r3 and tonumber(r3[1]) or 0) + sessions
    local first3 = r3 and r3[2] or nil

    if #blob3 > MAX_RECORD then error("statistics record too large") end
    run(kobo, EVENT_WRITE:format(to_hex(blob46)), 46, first46, last, count46, content_id,
        KoboDB.checksum(md5, content_id, count46, 46, blob46, first46, last))
    run(kobo, EVENT_WRITE:format(to_hex(blob3)), 3, first3, last, count3, content_id,
        KoboDB.checksum(md5, content_id, count3, 3, blob3, first3, last))
end

--- Push the progress of a book to its row of the content table.
-- book = { percent = 0..1, status = "complete"|"reading"|..., xpointer = string or nil }
-- Kobo is never moved backwards. @return true when the row was written
function KoboDB.pushProgress(kobo, content_id, book, total_seconds, last_ts)
    local row = first_row(kobo, "SELECT ReadStatus, ___PercentRead, TimeSpentReading FROM content WHERE ContentType = 6 AND ContentID = ?", content_id)
    if not row then return false, "not in the Kobo database" end
    local old_status, old_percent, old_time = tonumber(row[1]) or 0, tonumber(row[2]) or 0, tonumber(row[3]) or 0
    local percent = book.percent or 0
    local status = book.status == "complete" and 2 or (percent > 0 and 1 or 0)
    local new_percent = status == 2 and 100 or math.floor(percent * 100 + 0.5)
    if old_status > status or old_percent > new_percent then return false, "Kobo is ahead" end

    run(kobo, "UPDATE content SET ReadStatus = ?, ___PercentRead = ?, FirstTimeReading = ? WHERE ContentType = 6 AND ContentID = ?",
        status, new_percent, status > 0 and "false" or "true", content_id)
    if total_seconds and total_seconds > 0 then
        run(kobo, "UPDATE content SET TimeSpentReading = ? WHERE ContentType = 6 AND ContentID = ?",
            math.max(total_seconds, old_time), content_id)
    end
    if last_ts then
        run(kobo, "UPDATE content SET DateLastRead = ? WHERE ContentType = 6 AND ContentID = ?", iso(last_ts), content_id)
    end
    local fragment = status == 1 and book.xpointer and book.xpointer:match("^/body/DocFragment%[(%d+)%]")
    if fragment then
        local chapter = first_row(kobo, "SELECT ContentID FROM content WHERE ContentType = 9 AND BookID = ? AND VolumeIndex = ?",
            content_id, tonumber(fragment) - 1)
        if chapter then
            run(kobo, "UPDATE content SET ChapterIDBookmarked = ? WHERE ContentType = 6 AND ContentID = ?", chapter[1], content_id)
        end
    end
    return true
end

--- Sync one book. Everything happens in one transaction; on any error nothing is written.
-- book = { content_id, md5, percent, status, xpointer }
-- last_pushed: timestamp of the last page turn already pushed for this book (0 for none)
-- @return ok, message, new last_pushed
function KoboDB.syncBook(kobo, stats, md5, book, last_pushed)
    local content_id = book.content_id
    local info = first_row(kobo, "SELECT MimeType FROM content WHERE ContentType = 6 AND ContentID = ?", content_id)
    if not info then return false, "not in the Kobo database", last_pushed end

    local id_row = book.md5 and first_row(stats, "SELECT id FROM book WHERE md5 = ?", book.md5)
    local id_book = id_row and tonumber(id_row[1])
    local times, seconds, sessions = {}, 0, 0
    local total_seconds, last_ts
    if id_book then
        times, seconds, sessions = KoboDB.koreaderReading(stats, id_book, last_pushed or 0)
        local totals = first_row(stats, "SELECT sum(duration), max(start_time + duration) FROM page_stat_data WHERE id_book = ?", id_book)
        total_seconds, last_ts = totals and tonumber(totals[1]), totals and tonumber(totals[2])
    end

    kobo:exec("BEGIN IMMEDIATE")
    local ok, err = pcall(function()
        local written, why = KoboDB.pushProgress(kobo, content_id, book, total_seconds, last_ts)
        if #times > 0 then
            KoboDB.pushStatistics(kobo, md5, content_id, info[1], times, seconds, sessions)
        end
        return written, why
    end)
    if not ok then
        kobo:exec("ROLLBACK")
        return false, tostring(err), last_pushed
    end
    kobo:exec("COMMIT")
    local message = ("%d page turns, %d s, %d sessions"):format(#times, seconds, sessions)
    return true, message, #times > 0 and times[#times] or last_pushed
end

--- @return number of valid checksums, number of records
function KoboDB.verify(kobo, md5)
    local stmt = kobo:prepare("SELECT ContentID, EventCount, EventType, hex(ExtraData), FirstOccurrence, LastOccurrence, Checksum FROM Event")
    local ok, n = 0, 0
    local row = stmt:step()
    while row do
        n = n + 1
        if KoboDB.checksum(md5, row[1], tonumber(row[2]), tonumber(row[3]), from_hex(row[4]), row[5], row[6]) == row[7] then ok = ok + 1 end
        row = stmt:step()
    end
    stmt:close()
    return ok, n
end

return KoboDB

--[[--
Pushes the reading progress and statistics of KOReader to Kobo's own database,
so that books read in KOReader count in Kobo's library and statistics screen.

It runs when a book is closed. Kobo's interface (Nickel) is not running while
KOReader is, so the database is free; Nickel shows the new figures the next
time it starts.

@module koplugin.KoboSync
--]]--

local Device = require("device")

if not Device:isKobo() then
    return { disabled = true }
end

local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local KOBO_DB = "/mnt/onboard/.kobo/KoboReader.sqlite"
local STATS_DB = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
-- KoboCloud shows its library to Kobo as a fake SD card
local PATH_ALIASES = {
    { "^/mnt/onboard/%.add/kobocloud/Library/", "/mnt/sd/kobocloud/" },
}

local KoboSync = WidgetContainer:extend{
    name = "kobosync",
    is_doc_only = false,
}

function KoboSync:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/kobosync.lua")
    self.ui.menu:registerToMainMenu(self)
end

function KoboSync:isEnabled()
    return self.settings:nilOrTrue("enabled")
end

-- the ids Kobo may know a file by
local function contentIds(file)
    local ids = { "file://" .. file }
    for _, alias in ipairs(PATH_ALIASES) do
        local other, n = file:gsub(alias[1], alias[2])
        if n > 0 then ids[#ids + 1] = "file://" .. other end
    end
    return ids
end

local function nickelRunning()
    local status = os.execute("pkill -0 nickel")
    return status == 0 or status == true
end

--- Sync the open book. @return ok, message
function KoboSync:syncCurrentBook()
    local ui = self.ui
    if not (ui and ui.document and ui.doc_settings) then return false, _("No book is open.") end
    if nickelRunning() then return false, _("Kobo's interface is running, not touching its database.") end

    -- make sure the statistics of this session are in KOReader's database
    if ui.statistics and ui.statistics.insertDB then
        pcall(ui.statistics.insertDB, ui.statistics)
    end

    local SQ3 = require("lua-ljsqlite3/init")
    local sha2 = require("ffi/sha2")
    local KoboDB = require("kobodb")

    local summary = ui.doc_settings:readSetting("summary") or {}
    local book = {
        md5 = ui.doc_settings:readSetting("partial_md5_checksum"),
        percent = ui.doc_settings:readSetting("percent_finished") or 0,
        status = summary.status,
        xpointer = ui.doc_settings:readSetting("last_xpointer"),
    }
    local pushed = self.settings:readSetting("pushed") or {}

    local ok, result, message = pcall(function()
        local kobo = SQ3.open(KOBO_DB)
        local stats = SQ3.open(STATS_DB, "ro")
        local done, msg
        for _, id in ipairs(contentIds(ui.document.file)) do
            book.content_id = id
            local last
            done, msg, last = KoboDB.syncBook(kobo, stats, sha2.md5, book, pushed[id] or 0)
            if done then
                pushed[id] = last
                break
            end
        end
        stats:close()
        kobo:close()
        return done, msg
    end)
    if not ok then
        logger.warn("KoboSync: failed:", result)
        return false, tostring(result)
    end
    if result then
        self.settings:saveSetting("pushed", pushed)
        self.settings:flush()
    end
    logger.info("KoboSync:", ui.document.file, result and "synced" or "skipped", message)
    return result, message
end

function KoboSync:onCloseDocument()
    if self:isEnabled() then
        self:syncCurrentBook()
    end
end

function KoboSync:addToMainMenu(menu_items)
    menu_items.kobosync = {
        text = _("Kobo sync"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("Push progress and statistics to Kobo when a book is closed"),
                checked_func = function() return self:isEnabled() end,
                callback = function()
                    self.settings:saveSetting("enabled", not self:isEnabled())
                    self.settings:flush()
                end,
            },
            {
                text = _("Push this book now"),
                enabled_func = function() return self.ui.document ~= nil end,
                keep_menu_open = true,
                callback = function()
                    local ok, message = self:syncCurrentBook()
                    UIManager:show(InfoMessage:new{
                        text = (ok and _("Pushed to Kobo: ") or _("Not pushed: ")) .. tostring(message)
                            .. (ok and "\n" .. _("Kobo shows it after a restart.") or ""),
                    })
                end,
            },
        },
    }
end

return KoboSync

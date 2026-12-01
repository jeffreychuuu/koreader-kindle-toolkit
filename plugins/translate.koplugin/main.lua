local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local Notification = require("ui/widget/notification")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")
local T = require("ffi/util").template
local logger = require("logger")
local ffiutil = require("ffi/util")

local CACHE = DataStorage:getDataDir() .. "/.moon/cache"
local MARKER = ".typography"
local MODEFILE = ".applied_mode"

local Trans = require("translate_edge")
local Cfg = require("translate_config")
local Conv = require("translate_convert")
local Cache = require("translate_cache")
local Fs = require("translate_fsutil")
local Html = require("translate_html")
local Epub = require("translate_epub")

local function getArchiver()
    return Epub.archiver()
end

local function isEpubPath(p)
    return Epub.isEpub(p)
end
local Chapter = require("translate_chapter")
local Guard = require("translate_guard")
local Jobs = require("translate_jobs")
local Dbg = require("translate_dbg")
local Menu = require("translate_menu")

local LANGS = Cfg.LANGS
local LANG_NAME = Cfg.LANG_NAME

local LABELS = { [0] = _("原文"), [1] = _("簡轉繁"), [2] = _("繁轉簡") }

-- 每次開書 KOReader 都會建立新的 plugin 實例，但背景監看只可以有一份，
-- 所以以下狀態全部放在模組層級共用。
local CURRENT              -- 目前 reader 使用的實例

-- 同一個檔案可能有相對與絕對兩種寫法，統一成 realpath 作 key
local function pathKey(path)
    if type(path) ~= "string" then return tostring(path) end
    local ok, resolved = pcall(ffiutil.realpath, path)
    return (ok and resolved) or path
end


-- ── 診斷記錄 ────────────────────────────────────────────
local function dbg(fmt, ...)
    Dbg.write(fmt, ...)
end

local Qimao = WidgetContainer:extend{
    name = "translate",
    is_doc_only = false,
}

-- ── 設定（委派 config.lua）─────────────────────────────
function Qimao:readCfg()
    return Cfg.read()
end

function Qimao:writeCfg(cfg)
    return Cfg.write(cfg)
end

function Qimao:targetLang(cfg)
    return Cfg.targetLang(cfg or self:readCfg())
end

function Qimao:stampOf(cfg)
    return Cfg.stampOf(cfg)
end

function Qimao:setLang(lang)
    Cfg.setLang(lang)
    -- 改完語言唔好即刻重譯正在看的書，等重開書或用「立即翻譯」
    Jobs.reset()
    local ui = CURRENT and CURRENT.ui
    self:suppressAuto(ui and ui.document and ui.document.file)
end

-- 還原／清除／改語言／重新排版後會 reload；那次 reload 不應觸發自動翻譯
function Qimao:suppressAuto(path)
    if type(path) ~= "string" or path == "" then return end
    local key = pathKey(path)
    Guard.suppress(key)
    local dir = Guard.dirOf(key)
    -- 只有章節書才連所屬目錄一併抑制；EPUB 的 parent 係 documents，會誤傷其他書
    if dir and dir:find("/.moon/cache/", 1, true) then
        Guard.suppress(pathKey(dir))
    end
end

-- ── 轉換（委派 convert.lua）────────────────────────────
function Qimao:scriptCounts(text)
    return Conv.scriptCounts(text)
end

function Qimao:textMatchesTarget(text, target)
    return Conv.matchesScript(text, target)
end

-- ── 目錄工具 ─────────────────────────────────────────────
local function isChapterDir(dir)
    return Chapter.isChapterDir(dir)
end

-- marker 格式："<stamp>:<maxIdx>"
local readMarker = Fs.readMarker
local writeMarker = Fs.writeMarker
local readNum = Fs.readNum
local writeNum = Fs.writeNum
local copyFile = Fs.copy

-- 逐檔轉換：mode 改變時全部由 .orig 重建；否則只處理未有 .orig 的新章節
function Qimao:ensureDir(dir, mode, clean, quotes, halfwidth, keep_orig, lang, force_online)
    return self:convertDirBlocking(dir, {
        s2t = mode, lang = lang, force_online = force_online,
        clean = clean, quotes = quotes,
        halfwidth = halfwidth, keep_orig = keep_orig,
    })
end

function Qimao:purgeConvFiles(dir)
    return Chapter.purgeConvFiles(dir)
end

function Qimao:restoreDir(dir)
    local n = Chapter.restore(dir)
    self:setAppliedLang("dir", dir, nil)
    return n
end

function Qimao:currentDir()
    return Chapter.currentDir(self, CACHE)
end

-- 自動模式：在開書／切章前把章節轉好
-- 自動模式：靜默在背景轉換，不顯示任何對話框
-- 需要聯網的操作先確認連線（未連線時 KOReader 會引導開 Wi-Fi）
function Qimao:withNetwork(fn)
    return Jobs.withNetwork(fn)
end

-- 開書／換章時的自動翻譯入口（hook 與 watcher 都會呼叫）
function Qimao:autoPrepare(file)
    local cfg = self:readCfg()
    dbg("autoPrepare file=%s auto=%s", tostring(file), tostring(cfg.auto))
    -- reload 由還原／清除／改語言／排版引起時，不要即時翻譯
    if type(file) == "string" then
        local key = pathKey(file)
        local dir = Guard.dirOf(key)
        if Guard.consume(key) or (dir and Guard.consume(pathKey(dir))) then
            dbg("auto suppressed after restore: %s", file)
            return
        end
    end
    -- 自動翻譯只在「開書／切章」這兩個事件觸發；
    -- 換了文件就代表是新的閱讀事件，先前按過的「取消」不再生效。
    if type(file) == "string" then
        local doc_key = pathKey(file)
        if self._last_doc_key ~= doc_key then
            self._last_doc_key = doc_key
            Jobs.clearDeclined()
        end
    end
    if tonumber(cfg.auto) ~= 1 then return end
    if type(file) ~= "string" then return end

    if isEpubPath(file) and not file:find("/.moon/cache/", 1, true) then
        local ok, err = pcall(self.autoPrepareEpub, self, file, cfg)
        if not ok then
            dbg("autoPrepareEpub failed: %s", tostring(err))
        end
        return
    end

    -- 章節書：<dir>/<idx>.html
    if not file:find("/.moon/cache/", 1, true) then return end
    local name = file:match("([^/]+)$") or ""
    if not name:match("^%d+%.html$") then return end
    local dir = file:match("^(.*)/[^/]+$")
    if not dir then return end
    if self:targetLang(cfg) == "" then return end
    local idx = tonumber(name:match("^(%d+)%.html$"))
    if not idx then return end
    if not self:chapterNeedsWork(dir, idx, cfg) then return end

    local key = pathKey(dir)
    if Jobs.isDeclined(key) then
        dbg("auto paused by user cancel: %s", key)
        return
    end
    if Jobs.isStarting(key) then return end
    Jobs.markStarting(key)
    UIManager:scheduleIn(2, function()
        Jobs.clearStarting(key)
        local plugin = CURRENT
        if not plugin then return end
        dbg("deferred startJob (chapter %d) %s", idx, key)
        plugin:startJob("dir", key, cfg, idx)
    end)
end

function Qimao:autoPrepareEpub(file, cfg)
    local stamp = self:stampOf(cfg)
    local P = self:epubPaths(file)
    local done = readNum(P.ctmode)
    dbg("autoPrepareEpub ctmode=%s stamp=%s lang=%s s2t=%s", tostring(done), tostring(stamp),
        tostring(cfg.lang), tostring(cfg.s2t))
    if done == stamp then
        -- 設定相同，但檔案可能被替換過（USB 覆蓋、重新匯入）：mtime 比標記新就要重做
        local epub_mtime = lfs.attributes(file, "modification") or 0
        local marker_mtime = lfs.attributes(P.ctmode, "modification") or 0
        if epub_mtime <= marker_mtime then
            logger.info("translate: epub already converted, skip", file)
            return
        end
        logger.info("translate: epub changed since last conversion, redo", file)
    end
    if self:alreadyTargetLang("epub", file, cfg) then
        logger.info("translate: already target language, skip", file)
        writeNum(P.ctmode, stamp)
        return
    end
    local sample = self:epubSample(file)
    logger.info("translate: epub sample", tostring(sample and #sample or 0))
    if sample and self:textMatchesTarget(sample, tonumber(cfg.s2t) or 0) then
        writeNum(P.ctmode, stamp)
        logger.info("translate: epub already target script, skip", file)
        return
    end
    if Jobs.isDeclined(pathKey(file)) then
        dbg("auto paused by user cancel: %s", tostring(file))
        return
    end
    logger.info("translate: auto epub", file)
    -- 不論離線或 Edge，都等閱讀介面就緒後開進度視窗
    local key = pathKey(file)
    if Jobs.isStarting(key) then return end
    Jobs.markStarting(key)
    UIManager:scheduleIn(2, function()
        Jobs.clearStarting(key)
        local plugin = CURRENT
        if not plugin then return end
        dbg("deferred startJob %s", key)
        plugin:startJob("epub", key, cfg)
    end)
end


-- ── 翻譯 ────────────────────────────────────────────────

function Qimao:trCacheFile(dir, target)
    return Cache.trCacheFile(dir, target)
end

function Qimao:trPaths(dir, target)
    return Cache.trPaths(dir, target)
end

-- 判斷一段 HTML 是否含有足夠的中文字（用 OpenCC 詞表）
function Qimao:htmlIsChinese(html)
    return Html.isChinese(html)
end

-- 同步翻譯一段 HTML：快取命中時不呼叫 API
function Qimao:translateHtmlSync(html, target, cache_file)
    local out, n, failed = Html.translate(html, target, cache_file, cfg)
    if not out then return nil, 0, failed end
    return out, n, failed
end

-- 中文書 + 中文目標 = 離線；其餘 = Edge
function Qimao:isOnlineTarget(target, chinese, cfg)
    if cfg and tonumber(cfg.force_online) == 1 and target ~= "" then return true end
    return Trans.shouldTranslate(target, chinese)
end

-- 語言判斷：以書本標明的語言（dc:language / doc_props）優先，未標明時才抽樣
function Qimao:isChineseLang(lang)
    return Trans.isChineseLang(lang)
end


function Qimao:epubLanguage(path)
    return Epub.language(self, path)
end

function Qimao:bookLanguage(path)
    return Epub.bookLanguage(self, path)
end

function Qimao:epubChineseContent(path)
    return Epub.chineseContent(self, path)
end

function Qimao:epubIsChinese(path)
    return Epub.isChineseBySample(self, path)
end

function Qimao:convertEpubFile(path, cfg)
    local A = getArchiver()
    if not A then return nil, _("此版本沒有 archiver 模組") end
    local attr = lfs.attributes(path, "size")
    if attr and attr > 120 * 1024 * 1024 then
        return nil, _("檔案超過 120 MB，建議在電腦處理")
    end
    local orig = path .. ".orig"
    if lfs.attributes(orig, "mode") ~= "file" then
        if not copyFile(path, orig) then return nil, _("備份失敗") end
    end
    local rd = A.Reader:new{}
    if not rd:open(orig) then return nil, _("無法讀取 EPUB") end
    local tmp = path .. ".part"
    os.remove(tmp)
    local wr = A.Writer:new{}
    if not wr:open(tmp, "epub") then rd:close(); return nil, _("無法建立 EPUB") end

    local mode = tonumber(cfg.s2t) or 0
    local clean = tonumber(cfg.clean) or 0
    local quotes = tonumber(cfg.quotes) or 0
    local halfwidth = tonumber(cfg.halfwidth) or 0
    local mtime = os.time()
    local count = 0

    while true do
        local entry = rd:next()
        if not entry then break end
        if entry.mode == "file" then
            local data = rd:extractToMemory(entry.path)
            if data then
                local low = entry.path:lower()
                local texty = low:match("%.x?html$") or low:match("%.ncx$")
                    or low:match("%.opf$") or low:match("%.xml$")
                if texty then
                    if clean == 1 then data = Conv.clean(data) end
                    if mode == 1 then data = Conv.convert(data, "s2t")
                    elseif mode == 2 then data = Conv.convert(data, "t2s") end
                    if quotes == 1 then data = Conv.quotes(data, mode == 2 and 2 or 1) end
                    if halfwidth == 1 then data = Conv.halfwidth(data) end
                end
                wr:setZipCompression(entry.path == "mimetype" and "store" or "deflate")
                wr:addFileFromMemory(entry.path, data, mtime)
                count = count + 1
            end
        end
    end
    rd:close()
    wr:close()

    os.remove(path)
    os.rename(tmp, path)
    writeNum(self:epubPaths(path).ctmode, self:stampOf(cfg))
    if tonumber(cfg.keep_orig) == 0 then os.remove(orig) end
    return count
end

function Qimao:restoreEpubFile(path)
    local P = self:epubPaths(path)
    local orig = P.orig
    if lfs.attributes(orig, "mode") ~= "file" then return 0 end
    os.remove(path)
    os.rename(orig, path)
    os.remove(P.ctmode)
    self:setAppliedLang("epub", path, nil)
    for _idx, f in ipairs({ P.s2t, P.s2t_stamp, P.t2s, P.t2s_stamp }) do
        os.remove(f)
    end
    return 1
end

-- 轉換後即時重載目前文件（否則要退出再入書才見到效果）
function Qimao:reloadCurrent()
    local ok = pcall(function()
        local reader = require("apps/reader/readerui").instance
        if reader and reader.reloadDocument then
            reader:reloadDocument(nil, true)
        elseif self.ui and self.ui.reloadDocument then
            self.ui:reloadDocument(nil, true)
        end
    end)
    return ok
end

-- 同步月讀書架上的書名（避免書名與內文繁簡不一致）
local function opfTitleOf(html)
    local t = html:match("<dc:title[^>]*>(.-)</dc:title>")
    if not t then return nil end
    t = t:gsub("<[^>]+>", "")
    t = t:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then return nil end
    return t
end

function Qimao:syncMoonTitle(path, title)
    if not path or not title or title == "" then return false end
    -- 用月讀自己的 DB 層，避免獨立連線被鎖
    local okDB, DB = pcall(require, "utils.db")
    if okDB and type(DB) == "table" and DB.exec then
        local done, err = DB.exec("UPDATE books SET title=? WHERE source_id='local' AND path=?", title, path)
        local rows = DB.query("SELECT title FROM books WHERE source_id='local' AND path=?", path)
        local cur = rows and rows[1] and (rows[1].title or rows[1][1])
        logger.info("translate: title sync(moon db)", tostring(done), tostring(cur))
        if done and cur == title then return true end
    end
    -- 退回獨立連線
    local DB_PATH = DataStorage:getDataDir() .. "/.moon/book.sqlite3"
    if lfs.attributes(DB_PATH, "mode") ~= "file" then return false end
    local ok, conn = pcall(require("lua-ljsqlite3/init").open, DB_PATH)
    if not ok or not conn then return false end
    local ok2 = pcall(function()
        local st = conn:prepare("UPDATE books SET title=? WHERE source_id='local' AND path=?")
        st:bind1(1, title)
        st:bind2(2, path)
        st:step()
        st:close()
    end)
    pcall(function() conn:close() end)
    logger.info("translate: title sync(sqlite)", tostring(ok2))
    return ok2
end

function Qimao:readEpubTitle(path)
    local A = getArchiver()
    if not A then return nil end
    local rd = A.Reader:new{}
    if not rd:open(path) then return nil end
    local title
    while true do
        local e = rd:next()
        if not e then break end
        if e.mode == "file" and e.path:lower():match("%.opf$") then
            local data = rd:extractToMemory(e.path)
            if data then title = opfTitleOf(data) end
            break
        end
    end
    rd:close()
    return title
end

function Qimao:currentEpub()
    local file = self.ui and self.ui.document and self.ui.document.file
    if isEpubPath(file) and not file:find("/.moon/cache/", 1, true) then return file end
    return nil
end

function Qimao:purgeBackups()
    local n = 0
    local function walk(path)
        local ok, iter, entry = pcall(lfs.dir, path)
        if not ok then return end
        for name in iter, entry do
            if name ~= "." and name ~= ".." then
                local p = path .. "/" .. name
                local mode = lfs.attributes(p, "mode")
                if mode == "directory" then
                    walk(p)
                elseif name:match("^%d+%.html%.orig$") then
                    os.remove(p)
                    n = n + 1
                end
            end
        end
    end
    walk(CACHE)
    return n
end

-- ── 子程序用（不碰 UI）───────────────────────────────────
function Qimao:convertDirBlocking(dir, cfg, progress, only, offline)
    dbg("convertDir start dir=%s only=%s", tostring(dir), tostring(only))
    local target = self:targetLang(cfg)
    local online = false
    if target ~= "" then
        online = self:isOnlineTarget(target, self:htmlIsChinese(self:chapterSample(dir) or ""), cfg)
    end
    local mode = (not online) and ((target == "zh-Hant" and 1) or (target == "zh-Hans" and 2) or 0) or 0
    local clean = tonumber(cfg.clean) or 0
    local quotes = tonumber(cfg.quotes) or 0
    local halfwidth = tonumber(cfg.halfwidth) or 0
    local keep_orig = tonumber(cfg.keep_orig) or 0
    local files = {}
    local ok, iter, entry = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for name in iter, entry do
        if name:match("^%d+%.html$") then files[#files + 1] = name end
    end
    table.sort(files, function(a, b)
        return (tonumber(a:match("%d+")) or 0) < (tonumber(b:match("%d+")) or 0)
    end)
    local stamp = self:stampOf(cfg)
    local marker = dir .. "/" .. MODEFILE
    local cur_stamp, cur_max = readMarker(marker)
    local marker_mtime = lfs.attributes(marker, "modification") or 0
    local full = (cur_stamp ~= stamp)
    dbg("convertDir files=%d online=%s full=%s marker=%s", #files, tostring(online), tostring(full), tostring(cur_stamp))
    local done_n, max_idx = 0, math.max(cur_max or 0, 0)
    for i = 1, #files do
        local idx = tonumber(files[i]:match("%d+")) or 0
        local path = dir .. "/" .. files[i]
        local skip = false
        if only and idx ~= only then skip = true end
        if not skip and not full and cur_stamp == stamp and idx <= max_idx then
            -- 檔案比標記新 → 月讀更新過內容，要重做；
            -- 否則仍要確認內容已達標（舊標記可能漏過章節）
            local file_mtime = lfs.attributes(path, "modification") or 0
            if file_mtime <= marker_mtime then
                if mode == 0 or self:fileMatchesScript(path, mode, file_mtime) then
                    skip = true
                end
            end
        end
        if skip then
            -- 已處理過，且設定未變
            max_idx = math.max(max_idx, idx)
        else
        local bak = path .. ".orig"
        local src
        if full then
            if lfs.attributes(bak, "mode") ~= "file" then copyFile(path, bak) end
            src = bak
        elseif lfs.attributes(bak, "mode") ~= "file" then
            copyFile(path, bak)
            src = bak
        end
        if src then
            local f = io.open(src, "rb")
            if f then
                local html = f:read("*a") or ""
                f:close()
                if online then
                    if clean == 1 then html = Conv.clean(html) end
                    local out_html, _n, err = self:translateHtmlSync(
                        html, target, dir .. "/tr-" .. target .. ".jsonl", offline)
                    if not out_html then
                        logger.warn("translate: translate chapter failed", files[i], tostring(err))
                        if offline then
                            return nil, _("沒有網絡，且快取不完整，無法翻譯。")
                        end
                    else
                        html = out_html
                    end
                else
                    if clean == 1 then html = Conv.clean(html) end
                    if mode == 1 then html = Conv.convert(html, "s2t")
                    elseif mode == 2 then html = Conv.convert(html, "t2s") end
                    if quotes == 1 then html = Conv.quotes(html, mode == 2 and 2 or 1) end
                    if halfwidth == 1 then html = Conv.halfwidth(html) end
                end
                local tmp = path .. ".tmp"
                local out = io.open(tmp, "wb")
                if out then
                    out:write(html); out:close()
                    os.remove(path); os.rename(tmp, path)
                    if keep_orig == 0 then os.remove(bak) end
                end
            end
        end
        max_idx = math.max(max_idx, idx)
        done_n = done_n + 1
        if progress then progress(done_n, #files) end
        end
    end
    -- 每次都刷新標記：若上一輪因誤判而跑了一次空轉，這裡會把 mtime 推前，
    -- 令同一個誤判不會每隔幾秒重複觸發（彈窗）。
    writeMarker(marker, stamp, max_idx)
    if done_n > 0 then
        self:setAppliedLang("dir", dir, target)
    end
    return done_n
end



function Qimao:chapterSample(dir)
    return Chapter.sample(dir)
end

function Qimao:epubSample(path)
    return Epub.sample(path)
end

function Qimao:epubPaths(path)
    return Epub.paths(self, path)
end

function Qimao:epubTextCount(path)
    return Epub.textCount(path)
end

-- ── 獨立排版（只清理源頭樣式，不翻譯）────────────────────

function Qimao:cleanEpubFile(path)
    local A = getArchiver()
    if not A then return 0 end
    local P = self:epubPaths(path)
    if lfs.attributes(P.orig, "mode") ~= "file" then
        if not copyFile(path, P.orig) then return 0 end
    end
    local rd = A.Reader:new{}
    if not rd:open(path) then return 0 end
    local tmp = path .. ".part"
    os.remove(tmp)
    local wr = A.Writer:new{}
    if not wr:open(tmp, "epub") then rd:close(); return 0 end
    local n, mtime = 0, os.time()
    while true do
        local entry = rd:next()
        if not entry then break end
        if entry.mode == "file" then
            local data = rd:extractToMemory(entry.path)
            if data then
                if entry.path:lower():match("%.x?html$") then
                    data = Conv.clean(data)
                    n = n + 1
                end
                wr:setZipCompression(entry.path == "mimetype" and "store" or "deflate")
                wr:addFileFromMemory(entry.path, data, mtime)
            end
        end
    end
    rd:close(); wr:close()
    os.remove(path)
    os.rename(tmp, path)
    return n
end

function Qimao:cleanDir(dir)
    local files, n = {}, 0
    local ok, iter, name = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for entry in iter, name do
        if entry:match("^%d+%.html$") then files[#files + 1] = entry end
    end
    for _i, file in ipairs(files) do
        local path = dir .. "/" .. file
        local bak = path .. ".orig"
        if lfs.attributes(bak, "mode") ~= "file" then copyFile(path, bak) end
        local f = io.open(path, "rb")
        if f then
            local html = f:read("*a") or ""
            f:close()
            local out = io.open(path .. ".tmp", "wb")
            if out then
                out:write(Conv.clean(html))
                out:close()
                os.remove(path)
                os.rename(path .. ".tmp", path)
                n = n + 1
            end
        end
    end
    return n
end

-- OTA：查 GitHub release，再用逐檔 raw 下載更新插件
function Qimao:checkUpdates()
    local Update = require("translate_update")
    local Jobs = require("translate_jobs")
    local current = Update.currentVersion() or "?"
    if not Jobs.networkConnected() then
        UIManager:show(InfoMessage:new{ text = _("沒有網絡，無法檢查更新。"), timeout = 3 })
        return
    end
    local function info(text)
        UIManager:show(InfoMessage:new{ text = text, timeout = 5 })
    end
    local function confirmInstall(tag, current_label)
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = T(_("發現正式版本 %1（目前 %2），要切換嗎？更新後需重啟 KOReader。"),
                tag, current_label or current),
            ok_text = _("更新"),
            cancel_text = _("取消"),
            ok_callback = function()
                self:installUpdate(tag, nil, function()
                    local c = self:readCfg()
                    c.dev_commit = ""
                    self:writeCfg(c)
                end)
            end,
        })
    end
    local function afterCheck(res)
        local release = res and res.release
        require("translate_dbg").write("stable update check tag=%s err=%s",
            tostring(release and release.tag), tostring(res and res.err))
        if not release then
            info(T(_("檢查更新失敗：%1"), tostring(res and res.err or "?")))
            return
        end
        local installed_version = Update.currentVersion() or "?"
        local ref = Update.installedRef() or ""
        local dev_build = ref:match("^" .. Update.DEV_BRANCH .. "@") ~= nil
            or tostring(self:readCfg().dev_commit or "") ~= ""
        -- Dev build 的版本號可能高過正式 release，但仍然應該可以切換回正式版
        if not dev_build and not Update.newer(release.tag, installed_version) then
            info(T(_("已是最新版本（%1）。"), installed_version))
            return
        end
        confirmInstall(release.tag, dev_build and ref ~= "" and ref or installed_version)
    end
    local okJ, Job = pcall(require, "workers.job")
    if okJ and type(Job) == "table" then
        Job.run(function()
            local release, err = Update.latest()
            return { release = release, err = err }
        end, {
            name = "translate.update.check",
            kind = "heavy",
            on_done = afterCheck,
            on_failed = function(err) afterCheck({ err = err }) end,
        })
    else
        local release, err = Update.latest()
        afterCheck({ release = release, err = err })
    end
end

-- 進階選項：先查 main 最新 commit，更新前才彈警告
function Qimao:checkDevUpdates(cfg)
    local Update = require("translate_update")
    local Jobs = require("translate_jobs")
    local branch = Update.DEV_BRANCH

    local function info(text)
        UIManager:show(InfoMessage:new{ text = text, timeout = 5 })
    end
    if not Jobs.networkConnected() then
        info(_("沒有網絡，無法檢查更新。"))
        return
    end
    -- 背景查詢，唔彈「檢查中」提示；有結果先彈對話框
    require("translate_dbg").write("dev update check start")

    local installed = tostring(cfg.dev_commit or "")
    local installed_label = Update.installedRef()
    if not installed_label then
        installed_label = installed ~= ""
            and (branch .. "@" .. installed:sub(1, 7))
            or _("未裝")
    end

    local function afterCheck(res)
        local head = res and res.head
        if not head then
            info(T(_("檢查更新失敗：%1"), tostring(res and res.err or "?")))
            return
        end
        if installed == head.sha then
            info(_("已是最新測試版。"))
            return
        end
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = T(_("最新測試版：%1@%2\n目前安裝：%3\n\nCommit 訊息：%4\n\n注意：開發版可能有 bug，甚至令插件無法載入。\n更新會保留上一版為 translate.koplugin.bak。\n\n確定要更新嗎？"),
                branch, head.short, installed_label,
                head.message ~= "" and head.message or _("(無 commit 訊息)")),
            ok_text = _("更新"),
            cancel_text = _("取消"),
            ok_callback = function()
                self:installUpdate(head.sha, branch .. "@" .. head.short, function()
                    local c = self:readCfg()
                    c.dev_commit = head.sha
                    self:writeCfg(c)
                end)
            end,
        })
    end

    local okJ, Job = pcall(require, "workers.job")
    if okJ and type(Job) == "table" then
        Job.run(function()
            local head, err = Update.devHead(branch)
            return { head = head, err = err }
        end, {
            name = "translate.update.devcheck",
            kind = "heavy",
            on_done = afterCheck,
            on_failed = function(err) afterCheck({ err = err }) end,
        })
    else
        local head, err = Update.devHead(branch)
        afterCheck({ head = head, err = err })
    end
end

-- ref 可以係 release tag（v0.3.4）或者 commit SHA（開發版）
function Qimao:installUpdate(ref, label, after)
    local Update = require("translate_update")
    label = label or ref
    UIManager:show(Notification:new{ text = _("正在下載更新…"), timeout = 3 })
    local function finish(ok, err)
        if ok then
            if after then pcall(after) end
            pcall(function() Update.writeInstalledRef(label) end)
            -- 由 user 決定即刻重啟定稍後；兩個選項都唔會自動消失
            local ConfirmBox = require("ui/widget/confirmbox")
            UIManager:show(ConfirmBox:new{
                text = T(_("已更新到 %1。\n\n要立即重啟 KOReader 嗎？"), label),
                ok_text = _("立即重啟"),
                cancel_text = _("稍後"),
                ok_callback = function()
                    -- restartKOReader() 直接 quit(85)；askForRestart() 會再彈
                    -- KOReader 自己的「稍後／重新啟動」確認框
                    if type(UIManager.restartKOReader) == "function" then
                        UIManager:restartKOReader()
                    else
                        UIManager:show(InfoMessage:new{
                            text = _("請完全退出並重啟 KOReader，新版本才會生效。"),
                        })
                    end
                end,
            })
        else
            UIManager:show(InfoMessage:new{
                text = T(_("更新失敗：%1"), tostring(err or "?")),
                timeout = 8,
            })
        end
    end
    local function run()
        local files, err = Update.files(ref)
        if not files then return { err = err } end
        local ok, ierr = Update.install(ref, files, Update.pluginDir())
        if not ok then return { err = ierr } end
        return { ok = true }
    end
    local okJ, Job = pcall(require, "workers.job")
    if okJ and type(Job) == "table" then
        Job.run(run, {
            name = "translate.update.install",
            kind = "heavy",
            on_done = function(res) finish(res and res.ok, res and res.err) end,
            on_failed = function(err) finish(nil, err) end,
        })
    else
        local res = run()
        finish(res.ok, res.err)
    end
end

-- 對目前這本書單獨排版（不翻譯）
function Qimao:cleanBookNow()
    local epub = self:currentEpub()
    local dir = (not epub) and self:currentDir() or nil
    if not epub and not dir then
        UIManager:show(InfoMessage:new{ text = _("找不到可以排版的內容，請先開啟本書。"), timeout = 3 })
        return
    end
    local okJ, Job = pcall(require, "workers.job")
    local function run()
        if epub then return self:cleanEpubFile(epub) end
        return self:cleanDir(dir)
    end
    local function done(n, err)
        self:suppressAuto(epub or dir)
        pcall(self.reloadCurrent, self)
        UIManager:show(Notification:new{
            text = n and T(_("已重新排版 %1 個檔案。"), tostring(n))
                or T(_("排版失敗：%1"), tostring(err or "?")),
            timeout = 4,
        })
    end
    if okJ and type(Job) == "table" then
        Job.run(function() return { n = run() } end, {
            name = "translate.clean",
            kind = "heavy",
            on_done = function(res) done(res and res.n or 0) end,
            on_failed = function(err) done(nil, err) end,
        })
    else
        local n = run()
        done(n)
    end
end

function Qimao:convertEpubBlocking(path, cfg, progress, offline)
    local A = getArchiver()
    if not A then return nil, "" end
    local attr = lfs.attributes(path, "size")
    if attr and attr > 120 * 1024 * 1024 then return nil, "" end

    local target = self:targetLang(cfg)
    local P = self:epubPaths(path)
    local orig = P.orig

    -- 目標語言等於原書語言：直接用 .orig 還原，不必（也不必用 Edge 譯回去）
    local orig_lang = self:epubLanguage(orig)
    if orig_lang and target ~= "" and Trans.sameLanguage(target, orig_lang) then
        logger.info("translate: target equals original language, restoring", orig_lang)
        if lfs.attributes(orig, "mode") == "file" and copyFile(orig, path) then
            writeNum(P.ctmode, stamp)
            self:setAppliedLang("epub", path, target)
            return 0, ""
        end
    end

    -- 目標係中文、原文都係中文，但現時內文已經唔係中文（例如中途譯過英文）：
    -- 先還原原文再做離線簡繁，會比「英文譯回中文」準確
    if orig_lang and Trans.isScriptTarget(target) and Trans.isChineseLang(orig_lang)
        and lfs.attributes(orig, "mode") == "file"
        and not self:epubChineseContent(path) then
        logger.info("translate: content is not chinese, restore original before script conversion", orig_lang)
        copyFile(orig, path)
    end

    -- 繁／簡互轉時，若另一種中文的成品仍有效，直接沿用（零 API、用詞一致）
    local derived_source
    if target ~= "" and Trans.isScriptTarget(target) then
        local sibling = (target == "zh-Hant") and "zh-Hans" or "zh-Hant"
        local sibling_cfg = {}
        for k, v in pairs(cfg) do sibling_cfg[k] = v end
        sibling_cfg.lang = sibling
        sibling_cfg.s2t = (sibling == "zh-Hant") and 1 or 2
        local sibling_stamp = Cfg.stampOf(sibling_cfg)
        local candidates
        if sibling == "zh-Hant" then
            candidates = { { P.s2t, P.s2t_stamp }, { self:trPaths(P.dir, sibling) } }
        else
            candidates = { { P.t2s, P.t2s_stamp }, { self:trPaths(P.dir, sibling) } }
        end
        for _i, pair in ipairs(candidates) do
            local file, stamp_file = pair[1], pair[2]
            if lfs.attributes(file, "mode") == "file" then
                local f = io.open(stamp_file, "r")
                local val
                if f then val = tonumber(f:read("*a") or ""); f:close() end
                if val == sibling_stamp then
                    derived_source = file
                    logger.info("translate: deriving from", sibling, "cache", file)
                    break
                end
            end
        end
    end

    -- 目標語言：以書本標明的語言優先，未標明時才抽樣
    local online = false
    if target ~= "" then
        -- 用現在的內文判斷（metadata 不會更新，轉過語言後會過期）
        online = self:isOnlineTarget(target, self:epubChineseContent(path), cfg)
    end
    if derived_source then
        -- 已有另一種中文的成品 → 走離線簡繁
        online = false
    end
    local mode = (not online) and ((target == "zh-Hant" and 1) or (target == "zh-Hans" and 2) or 0) or 0
    local stamp = self:stampOf(cfg)
    local bidir = tonumber(cfg.bidir) == 1

    -- 內文已經是目標字形，且沒有任何標點／排版要求 → 無需再改
    if not online and target ~= "" and mode ~= 0
        and (tonumber(cfg.quotes) or 0) == 0
        and (tonumber(cfg.halfwidth) or 0) == 0
        and (tonumber(cfg.clean) or 0) == 0 then
        local sample = self:epubSample(path)
        if sample and self:textMatchesTarget(sample, mode) then
            logger.info("translate: content already target script", tostring(target))
            writeNum(P.ctmode, stamp)
            self:setAppliedLang("epub", path, target)
            return 0, ""
        end
    end

    -- 語言快取：每種語言一份成品 + stamp 記錄（關閉 bidir 時直接寫入原檔）
    -- 當前語言的成品一律保留（「立即翻譯」才不用重做）
    local cache, cache_stamp
    if online then
        cache, cache_stamp = self:trPaths(P.dir, target)
    elseif mode == 1 or mode == 2 then
        cache = (mode == 1) and P.s2t or P.t2s
        cache_stamp = (mode == 1) and P.s2t_stamp or P.t2s_stamp
    end
    logger.info("translate: convert epub start", tostring(mode), tostring(stamp), "bidir=" .. tostring(bidir),
        "target=" .. tostring(target), "online=" .. tostring(online))
    -- 同一個目標語言可能有多份成品：離線的 book.s2t/t2s 與 Edge 的 book.tr-<lang>。
    -- 兩者都合用，先找任何一份 stamp 相符的直接複製，免卻重做。
    local candidates = {}
    if cache then candidates[#candidates + 1] = { cache, cache_stamp } end
    if target ~= "" then
        local tr_file, tr_stamp = self:trPaths(P.dir, target)
        candidates[#candidates + 1] = { tr_file, tr_stamp }
        -- 舊式命名也不放過
        if mode == 1 then candidates[#candidates + 1] = { P.s2t, P.s2t_stamp } end
        if mode == 2 then candidates[#candidates + 1] = { P.t2s, P.t2s_stamp } end
    end
    for _i, pair in ipairs(candidates) do
        local file, stamp_file = pair[1], pair[2]
        if file and lfs.attributes(file, "mode") == "file" then
            local val = readNum(stamp_file)
            logger.info("translate: cache check", tostring(mode), tostring(stamp), tostring(val), file)
            if val == stamp then
                -- 還原後再譯同一個語言會走 cache hit；覆蓋前要先保住原文，
                -- 否則之後再按「還原本書原文」就冇 .orig 可用。
                if tonumber(cfg.keep_orig) == 1
                    and lfs.attributes(orig, "mode") ~= "file"
                    and self:appliedLang("epub", path) == "" then
                    if not copyFile(path, orig) then return nil, "" end
                end
                if copyFile(file, path) then
                    logger.info("translate: cache hit", file)
                    writeNum(P.ctmode, stamp)
                    self:setAppliedLang("epub", path, target)
                    return 0, ""
                end
            end
        end
    end

    -- 確定要動手改寫才建立原文備份（避免「只是檢查」也留下 .orig）
    if not derived_source and lfs.attributes(orig, "mode") ~= "file" then
        if not copyFile(path, orig) then return nil, "" end
    end
    local source_file = derived_source or orig
    local rd = A.Reader:new{}
    if not rd:open(source_file) then return nil, "" end
    local total_text = self:epubTextCount(source_file)
    if progress then progress(0, total_text) end
    local tmp = path .. ".part"
    os.remove(tmp)
    local wr = A.Writer:new{}
    if not wr:open(tmp, "epub") then rd:close(); return nil, "" end

    local clean = tonumber(cfg.clean) or 0
    local quotes = tonumber(cfg.quotes) or 0
    local halfwidth = tonumber(cfg.halfwidth) or 0
    local mtime = os.time()
    local count = 0
    local failed_total = 0
    while true do
        local entry = rd:next()
        if not entry then break end
        if entry.mode == "file" then
            local data = rd:extractToMemory(entry.path)
            if data then
                local low = entry.path:lower()
                -- 只轉內容檔；.opf（書名/作者等 metadata）保持原樣
                local texty = low:match("%.x?html$") or low:match("%.ncx$") or low:match("%.xml$")
                if texty then
                    if online then
                        -- 只譯正文；.ncx / .xml（目錄與 metadata）保持原文
                        if low:match("%.x?html$") then
                            if clean == 1 then data = Conv.clean(data) end
                            local out, _n, failed = self:translateHtmlSync(
                                data, target, self:trCacheFile(P.dir, target), offline)
                            if not out then
                                rd:close(); wr:close(); os.remove(tmp)
                                return nil, offline
                                    and _("沒有網絡，且快取不完整，無法翻譯。")
                                    or "translate failed"
                            end
                            if failed and failed > 0 then
                                failed_total = (failed_total or 0) + failed
                            end
                            data = out
                        end
                    else
                        if clean == 1 then data = Conv.clean(data) end
                        if mode == 1 then data = Conv.convert(data, "s2t")
                        elseif mode == 2 then data = Conv.convert(data, "t2s") end
                        if quotes == 1 then data = Conv.quotes(data, mode == 2 and 2 or 1) end
                        if halfwidth == 1 then data = Conv.halfwidth(data) end
                    end
                end
                wr:setZipCompression(entry.path == "mimetype" and "store" or "deflate")
                wr:addFileFromMemory(entry.path, data, mtime)
                count = count + 1
                if progress and (count % 5 == 0 or count == total_text) then
                    progress(count, total_text)
                end
            end
        end
    end
    rd:close(); wr:close()

    if cache then
        os.remove(cache)
        os.rename(tmp, cache)
        local f = io.open(cache_stamp, "w")
        if f then f:write(tostring(stamp)); f:close() end
        copyFile(cache, path)
    else
        os.remove(path)
        os.rename(tmp, path)
    end
    writeNum(P.ctmode, stamp)
    self:setAppliedLang("epub", path, target)
    if not bidir then
        -- 只保留當前語言的成品，其他語言的組裝檔清掉（逐段快取 jsonl 保留）
        local okD, iterD, nameD = pcall(lfs.dir, P.dir)
        if okD then
            for entry in iterD, nameD do
                local drop = false
                if entry:match("^book%.tr%-") then
                    drop = not entry:find(target, 1, true)
                elseif entry:match("^book%.s2t") then
                    drop = target ~= "zh-Hant"
                elseif entry:match("^book%.t2s") then
                    drop = target ~= "zh-Hans"
                end
                if drop then os.remove(P.dir .. "/" .. entry) end
            end
        end
        logger.info("translate: other language copies removed", target)
    end
    if failed_total > 0 then
        logger.warn("translate: book translated with gaps", tostring(failed_total))
        UIManager:show(Notification:new{
            text = T(_("有 %1 段未能翻譯，可稍後清除快取重試。"), tostring(failed_total)),
            timeout = 5,
        })
    end
    if tonumber(cfg.keep_orig) == 0 then os.remove(orig) end
    return count, ""
end

-- ── 非同步轉換（避免 UI 凍結）─────────────────────────────
function Qimao:progressDialog(text)
    local msg = InfoMessage:new{ text = text, timeout = 0 }
    UIManager:show(msg)
    return msg
end

local function updateDialog(msg, text)
    if msg and msg.setText then
        msg:setText(text)
        UIManager:setDirty(msg, "ui")
    end
end


function Qimao:progressStart(text)
    if self._bg then
        UIManager:show(Notification:new{ text = text, timeout = 3 })
        return nil
    end
    local msg = InfoMessage:new{ text = text, timeout = 0 }
    UIManager:show(msg)
    return msg
end

function Qimao:progressUpdate(msg, text)
    if msg then
        updateDialog(msg, text)
    else
        UIManager:show(Notification:new{ text = text, timeout = 2 })
    end
end

function Qimao:progressFinish(msg)
    if msg then UIManager:close(msg) end
end

-- 同步 KOReader 的 .sdr 書名快取
function Qimao:syncSdrTitle(epub, title)
    if not title or title == "" then return false end
    local meta = epub:gsub("%.epub$", ".sdr") .. "/metadata.epub.lua"
    if lfs.attributes(meta, "mode") ~= "file" then return false end
    local f = io.open(meta, "r")
    if not f then return false end
    local data = f:read("*a") or ""
    f:close()
    local safe = title:gsub("%%", "%%%%")
    local replaced
    data, replaced = data:gsub('(%["title"%]%s*=%s*")[^"]*(")', "%1" .. safe .. "%2", 1)
    if replaced == 0 then return false end
    local out = io.open(meta, "w")
    if not out then return false end
    out:write(data)
    out:close()
    return true
end

function Qimao:syncAllTitles()
    return 0
end

-- 網絡書：每次 resume 轉一章
function Qimao:convertDirAsync(dir, cfg, done)
    local mode = tonumber(cfg.s2t) or 0
    local clean = tonumber(cfg.clean) or 0
    local quotes = tonumber(cfg.quotes) or 0
    local halfwidth = tonumber(cfg.halfwidth) or 0
    local keep_orig = tonumber(cfg.keep_orig) or 0
    local files = {}
    local ok, iter, entry = pcall(lfs.dir, dir)
    if not ok then return done(0, _("無法讀取目錄")) end
    for name in iter, entry do
        if name:match("^%d+%.html$") then files[#files + 1] = name end
    end
    table.sort(files, function(a, b)
        return (tonumber(a:match("%d+")) or 0) < (tonumber(b:match("%d+")) or 0)
    end)
    local stamp = (tonumber(mode) or 0) * 100 + quotes * 10 + halfwidth
    local marker = dir .. "/" .. MODEFILE
    local full = (readNum(marker) ~= stamp)
    local msg = self:progressStart(T(_("轉換章節 0/%1…"), #files))
    local i = 1
    local function step()
        local name = files[i]
        if not name then
            writeNum(marker, stamp)
            self:progressFinish(msg)
            return done(i - 1, nil)
        end
        local path = dir .. "/" .. name
        local bak = path .. ".orig"
        local src
        if full then
            if lfs.attributes(bak, "mode") ~= "file" then copyFile(path, bak) end
            src = bak
        elseif lfs.attributes(bak, "mode") ~= "file" then
            copyFile(path, bak)
            src = bak
        end
        if src then
            local f = io.open(src, "rb")
            if f then
                local html = f:read("*a") or ""
                f:close()
                if clean == 1 then html = Conv.clean(html) end
                if mode == 1 then html = Conv.convert(html, "s2t")
                elseif mode == 2 then html = Conv.convert(html, "t2s") end
                if quotes == 1 then html = Conv.quotes(html, mode == 2 and 2 or 1) end
                if halfwidth == 1 then html = Conv.halfwidth(html) end
                local tmp = path .. ".tmp"
                local out = io.open(tmp, "wb")
                if out then
                    out:write(html); out:close()
                    os.remove(path); os.rename(tmp, path)
                    if keep_orig == 0 then os.remove(bak) end
                end
            end
        end
        i = i + 1
        self:progressUpdate(msg, T(_("轉換章節 %1/%2…"), i - 1, #files))
        UIManager:scheduleIn(0.01, step)
    end
    step()
end

-- 本地 EPUB：每 10 個項目 yield 一次
function Qimao:convertEpubAsync(path, cfg, done)
    local A = getArchiver()
    if not A then return done(nil, _("此版本沒有 archiver 模組")) end
    local attr = lfs.attributes(path, "size")
    if attr and attr > 120 * 1024 * 1024 then
        return done(nil, _("檔案超過 120 MB，建議在電腦處理"))
    end
    local P = self:epubPaths(path)
    local orig = P.orig
    if lfs.attributes(orig, "mode") ~= "file" and not copyFile(path, orig) then
        return done(nil, _("備份失敗"))
    end
    local rd = A.Reader:new{}
    if not rd:open(orig) then return done(nil, _("無法讀取 EPUB")) end
    local tmp = path .. ".part"
    os.remove(tmp)
    local wr = A.Writer:new{}
    if not wr:open(tmp, "epub") then
        rd:close()
        return done(nil, _("無法建立 EPUB"))
    end
    local mode = tonumber(cfg.s2t) or 0
    local clean = tonumber(cfg.clean) or 0
    local quotes = tonumber(cfg.quotes) or 0
    local halfwidth = tonumber(cfg.halfwidth) or 0
    local mtime = os.time()
    local count = 0
    local new_title
    local msg = self:progressStart(_("正在轉換 EPUB…"))
    local co = coroutine.create(function()
        while true do
            local entry = rd:next()
            if not entry then break end
            if entry.mode == "file" then
                local data = rd:extractToMemory(entry.path)
                if data then
                    local low = entry.path:lower()
                    local texty = low:match("%.x?html$") or low:match("%.ncx$") or low:match("%.xml$")
                    if texty then
                        if clean == 1 then data = Conv.clean(data) end
                        if mode == 1 then data = Conv.convert(data, "s2t")
                        elseif mode == 2 then data = Conv.convert(data, "t2s") end
                        if quotes == 1 then data = Conv.quotes(data, mode == 2 and 2 or 1) end
                        if halfwidth == 1 then data = Conv.halfwidth(data) end
                    end
                    wr:setZipCompression(entry.path == "mimetype" and "store" or "deflate")
                    wr:addFileFromMemory(entry.path, data, mtime)
                    count = count + 1
                end
            end
            if count % 10 == 0 then coroutine.yield(count) end
        end
    end)
    local function step()
        local ok, produced = coroutine.resume(co)
        if not ok then
            rd:close(); wr:close(); os.remove(tmp)
            self:progressFinish(msg)
            return done(nil, tostring(produced))
        end
        if coroutine.status(co) == "dead" then
            rd:close(); wr:close()
            os.remove(path)
            os.rename(tmp, path)
            writeNum(self:epubPaths(path).ctmode, self:stampOf(cfg))
            if tonumber(cfg.keep_orig) == 0 then os.remove(orig) end
            self:progressFinish(msg)
            return done(count, nil)
        end
        self:progressUpdate(msg, T(_("正在轉換 EPUB（%1 項）…"), produced))
        UIManager:scheduleIn(0.01, step)
    end
    step()
end

function Qimao:bookTitle()
    local d = self.ui and self.ui.document
    if d and d.getTitle then
        local ok, t = pcall(d.getTitle, d)
        if ok and t and t ~= "" then return t end
    end
    local file = d and d.file or ""
    local base = file:match("([^/]+)$") or ""
    return (base:gsub("%.[Ee][Pp][Uu][Bb]$", ""))
end

function Qimao:runMoonJob(kind, path, cfg, quiet, only)
    return Jobs.run(self, kind, path, cfg, quiet, only)
end

function Qimao:startJob(kind, path, cfg, only)
    return Jobs.start(self, kind, path, cfg, only)
end

-- ── 選單 ────────────────────────────────────────────────
-- ── 清除 ────────────────────────────────────────────────

-- 列出本書現存的語言快取（EPUB 看 book.tr-*，章節看 tr-*.jsonl）
-- 這本書是否還有原文備份
function Qimao:hasOrigBackup()
    local epub = self:currentEpub()
    if epub then
        local P = self:epubPaths(epub)
        if lfs.attributes(P.orig, "mode") ~= "file" then return false end
        -- 未轉換過的書不應該有備份；若檔案大小與現在的書相同，視為沒有改動過
        if self:appliedLang("epub", epub) ~= "" then return true end
        if lfs.attributes(P.ctmode, "mode") == "file" then return true end
        local a = lfs.attributes(P.orig, "size")
        local b = lfs.attributes(epub, "size")
        return a ~= nil and b ~= nil and a ~= b
    end
    local dir = self:currentDir()
    if not dir then return false end
    local ok, iter, name = pcall(lfs.dir, dir)
    if not ok then return false end
    for entry in iter, name do
        if entry:match("^%d+%.html%.orig$") then
            if self:appliedLang("dir", dir) ~= "" then return true end
            local base = entry:gsub("%.orig$", "")
            local a = lfs.attributes(dir .. "/" .. entry, "size")
            local b = lfs.attributes(dir .. "/" .. base, "size")
            if a ~= nil and b ~= nil and a ~= b then return true end
        end
    end
    return false
end

function Qimao:listCaches()
    local epub = self:currentEpub()
    if epub then
        local P = self:epubPaths(epub)
        local found = Cache.listLanguages(P.dir, "epub")
        -- 舊式 s2t/t2s 成品也要列出
        local has = {}
        for _i, lang in ipairs(found) do has[lang] = true end
        if lfs.attributes(P.s2t, "mode") == "file" and not has["zh-Hant"] then
            found[#found + 1] = "zh-Hant"
        end
        if lfs.attributes(P.t2s, "mode") == "file" and not has["zh-Hans"] then
            found[#found + 1] = "zh-Hans"
        end
        table.sort(found)
        return found
    end
    local dir = self:currentDir()
    if not dir then return {} end
    return Cache.listLanguages(dir, "dir")
end

function Qimao:clearLang(lang)
    local name = LANG_NAME[lang] or lang
    local epub = self:currentEpub()
    if epub then
        local P = self:epubPaths(epub)
        local cache, cache_stamp = self:trPaths(P.dir, lang)
        local existed = lfs.attributes(cache, "mode") == "file"
        os.remove(cache)
        os.remove(cache_stamp)
        os.remove(self:trCacheFile(P.dir, lang))
        if lang == "zh-Hant" then
            existed = existed or lfs.attributes(P.s2t, "mode") == "file"
            os.remove(P.s2t); os.remove(P.s2t_stamp)
        elseif lang == "zh-Hans" then
            existed = existed or lfs.attributes(P.t2s, "mode") == "file"
            os.remove(P.t2s); os.remove(P.t2s_stamp)
        end
        if self:appliedLang("epub", epub) == lang then
            self:setAppliedLang("epub", epub, nil)
        end
        UIManager:show(InfoMessage:new{
            text = existed and T(_("已清除%1快取，下次轉換會重新產生。"), name)
                or T(_("沒有%1快取可清除。"), name),
            timeout = 3,
        })
        return
    end
    local dir = self:currentDir()
    if not dir then
        UIManager:show(InfoMessage:new{ text = _("找不到章節快取。"), timeout = 3 })
        return
    end
    local jsonl = dir .. "/tr-" .. lang .. ".jsonl"
    local existed = lfs.attributes(jsonl, "mode") == "file"
    os.remove(jsonl)
    if self:appliedLang("dir", dir) == lang then
        self:setAppliedLang("dir", dir, nil)
    end
    self:suppressAuto(dir)
    local n = self:restoreDir(dir)
    if n > 0 then self:reloadCurrent() end
    UIManager:show(InfoMessage:new{
        text = (existed or n > 0) and T(_("已清除%1快取並還原 %2 章。"), name, n)
            or T(_("沒有%1快取可清除。"), name),
        timeout = 3,
    })
end


function Qimao:clearOrig()
    local epub = self:currentEpub()
    if epub then
        local ep = self:epubPaths(epub)
        local had = lfs.attributes(ep.orig, "mode") == "file"
        os.remove(ep.orig)
        UIManager:show(InfoMessage:new{
            text = had and _("已清除本書原文備份（之後無法還原）。")
                or _("本書沒有原文備份。"),
            timeout = 3,
        })
        return
    end
    local dir = self:currentDir()
    if not dir then
        UIManager:show(InfoMessage:new{ text = _("找不到章節快取。"), timeout = 3 })
        return
    end
    local n = 0
    local ok, iter, name = pcall(lfs.dir, dir)
    if ok then
        for f in iter, name do
            if f:match("^%d+%.html%.orig$") then
                os.remove(dir .. "/" .. f)
                n = n + 1
            end
        end
    end
    UIManager:show(InfoMessage:new{
        text = T(_("已清除本書 %1 個章節備份（之後無法還原）。"), n),
        timeout = 3,
    })
end

function Qimao:addToMainMenu(menu_items)
    Menu.build(self, menu_items)
end

function Qimao:hookPanel()
    return Menu.hookPanel(self)
end

-- 由月讀 session 取得目前章節所屬的工作目錄（不依賴 document.file）
function Qimao:currentChapterDir()
    local okS, Session = pcall(require, "reader.session")
    if not okS or type(Session) ~= "table" or type(Session.current) ~= "function" then return nil end
    local s = Session.current()
    local id = s and s.identity
    if not id or not id.source or id.source.type ~= "chapter" then return nil end
    local okP, Paths = pcall(require, "utils.paths")
    if not okP or type(Paths) ~= "table" then return nil end
    local ok, dir = pcall(Paths.bookWorkDir, id.stable_id, id.source_id)
    if ok and type(dir) == "string" then
        return dir, tonumber(id.chapter_idx)
    end
    return nil
end

-- 本次是否會呼叫 Edge
-- 月讀的書目資料若帶語言，就用它判斷章節書
function Qimao:sessionBookLanguage()
    local okS, Session = pcall(require, "reader.session")
    if not okS or type(Session) ~= "table" or type(Session.current) ~= "function" then return nil end
    local session = Session.current()
    local book = session and session.identity and session.identity.book
    if type(book) ~= "table" then return nil end
    for _i, key in ipairs({ "language", "lang", "dc_language" }) do
        local value = book[key]
        if type(value) == "string" and value ~= "" then return value end
    end
    return nil
end

-- 記錄「這本書上一次套用了哪個目標語言」。
-- metadata 永遠是原始的，單靠它無法知道內文被轉過，會誤判「已經是目標語言」。
-- 工作目錄：EPUB 由 epubPaths 決定，章節書就是章節目錄本身
function Qimao:workDirFor(kind, path)
    if kind == "epub" then return self:epubPaths(path).dir end
    return path
end

function Qimao:appliedLangFile(kind, path)
    return Cache.appliedLangFile(self:workDirFor(kind, path))
end

function Qimao:appliedLang(kind, path)
    return Cache.appliedLang(self:workDirFor(kind, path))
end

function Qimao:setAppliedLang(kind, path, lang)
    Cache.setAppliedLang(self:workDirFor(kind, path), lang)
end

-- 書本是否已等於目標語言。
-- 繁／簡不可信 metadata（轉換後 OPF 仍是舊的 dc:language），要看現在的內容；
-- 其他語言沒有可靠偵測方法，才用 metadata 比對。
function Qimao:alreadyTargetLang(kind, path, cfg)
    cfg = cfg or self:readCfg()
    local target = self:targetLang(cfg)
    if target == "" then return false end

    -- 章節書會不斷新增章節，不能整本當成已完成；交給 .applied_mode 逐章判斷
    if kind ~= "epub" then return false end

    local applied = self:appliedLang(kind, path)
    if applied ~= "" then
        local same = applied == target
        logger.info("translate: applied language", applied, "target", target, same and "same" or "differs")
        return same
    end

    if Trans.isScriptTarget(target) then
        local mode = (target == "zh-Hant") and 1 or 2
        local sample
        if kind == "epub" then
            sample = self:epubSample(path)
        else
            sample = self:chapterSample(path)
        end
        local same = sample ~= nil and self:textMatchesTarget(sample, mode)
        if same then
            logger.info("translate: content already target script", tostring(target))
        end
        return same
    end

    local src = (kind == "epub") and self:bookLanguage(path) or self:sessionBookLanguage()
    local same = Trans.sameLanguage(target, src)
    if same then
        logger.info("translate: language already matches target", tostring(target), tostring(src))
    end
    return same
end

function Qimao:needsOnline(kind, path, cfg)
    cfg = cfg or self:readCfg()
    local target = self:targetLang(cfg)
    if target == "" then return false end
    local chinese
    if kind == "epub" then
        chinese = self:epubChineseContent(path)
    else
        chinese = self:htmlIsChinese(self:chapterSample(path) or "")
    end
    return self:isOnlineTarget(target, chinese, cfg)
end

-- 章節書是否仍有工作：設定變了，或有新章節（idx 大於已處理的最大值）
-- 單一檔案內容是否已是目標字形（以 mtime 快取，避免每次重讀）
function Qimao:fileMatchesScript(path, mode, mtime)
    self._script_cache = self._script_cache or {}
    local key = path .. "|" .. tostring(mtime) .. "|" .. tostring(mode)
    local hit = self._script_cache[key]
    if hit ~= nil then return hit end
    local f = io.open(path, "rb")
    local data = f and (f:read(4096) or "") or ""
    if f then f:close() end
    local value = self:textMatchesTarget(data, mode)
    self._script_cache[key] = value
    return value
end

-- 指定章節是否需要翻譯（只看這一章的內容）
function Qimao:chapterNeedsWork(dir, idx, cfg)
    local target = self:targetLang(cfg or self:readCfg())
    if target == "" then return false end
    local mode = (target == "zh-Hant" and 1) or (target == "zh-Hans" and 2) or 0
    if mode == 0 then
        -- 非字形目標無法靠內容判斷，退回整本判斷
        return self:dirNeedsWork(dir, cfg)
    end
    local path = dir .. "/" .. tostring(idx) .. ".html"
    if lfs.attributes(path, "mode") ~= "file" then return false end
    local mtime = lfs.attributes(path, "modification") or 0
    return not self:fileMatchesScript(path, mode, mtime)
end

function Qimao:dirNeedsWork(dir, cfg)
    -- 只看標記與新章節；內容層面的「漏譯」由標記版本升級一次性修正
    local work = Chapter.needsWork(self, dir, cfg)
    if not work then logger.info("translate: no new chapters, skip", dir) end
    return work
end


function Qimao:installHooks()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    if not ok or type(ReaderUI) ~= "table" then return false end
    for _idx, name in ipairs({ "showReader", "switchDocument" }) do
        local orig = ReaderUI[name]
        if type(orig) == "function" and not ReaderUI["_ct_" .. name] then
            ReaderUI["_ct_" .. name] = true
            ReaderUI[name] = function(self_, file, ...)
                local plugin = CURRENT
                if plugin and plugin.autoPrepare then
                    local ok2, err = pcall(plugin.autoPrepare, plugin, file)
                    if not ok2 then dbg("autoPrepare hook failed: %s", tostring(err)) end
                end
                return orig(self_, file, ...)
            end
        end
    end
    return true
end

function Qimao:init()
    CURRENT = self
    dbg("init (plugin loaded)")
    self.ui.menu:registerToMainMenu(self)
    local okp, hooked = pcall(self.hookPanel, self)
    if not okp or not hooked then
        logger.warn("translate: panel hook skipped", hooked)
    end
    local ok, installed = pcall(self.installHooks, self)
    if not ok or not installed then
        logger.warn("translate: hooks not installed", installed)
    else
        logger.info("translate: hooks installed")
    end
end

return Qimao

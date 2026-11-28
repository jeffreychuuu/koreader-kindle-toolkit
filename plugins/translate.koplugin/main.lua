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

local CONFIG = DataStorage:getDataDir() .. "/translate.cfg"
local CONFIG_OLD = DataStorage:getDataDir() .. "/s2t.cfg"
local CACHE = DataStorage:getDataDir() .. "/.moon/cache"
local MARKER = ".typography"
local MODEFILE = ".applied_mode"
local DICT = DataStorage:getDataDir() .. "/plugins/book.koplugin/features/ime/opencc.sqlite3"

local Trans = require("translate")

local DEFAULTS = { s2t = 1, lang = "", force_online = 0, clean = 1, debug = 0, auto = 0, quotes = 1, halfwidth = 0, keep_orig = 1, bidir = 1 }

-- 語言選單：值 → 顯示名
local LANGS = {
    { code = "zh-Hant", name = _("繁體中文") },
    { code = "zh-Hans", name = _("简体中文") },
    { code = "en", name = _("English") },
    { code = "ja", name = _("日本語") },
    { code = "ko", name = _("한국어") },
    { code = "fr", name = _("Français") },
    { code = "de", name = _("Deutsch") },
    { code = "es", name = _("Español") },
    { code = "ru", name = _("Русский") },
}
local LANG_NAME = {}
for _i, item in ipairs(LANGS) do LANG_NAME[item.code] = item.name end

local LABELS = { [0] = _("原文"), [1] = _("簡轉繁"), [2] = _("繁轉簡") }

-- 每次開書 KOReader 都會建立新的 plugin 實例，但背景監看只可以有一份，
-- 所以以下狀態全部放在模組層級共用。
local CURRENT              -- 目前 reader 使用的實例
local WATCHER_STARTED = false
local BUSY = {}            -- pathKey -> task key（避免重複入隊）
local BUSY_SINCE = {}      -- pathKey -> os.time()（查不到任務時的保險）
local STARTING = {}        -- 已排定延後啟動的檔案
local SKIP_AUTO = {}       -- 改過語言、等重開書才自動轉換

-- 同一個檔案可能有相對與絕對兩種寫法，統一成 realpath 作 key
local function pathKey(path)
    if type(path) ~= "string" then return tostring(path) end
    local ok, resolved = pcall(ffiutil.realpath, path)
    return (ok and resolved) or path
end


-- ── 診斷記錄（寫入 koreader/translate-debug.log，方便排查）─────
local DEBUG_LOG = DataStorage:getDataDir() .. "/translate-debug.log"

local function dbg(fmt, ...)
    local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
    logger.info("s2t: " .. msg)
    local f = io.open(DEBUG_LOG, "a")
    if not f then return end
    f:write(os.date("%m-%d %H:%M:%S "), msg, "\n")
    f:close()
end

local Qimao = WidgetContainer:extend{
    name = "s2t",
    is_doc_only = false,
}

-- ── 設定 ────────────────────────────────────────────────
local function parseKv(path)
    local out = {}
    local f = io.open(path, "r")
    if not f then return nil end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k and v then out[k] = tonumber(v) or v end
    end
    f:close()
    return out
end

function Qimao:readCfg()
    local cfg = {}
    for k, v in pairs(DEFAULTS) do cfg[k] = v end
    local got = parseKv(CONFIG)
    if not got and CONFIG_OLD ~= CONFIG then
        -- 由舊版 s2t.cfg 遷移（一次）
        got = parseKv(CONFIG_OLD)
        if got then
            for k, v in pairs(got) do if cfg[k] ~= nil then cfg[k] = v end end
            pcall(self.writeCfg, self, cfg)
            return cfg
        end
    end
    if got then for k, v in pairs(got) do if cfg[k] ~= nil then cfg[k] = v end end end
    return cfg
end

function Qimao:writeCfg(cfg)
    local f = io.open(CONFIG, "w")
    if not f then return false end
    local lang = type(cfg.lang) == "string" and cfg.lang or ""
    f:write(string.format(
        "# 翻譯 設定\nauto = %d\ns2t = %d\nlang = %s\nforce_online = %d\nclean = %d\nquotes = %d\nhalfwidth = %d\nkeep_orig = %d\nbidir = %d\ndebug = %d\n",
        cfg.auto or 0, cfg.s2t or 0, lang, cfg.force_online or 0, cfg.clean or 0, cfg.quotes or 0,
        cfg.halfwidth or 0, cfg.keep_orig or 0, cfg.bidir or 0, cfg.debug or 0))
    f:close()
    return true
end

-- 目標語言：新欄位 lang 優先，未設定時沿用舊 s2t（1=繁 2=簡）
function Qimao:targetLang(cfg)
    cfg = cfg or self:readCfg()
    local lang = cfg.lang
    if type(lang) == "string" and lang ~= "" then return lang end
    local n = tonumber(cfg.s2t) or 0
    if n == 1 then return "zh-Hant" end
    if n == 2 then return "zh-Hans" end
    return ""
end

function Qimao:setLang(lang)
    local cfg = self:readCfg()
    cfg.lang = lang or ""
    if cfg.lang == "zh-Hant" then cfg.s2t = 1
    elseif cfg.lang == "zh-Hans" then cfg.s2t = 2
    else cfg.s2t = 0 end
    self:writeCfg(cfg)
    for k in pairs(BUSY) do BUSY[k] = nil end
    for k in pairs(BUSY_SINCE) do BUSY_SINCE[k] = nil end
    -- 改完語言唔好即刻重譯正在看的書，等重開書或用「立即轉換」
    local ui = CURRENT and CURRENT.ui
    local file = ui and ui.document and ui.document.file
    if type(file) == "string" then
        SKIP_AUTO[pathKey(file)] = true
        dbg("skip auto until reopen: %s", tostring(file))
    end
end

-- ── OpenCC 詞表 ─────────────────────────────────────────
local dict, dict_max

local function openDict()
    if dict then return dict end
    if lfs.attributes(DICT, "mode") ~= "file" then return nil end
    local ok, conn = pcall(require("lua-ljsqlite3/init").open, DICT, "ro")
    if not ok or not conn then return nil end
    dict, dict_max = conn, {}
    local stmt = conn:prepare("SELECT k, v FROM meta WHERE k IN ('s2t_max','t2s_max')")
    for row in stmt:rows() do dict_max[row[1]:sub(1, 3)] = tonumber(row[2]) end
    stmt:close()
    return dict
end

local function chars(s)
    local out, i = {}, 1
    while i <= #s do
        local b = s:byte(i)
        local n = 1
        if b >= 0xF0 then n = 4
        elseif b >= 0xE0 then n = 3
        elseif b >= 0xC0 then n = 2 end
        out[#out + 1] = s:sub(i, i + n - 1)
        i = i + n
    end
    return out
end

local function lookup(tbl, keys)
    local map = {}
    local conn = openDict()
    if not conn then return map end
    local CHUNK = 500
    for first = 1, #keys, CHUNK do
        local last = math.min(#keys, first + CHUNK - 1)
        local stmt = conn:prepare("SELECT k, v FROM " .. tbl .. " WHERE k IN (?"
            .. string.rep(",?", last - first) .. ")")
        for i = first, last do stmt:bind1(i - first + 1, keys[i]) end
        for row in stmt:rows() do map[row[1]] = row[2] end
        stmt:close()
    end
    return map
end

local function convertText(text, tbl)
    local cs = chars(text)
    local max = (dict_max and dict_max[tbl]) or 2
    local keys, seen = {}, {}
    for i = 1, #cs do
        for j = i, math.min(#cs, i + max - 1) do
            local key = table.concat(cs, "", i, j)
            if not seen[key] then seen[key] = true; keys[#keys + 1] = key end
        end
    end
    local map = lookup(tbl, keys)
    local out, i = {}, 1
    while i <= #cs do
        local hit, len
        for n = math.min(max, #cs - i + 1), 2, -1 do
            local cand = table.concat(cs, "", i, i + n - 1)
            if map[cand] then hit, len = map[cand], n; break end
        end
        if not hit then hit, len = map[cs[i]] or cs[i], 1 end
        out[#out + 1] = hit
        i = i + len
    end
    return table.concat(out)
end

-- 逐個文字節點轉換
local function convertMarkup(html, tbl)
    return (html:gsub(">([^<]+)<", function(text)
        if not text:find("[\128-\255]") then return nil end
        return ">" .. convertText(text, tbl) .. "<"
    end))
end

-- 引號轉換：大陸 “” ‘’ ↔ 台港 「」 『』
local function isCJK(ch)
    if not ch then return false end
    local b = ch:byte(1)
    return b ~= nil and b >= 0xE2 and b <= 0xEF
end

local function isDigit(ch)
    return ch ~= nil and ch:match("^%d$") ~= nil
end

local function convertQuotesText(text, direction)
    local cs = chars(text)
    local out, i = {}, 1
    while i <= #cs do
        local ch = cs[i]
        if ch == "\226\128\166" then                    -- …
            local j = i
            while cs[j + 1] == ch do j = j + 1 end
            out[#out + 1] = (direction == 1) and "\226\128\166" or "\226\128\166\226\128\166"
            i = j + 1
        elseif ch == "\226\128\148" then                -- —
            local j = i
            while cs[j + 1] == ch do j = j + 1 end
            if direction == 1 then
                out[#out + 1] = ch
            elseif isDigit(cs[i - 1]) and isDigit(cs[j + 1]) then
                out[#out + 1] = ch                          -- 數字範圍 1990—2000 不動
            else
                out[#out + 1] = ch .. ch
            end
            i = j + 1
        else
            if direction == 1 then
                if ch == "\226\128\156" then ch = "\227\128\140"
                elseif ch == "\226\128\157" then ch = "\227\128\141"
                elseif ch == "\226\128\152" and isCJK(cs[i + 1]) then ch = "\227\128\142"
                elseif ch == "\226\128\153" and isCJK(cs[i - 1]) then ch = "\227\128\143"
                end
            else
                if ch == "\227\128\140" then ch = "\226\128\156"
                elseif ch == "\227\128\141" then ch = "\226\128\157"
                elseif ch == "\227\128\142" then ch = "\226\128\152"
                elseif ch == "\227\128\143" then ch = "\226\128\153"
                end
            end
            out[#out + 1] = ch
            i = i + 1
        end
    end
    return table.concat(out)
end

-- 半形標點轉全形：只在中文旁邊轉，避免破壞英文、數字（3.14、1,000、O’Brien）
local HALF_TO_FULL = {
    [","] = "，", ["."] = "。", ["?"] = "？", ["!"] = "！",
    [":"] = "：", [";"] = "；", ["("] = "（", [")"] = "）",
}

local function isAsciiAlnum(ch)
    return ch ~= nil and ch:match("^[%%w]$") ~= nil
end

local function convertHalfwidthText(text)
    local cs = chars(text)
    local out, i = {}, 1
    while i <= #cs do
        local ch = cs[i]
        local prev, nxt = cs[i - 1], cs[i + 1]
        if ch == "." and cs[i + 1] == "." and cs[i + 2] == "."
            and (isCJK(prev) or isCJK(cs[i + 3])) then
            out[#out + 1] = "\226\128\166"
            i = i + 3
        else
            local full = HALF_TO_FULL[ch]
            if full and (isCJK(prev) or isCJK(nxt))
                and not (isAsciiAlnum(prev) and isAsciiAlnum(nxt)) then
                out[#out + 1] = full
            else
                out[#out + 1] = ch
            end
            i = i + 1
        end
    end
    return table.concat(out)
end

local function convertHalfwidthMarkup(html)
    return (html:gsub(">([^<]+)<", function(text)
        if text:find("[,%.%?!:;%(%)]") then
            return ">" .. convertHalfwidthText(text) .. "<"
        end
        return nil
    end))
end

local function convertQuotesMarkup(html, direction)
    return (html:gsub(">([^<]+)<", function(text)
        if not text:find("[\128-\255]") then return nil end
        return ">" .. convertQuotesText(text, direction) .. "<"
    end))
end

local function cleanMarkup(html)
    html = html:gsub('%sstyle="[^"]*"', "")
    html = html:gsub("%sstyle='[^']*'", "")
    html = html:gsub("</?font[^>]*>", "")
    html = html:gsub("<br%s*/?>(%s*<br%s*/?>)+", "</p><p>")
    html = html:gsub("<p[^>]*>%s*</p>", "")
    html = html:gsub("&nbsp;", " ")
    return html
end

-- ── 目錄工具 ─────────────────────────────────────────────
local function isChapterDir(dir)
    local ok, iter, entry = pcall(lfs.dir, dir)
    if not ok then return false end
    for name in iter, entry do
        if name:match("^%d+%.html$") then return true end
    end
    return false
end

-- marker 格式："<stamp>:<maxIdx>"（stamp 由目標語言、標點、半形設定混合而成）
local function readMarker(path)
    local f = io.open(path, "r")
    if not f then return nil, 0 end
    local v = f:read("*a") or ""
    f:close()
    local stamp, maxidx = v:match("(%d+):(%d+)")
    if stamp then return tonumber(stamp), tonumber(maxidx) or 0 end
    local n = v:match("%d+")
    return n and tonumber(n) or nil, 0
end

local function writeMarker(path, stamp, maxidx)
    local f = io.open(path, "w")
    if f then f:write(string.format("%d:%d", stamp, maxidx or 0)); f:close() end
end

local function readNum(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = f:read("*a"); f:close()
    return tonumber((v or ""):match("%d+"))
end

local function writeNum(path, v)
    local f = io.open(path, "w")
    if f then f:write(tostring(v)); f:close() end
end

local function copyFile(src, dst)
    local a = io.open(src, "rb")
    if not a then return false end
    local data = a:read("*a"); a:close()
    local b = io.open(dst, "wb")
    if not b then return false end
    b:write(data); b:close()
    return true
end

-- 逐檔轉換：mode 改變時全部由 .orig 重建；否則只處理未有 .orig 的新章節
function Qimao:ensureDir(dir, mode, clean, quotes, halfwidth, keep_orig, lang, force_online)
    return self:convertDirBlocking(dir, {
        s2t = mode, lang = lang, force_online = force_online,
        clean = clean, quotes = quotes,
        halfwidth = halfwidth, keep_orig = keep_orig,
    })
end

function Qimao:purgeConvFiles(dir)
    local n = 0
    local ok, iter, name = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for f in iter, name do
        if f:match("%.conv%d%d%.html$") then
            os.remove(dir .. "/" .. f)
            n = n + 1
        end
    end
    return n
end

function Qimao:restoreDir(dir)
    local n = 0
    local ok, iter, entry = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for name in iter, entry do
        local base = name:match("^(%d+%.html)%.orig$")
        if base then
            if copyFile(dir .. "/" .. name, dir .. "/" .. base) then n = n + 1 end
            os.remove(dir .. "/" .. name)
        end
    end
    os.remove(dir .. "/" .. MODEFILE)
    self:setAppliedLang("dir", dir, nil)
    return n
end

function Qimao:currentDir()
    local file = self.ui and self.ui.document and self.ui.document.file
    if type(file) == "string" then
        local dir = file:match("^(.*)/[^/]+$")
        if dir and dir:find("/.moon/cache/", 1, true) and isChapterDir(dir) then return dir end
    end
    local newest, newest_m = nil, 0
    local ok, sources = pcall(lfs.dir, CACHE)
    if not ok then return nil end
    for src in sources do
        if src ~= "." and src ~= ".." then
            local bookdir = CACHE .. "/" .. src .. "/book"
            local ok2, books = pcall(lfs.dir, bookdir)
            if ok2 then
                for slug in books do
                    if slug ~= "." and slug ~= ".." then
                        local d = bookdir .. "/" .. slug
                        local ok3, files = pcall(lfs.dir, d)
                        if ok3 then
                            for name in files do
                                if name:match("^%d+%.html$") then
                                    local attr = lfs.attributes(d .. "/" .. name)
                                    if attr and (attr.modification or 0) > newest_m then
                                        newest, newest_m = d, attr.modification or 0
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return newest
end

-- 自動模式：在開書／切章前把章節轉好
-- 自動模式：靜默在背景轉換，不顯示任何對話框
-- 需要聯網的操作先確認連線（未連線時 KOReader 會引導開 Wi-Fi）
function Qimao:withNetwork(fn)
    local okN, NetworkMgr = pcall(require, "ui/network/manager")
    if not okN or type(NetworkMgr) ~= "table" then return fn() end
    if NetworkMgr:isConnected() then return fn() end
    logger.info("s2t: network not connected, asking")
    if NetworkMgr:willRerunWhenConnected(fn) then return end
    return fn()
end


function Qimao:autoPrepareEpub(file, cfg)
    local stamp = self:stampOf(cfg)
    local P = self:epubPaths(file)
    local done = readNum(P.ctmode)
    dbg("autoPrepareEpub ctmode=%s stamp=%s lang=%s s2t=%s", tostring(done), tostring(stamp),
        tostring(cfg.lang), tostring(cfg.s2t))
    if done == stamp then
        logger.info("s2t: epub already converted, skip", file)
        return
    end
    if self:alreadyTargetLang("epub", file, cfg) then
        logger.info("s2t: already target language, skip", file)
        writeNum(P.ctmode, stamp)
        return
    end
    local sample = self:epubSample(file)
    logger.info("s2t: epub sample", tostring(sample and #sample or 0))
    if sample and self:textMatchesTarget(sample, tonumber(cfg.s2t) or 0) then
        writeNum(P.ctmode, stamp)
        logger.info("s2t: epub already target script, skip", file)
        return
    end
    logger.info("s2t: auto epub", file)
    -- 不論離線或 Edge，都等閱讀介面就緒後開進度視窗
    local key = pathKey(file)
    if STARTING[key] then return end
    STARTING[key] = true
    UIManager:scheduleIn(2, function()
        STARTING[key] = nil
        local plugin = CURRENT
        if not plugin then return end
        dbg("deferred startJob %s", key)
        plugin:startJob("epub", key, cfg)
    end)
end

-- ── 本地 EPUB ────────────────────────────────────────────
local function getArchiver()
    local ok, mod = pcall(require, "ffi/archiver")
    if ok and mod then return mod end
    return nil
end

local function isEpubPath(p)
    return type(p) == "string" and p:lower():match("%.epub$") ~= nil
end

function Qimao:autoPrepare(file)
    local cfg = self:readCfg()
    dbg("autoPrepare file=%s auto=%s", tostring(file), tostring(cfg.auto))
    if type(file) == "string" then SKIP_AUTO[pathKey(file)] = nil end
    if tonumber(cfg.auto) ~= 1 then return end
    if type(file) ~= "string" then return end
    if isEpubPath(file) and not file:find("/.moon/cache/", 1, true) then
        local ok, err = pcall(self.autoPrepareEpub, self, file, cfg)
        if not ok then
            logger.warn("s2t: autoPrepareEpub failed", tostring(err))
        end
        return
    end
    if not file:find("/.moon/cache/", 1, true) then return end
    local name = file:match("([^/]+)$") or ""
    if not name:match("^%d+%.html$") then return end
    local dir = file:match("^(.*)/[^/]+$")
    if not dir then return end
    local mode = tonumber(cfg.s2t) or 0
    local kv = parseKv(dir .. "/" .. MARKER)
    if kv and kv.s2t ~= nil then mode = tonumber(kv.s2t) or 0 end
    local ok, n = pcall(self.ensureDir, self, dir, mode, tonumber(cfg.clean) or 0, tonumber(cfg.quotes) or 0, tonumber(cfg.halfwidth) or 0,
        tonumber(cfg.keep_orig) or 0, cfg.lang or "", tonumber(cfg.force_online) or 0)
    if not ok then
        logger.warn("s2t: ensureDir failed", n)
    else
        logger.info("s2t: auto converted", tostring(n), "mode=" .. tostring(mode), dir)
    end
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
                if plugin then pcall(plugin.autoPrepare, plugin, file) end
                return orig(self_, file, ...)
            end
        end
    end
    return true
end

function Qimao:stampOf(cfg)
    -- 影響輸出的所有設定都要入 stamp，否則切換後會誤用舊快取
    local flags = (tonumber(cfg.s2t) or 0) * 16
        + (tonumber(cfg.quotes) or 0) * 8
        + (tonumber(cfg.halfwidth) or 0) * 4
        + (tonumber(cfg.clean) or 0) * 2
        + (tonumber(cfg.force_online) or 0)
    local h = 0
    local lang = tostring(cfg.lang or "")
    for i = 1, #lang do h = (h * 37 + lang:byte(i)) % 100000 end
    return h * 1000 + flags
end

-- ── 翻譯 ────────────────────────────────────────────────

function Qimao:trCacheFile(dir, target)
    return dir .. "/book.tr-" .. target .. ".jsonl"
end

function Qimao:trPaths(dir, target)
    local book = dir .. "/book.tr-" .. target
    return book, book .. ".stamp"
end

-- 判斷一段 HTML 是否含有足夠的中文字（用 OpenCC 詞表）
function Qimao:htmlIsChinese(html)
    if type(html) ~= "string" then return false end
    local sample = html:sub(1, 4000)
    local sc, tc = self:scriptCounts(sample)
    if not sc or not tc then return false end
    return (sc + tc) > 10
end

-- 同步翻譯一段 HTML：快取命中時不呼叫 API
function Qimao:translateHtmlSync(html, target, cache_file)
    local texts = Trans.texts(html)
    if #texts == 0 then return html, 0 end
    local lookup = Trans.cacheLoad(cache_file)
    local missing, seen = {}, {}
    for _i, text in ipairs(texts) do
        if not lookup[text] and not seen[text] then
            seen[text] = true
            missing[#missing + 1] = text
        end
    end
    local failed = 0
    if #missing > 0 then
        local map, err, failures = Trans.translateListSync(missing, target)
        if map then
            Trans.cacheAppend(cache_file, map, missing)
            for k, v in pairs(map) do lookup[k] = v end
        end
        failed = (failures and #failures) or 0
        if failed > 0 then
            logger.warn("s2t: segments not translated", tostring(failed), tostring(err))
        end
    end
    local out, n = Trans.rewrite(html, lookup)
    -- 完全譯唔到（例如離線）才算失敗；部分失敗就照寫，保留原文
    if next(lookup) == nil then return nil, 0, "translate failed" end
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
    self._langcache = self._langcache or {}
    local cached = self._langcache[path]
    if cached ~= nil then return cached or nil end
    local A = getArchiver()
    if not A then return nil end
    local rd = A.Reader:new{}
    if not rd:open(path) then return nil end
    local lang
    for _i = 1, 60 do
        local entry = rd:next()
        if not entry then break end
        if entry.mode == "file" and entry.path:lower():match("%.opf$") then
            local data = rd:extractToMemory(entry.path)
            if data then
                lang = data:match("<dc:language[^>]*>%s*([^<%s]+)")
            end
            break
        end
    end
    rd:close()
    self._langcache[path] = lang or false
    return lang
end

-- 已開啟的書可直接問 KOReader
function Qimao:bookLanguage(path)
    local d = self.ui and self.ui.document
    local props = self.ui and self.ui.doc_props
    if d and props and (d.file == path) and type(props.language) == "string" and props.language ~= "" then
        return props.language
    end
    return self:epubLanguage(path)
end

-- 書本級判斷：中文書 + 中文目標 = 離線簡繁；其餘 = Edge 翻譯
-- 目前內文是否中文（metadata 會過期，一律看內容）。以 mtime 做快取避免重複掃 zip
function Qimao:epubChineseContent(path)
    self._zh_cache = self._zh_cache or {}
    local mtime = lfs.attributes(path, "modification") or 0
    local key = tostring(path) .. "|" .. tostring(mtime)
    if self._zh_cache[key] ~= nil then return self._zh_cache[key] end
    local value = self:htmlIsChinese(self:epubSample(path) or "")
    self._zh_cache[key] = value
    return value
end


function Qimao:epubIsChinese(path)
    local A = getArchiver()
    if not A then return false end
    local rd = A.Reader:new{}
    if not rd:open(path) then return false end
    local sample
    for _i = 1, 40 do
        local entry = rd:next()
        if not entry then break end
        if entry.mode == "file" and entry.path:lower():match("%.x?html$") then
            local data = rd:extractToMemory(entry.path)
            if data and #data > 200 then sample = data; break end
        end
    end
    rd:close()
    return self:htmlIsChinese(sample)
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
                    if clean == 1 then data = cleanMarkup(data) end
                    if mode == 1 then data = convertMarkup(data, "s2t")
                    elseif mode == 2 then data = convertMarkup(data, "t2s") end
                    if quotes == 1 then data = convertQuotesMarkup(data, mode == 2 and 2 or 1) end
                    if halfwidth == 1 then data = convertHalfwidthMarkup(data) end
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
        logger.info("s2t: title sync(moon db)", tostring(done), tostring(cur))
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
    logger.info("s2t: title sync(sqlite)", tostring(ok2))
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
function Qimao:convertDirBlocking(dir, cfg, progress)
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
    local full = (cur_stamp ~= stamp)
    local done_n, max_idx = 0, math.max(cur_max or 0, 0)
    for i = 1, #files do
        local idx = tonumber(files[i]:match("%d+")) or 0
        local skip = false
        if not full and cur_stamp == stamp and idx <= max_idx then skip = true end
        local path = dir .. "/" .. files[i]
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
                    if clean == 1 then html = cleanMarkup(html) end
                    local out_html, _n, err = self:translateHtmlSync(
                        html, target, dir .. "/tr-" .. target .. ".jsonl")
                    if not out_html then
                        logger.warn("s2t: translate chapter failed", files[i], tostring(err))
                    else
                        html = out_html
                    end
                else
                    if clean == 1 then html = cleanMarkup(html) end
                    if mode == 1 then html = convertMarkup(html, "s2t")
                    elseif mode == 2 then html = convertMarkup(html, "t2s") end
                    if quotes == 1 then html = convertQuotesMarkup(html, mode == 2 and 2 or 1) end
                    if halfwidth == 1 then html = convertHalfwidthMarkup(html) end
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
    if done_n > 0 or cur_stamp ~= stamp then
        writeMarker(marker, stamp, max_idx)
    end
    if done_n > 0 then
        self:setAppliedLang("dir", dir, target)
    end
    return done_n
end

-- 判斷一段文字屬於簡體還是繁體（用同一份 OpenCC 詞表）
function Qimao:scriptCounts(text)
    local cs = chars(text)
    local uniq, keys = {}, {}
    for _i, ch in ipairs(cs) do
        if not uniq[ch] and ch:byte(1) and ch:byte(1) >= 0xE2 then
            uniq[ch] = true
            keys[#keys + 1] = ch
        end
    end
    if #keys == 0 then return nil end
    local simp = lookup("s2t", keys)
    local trad = lookup("t2s", keys)
    local sc, tc = 0, 0
    for _i, ch in ipairs(keys) do
        if simp[ch] and simp[ch] ~= ch then sc = sc + 1 end
        if trad[ch] and trad[ch] ~= ch then tc = tc + 1 end
    end
    return sc, tc
end

local function stripTags(html)
    return (html:gsub("<[^>]->", " "):gsub("%s+", " "))
end

function Qimao:textMatchesTarget(text, target)
    if not text or #text < 120 then return false end
    local sc, tc = self:scriptCounts(text)
    logger.info("s2t: script sample", tostring(sc), tostring(tc), "target=" .. tostring(target))
    if not sc then return false end
    local slack = function(n) return math.max(3, math.floor(n * 0.03)) end
    if target == 1 then return tc > 0 and sc <= slack(tc) end
    if target == 2 then return sc > 0 and tc <= slack(sc) end
    return false
end

function Qimao:chapterSample(dir)
    local ok, iter, name = pcall(lfs.dir, dir)
    if not ok then return nil end
    for f in iter, name do
        if f:match("^%d+%.html$") then
            local fd = io.open(dir .. "/" .. f, "rb")
            if fd then
                local data = fd:read(16384) or ""
                fd:close()
                return stripTags(data)
            end
        end
    end
    return nil
end

function Qimao:epubSample(path)
    local A = getArchiver()
    if not A then return nil end
    local rd = A.Reader:new{}
    if not rd:open(path) then return nil end
    local parts, total = {}, 0
    while total < 12000 do
        local e = rd:next()
        if not e then break end
        if e.mode == "file" and e.size and e.size > 400 and e.path:lower():match("%.x?html$") then
            local data = rd:extractToMemory(e.path)
            if data and #data > 400 then
                local txt = stripTags(data:sub(1, 16384))
                if #txt > 100 then
                    parts[#parts + 1] = txt
                    total = total + #txt
                end
            end
        end
    end
    rd:close()
    if #parts == 0 then return nil end
    return table.concat(parts, " ")
end

-- 本地書的備份與快取放在月讀的工作目錄，刪書時由月讀一併清走
function Qimao:epubPaths(path)
    local okP, Paths = pcall(require, "utils.paths")
    if okP and type(Paths) == "table" and Paths.bookWorkDir then
        local okD, dir = pcall(Paths.bookWorkDir, path, "local")
        if okD and type(dir) == "string" then
            pcall(Paths.ensureDir, dir)
            if lfs.attributes(dir, "mode") == "directory" then
                local t = {
                    dir = dir,
                    orig = dir .. "/book.orig",
                    s2t = dir .. "/book.s2t",
                    s2t_stamp = dir .. "/book.s2t.stamp",
                    t2s = dir .. "/book.t2s",
                    t2s_stamp = dir .. "/book.t2s.stamp",
                    ctmode = dir .. "/state",
                }
                -- 舊版放在 EPUB 旁邊的 sidecar：搬到工作目錄（先搬原文，避免失去備份）
                local legacy = {
                    { path .. ".orig", t.orig },
                    { path .. ".s2t", t.s2t },
                    { path .. ".s2t.stamp", t.s2t_stamp },
                    { path .. ".t2s", t.t2s },
                    { path .. ".t2s.stamp", t.t2s_stamp },
                    { path .. ".ctmode", t.ctmode },
                }
                for _i, pair in ipairs(legacy) do
                    if lfs.attributes(pair[1], "mode") == "file" then
                        if lfs.attributes(pair[2], "mode") ~= "file" then
                            copyFile(pair[1], pair[2])
                        end
                        os.remove(pair[1])
                    end
                end
                return t
            end
        end
    end
    return {
        dir = (path:match("^(.*)/[^/]+$") or "."),
        orig = path .. ".orig",
        s2t = path .. ".s2t",
        s2t_stamp = path .. ".s2t.stamp",
        t2s = path .. ".t2s",
        t2s_stamp = path .. ".t2s.stamp",
        ctmode = path .. ".ctmode",
    }
end

-- 數 EPUB 內有多少個 xhtml 檔（只掃目錄，唔解壓），用來做進度分母
function Qimao:epubTextCount(path)
    local A = getArchiver()
    if not A then return 0 end
    local rd = A.Reader:new{}
    if not rd:open(path) then return 0 end
    local n = 0
    while true do
        local entry = rd:next()
        if not entry then break end
        if entry.mode == "file" and entry.path:lower():match("%.x?html$") then
            n = n + 1
        end
    end
    rd:close()
    return n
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
                    data = cleanMarkup(data)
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
                out:write(cleanMarkup(html))
                out:close()
                os.remove(path)
                os.rename(path .. ".tmp", path)
                n = n + 1
            end
        end
    end
    return n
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
        pcall(self.reloadCurrent, self)
        UIManager:show(Notification:new{
            text = n and T(_("已重新排版 %1 個檔案。"), tostring(n))
                or T(_("排版失敗：%1"), tostring(err or "?")),
            timeout = 4,
        })
    end
    if okJ and type(Job) == "table" then
        Job.run(function() return { n = run() } end, {
            name = "s2t.clean",
            kind = "heavy",
            on_done = function(res) done(res and res.n or 0) end,
            on_failed = function(err) done(nil, err) end,
        })
    else
        local n = run()
        done(n)
    end
end

function Qimao:convertEpubBlocking(path, cfg, progress)
    local A = getArchiver()
    if not A then return nil, "" end
    local attr = lfs.attributes(path, "size")
    if attr and attr > 120 * 1024 * 1024 then return nil, "" end

    local target = self:targetLang(cfg)
    local P = self:epubPaths(path)
    local orig = P.orig
    if lfs.attributes(orig, "mode") ~= "file" and not copyFile(path, orig) then
        return nil, ""
    end

    -- 目標語言等於原書語言：直接用 .orig 還原，不必（也不必用 Edge 譯回去）
    local orig_lang = self:epubLanguage(orig)
    if orig_lang and target ~= "" and Trans.sameLanguage(target, orig_lang) then
        logger.info("s2t: target equals original language, restoring", orig_lang)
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
        logger.info("s2t: content is not chinese, restore original before script conversion", orig_lang)
        copyFile(orig, path)
    end

    -- 目標語言：以書本標明的語言優先，未標明時才抽樣
    local online = false
    if target ~= "" then
        -- 用現在的內文判斷（metadata 不會更新，轉過語言後會過期）
        online = self:isOnlineTarget(target, self:epubChineseContent(path), cfg)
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
            logger.info("s2t: content already target script", tostring(target))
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
    logger.info("s2t: convert epub start", tostring(mode), tostring(stamp), "bidir=" .. tostring(bidir),
        "target=" .. tostring(target), "online=" .. tostring(online))
    if cache then
        if lfs.attributes(cache, "mode") == "file" then
            local okn, val = pcall(function()
                local f = io.open(cache_stamp, "r")
                if not f then return nil end
                local v = f:read("*a"); f:close()
                return tonumber(v)
            end)
            logger.info("s2t: cache check", tostring(mode), tostring(stamp), tostring(val))
            if okn and val == stamp and copyFile(cache, path) then
                logger.info("s2t: cache hit", tostring(mode))
                writeNum(P.ctmode, stamp)
                return 0, ""
            end
        end
    end

    local rd = A.Reader:new{}
    if not rd:open(orig) then return nil, "" end
    local total_text = self:epubTextCount(orig)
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
                            if clean == 1 then data = cleanMarkup(data) end
                            local out, _n, failed = self:translateHtmlSync(
                                data, target, self:trCacheFile(P.dir, target))
                            if not out then
                                rd:close(); wr:close(); os.remove(tmp)
                                return nil, "translate failed"
                            end
                            if failed and failed > 0 then
                                failed_total = (failed_total or 0) + failed
                            end
                            data = out
                        end
                    else
                        if clean == 1 then data = cleanMarkup(data) end
                        if mode == 1 then data = convertMarkup(data, "s2t")
                        elseif mode == 2 then data = convertMarkup(data, "t2s") end
                        if quotes == 1 then data = convertQuotesMarkup(data, mode == 2 and 2 or 1) end
                        if halfwidth == 1 then data = convertHalfwidthMarkup(data) end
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
        logger.info("s2t: other language copies removed", target)
    end
    if failed_total > 0 then
        logger.warn("s2t: book translated with gaps", tostring(failed_total))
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
                if clean == 1 then html = cleanMarkup(html) end
                if mode == 1 then html = convertMarkup(html, "s2t")
                elseif mode == 2 then html = convertMarkup(html, "t2s") end
                if quotes == 1 then html = convertQuotesMarkup(html, mode == 2 and 2 or 1) end
                if halfwidth == 1 then html = convertHalfwidthMarkup(html) end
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
                        if clean == 1 then data = cleanMarkup(data) end
                        if mode == 1 then data = convertMarkup(data, "s2t")
                        elseif mode == 2 then data = convertMarkup(data, "t2s") end
                        if quotes == 1 then data = convertQuotesMarkup(data, mode == 2 and 2 or 1) end
                        if halfwidth == 1 then data = convertHalfwidthMarkup(data) end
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

function Qimao:runMoonJob(kind, path, cfg, quiet)
    local busy_key = pathKey(path)
    if BUSY[busy_key] then
        -- 標記可能因任務被取消／worker 死亡而殘留，先向任務表查證
        local still = false
        local okT, Tasks = pcall(require, "workers.tasks")
        if okT and type(Tasks) == "table" and Tasks.get then
            local okG, task = pcall(Tasks.get, BUSY[busy_key])
            still = okG and task ~= nil and task.state ~= "finished"
        else
            still = (os.time() - (BUSY_SINCE[busy_key] or 0)) < 600
        end
        if still then
            UIManager:show(Notification:new{
                text = _("這本書已在翻譯中，請稍候。"),
                timeout = 3,
            })
            return
        end
        dbg("busy marker was stale, cleared")
        BUSY[busy_key] = nil
    end
    local online = self:needsOnline(kind, path, cfg)
    if kind == "epub" then
        local cur = readNum(self:epubPaths(path).ctmode)
        local want = self:stampOf(cfg)
        logger.info("s2t: manual convert", path, "ctmode=" .. tostring(cur), "stamp=" .. tostring(want))
        if cur == want then
            UIManager:show(Notification:new{
                text = _("這本書已用相同設定轉換過，毋須重做。若要重譯，請先清除快取。"),
                timeout = 4,
            })
            return
        end
    end
    local okW, Dialog = pcall(require, "workers.ui.task_dialog")
    local okJ, Job = pcall(require, "workers.job")
    if not (okW and okJ) then
        local n
        if kind == "epub" then n = self:convertEpubBlocking(path, cfg)
        else n = self:convertDirBlocking(path, cfg) end
        if n then self:reloadCurrent() end
        UIManager:show(InfoMessage:new{
            text = n and T(_("已轉換 %1。"), n) or _("轉換失敗"),
            timeout = 4,
        })
        return
    end

    local plugin = self
    local last_notice = 0
    local function notify_progress(count, total)
        if not quiet then return end
        local now = os.time()
        if now - last_notice < 3 then return end
        last_notice = now
        local text
        if total and total > 0 then
            text = T(_("翻譯中 %1/%2"), tostring(count or 0), tostring(total))
        else
            text = T(_("翻譯中 %1"), tostring(count or 0))
        end
        UIManager:show(Notification:new{ text = text, timeout = 2 })
    end

    dbg("runMoonJob kind=%s quiet=%s online=%s", tostring(kind), tostring(quiet), tostring(online))
    local target = self:targetLang(cfg)
    local lang_name = LANG_NAME[target] or target
    local heading_title = (target ~= "" and lang_name ~= "")
        and T(_("%1 → %2"), self:bookTitle(), lang_name)
        or self:bookTitle()
    local spec = {
        key = "s2t\0" .. kind .. "\0" .. path .. "\0" .. tostring(os.time()),
        kind = "convert",
        label = _("翻譯"),
        title = heading_title,
        text = online
            and _("使用 Edge 線上翻譯（需聯網），可轉到背景繼續閱讀")
            or _("離線簡繁轉換，可轉到背景繼續閱讀"),
        restartable = false,
        cancellable = true,
        run = function(report, finish)
            report(_("正在轉換…"), 0, 0)
            local job = Job.run(function(progress)
                local function cb(cur, total)
                    pcall(progress, { count = cur, total = total or 0 })
                end
                if kind == "epub" then
                    local n, title = plugin:convertEpubBlocking(path, cfg, cb)
                    return { n = n or 0, title = title or "" }
                end
                return { n = plugin:convertDirBlocking(path, cfg, cb) or 0, title = "" }
            end, {
                name = "s2t.convert",
                kind = "heavy",
                on_progress = function(v)
                    if type(v) == "table" then
                        report(nil, v.count, v.total)
                        notify_progress(v.count, v.total)
                    end
                end,
                on_done = function(res)
                    logger.info("s2t: job done n=", tostring(res and res.n))
                    finish({ ok = true, n = res and res.n or 0, title = res and res.title or "" })
                end,
                on_failed = function(err)
                    logger.warn("s2t: job failed:", tostring(err))
                    dbg("job failed: %s", tostring(err))
                    finish({ ok = false, err = err })
                end,
            })
            return { cancel = function() job:cancel() end }
        end,
        on_done = function(result)
            BUSY[busy_key] = nil
            if result and result.ok then
                plugin:reloadCurrent()
                if (result.n or 0) == 0 then
                    UIManager:show(Notification:new{
                        text = _("已套用快取版本，已重新載入。"),
                        timeout = 3,
                    })
                else
                    UIManager:show(Notification:new{
                        text = T(_("已轉換 %1，已重新載入。"), result.n),
                        timeout = 3,
                    })
                end
            else
                UIManager:show(Notification:new{
                    text = T(_("轉換失敗：%1"), tostring(result and result.err or "?")),
                    timeout = 4,
                })
            end
        end,
    }
    if quiet then
        -- 只登記到背景工作清單，唔彈對話框
        local okT, Tasks = pcall(require, "workers.tasks")
        if okT and type(Tasks) == "table" and Tasks.enqueue then
            local task, why = Tasks.enqueue(spec)
            if task then
                BUSY[busy_key] = spec.key
                BUSY_SINCE[busy_key] = os.time()
            end
            if not task then
                logger.warn("s2t: enqueue failed", tostring(why))
                UIManager:show(Notification:new{
                    text = T(_("無法加入背景工作：%1"), tostring(why)),
                    timeout = 4,
                })
            end
            return
        end
    end

    local okE, Tasks = pcall(require, "workers.tasks")
    local okStart, errStart, task, why
    if okE and type(Tasks) == "table" and Tasks.enqueue then
        task, why = Tasks.enqueue(spec)
        dbg("enqueue result=%s", tostring(task and "ok" or tostring(why)))
        if task then
            BUSY[busy_key] = spec.key
            BUSY_SINCE[busy_key] = os.time()
            okStart, errStart = pcall(Dialog.follow, task)
            -- 任務可能在對話框顯示前就結束（例如立即失敗），補一個結果提示
            if task.done then
                dbg("task finished before dialog: ok=%s err=%s", tostring(task.ok), tostring(task.err))
                UIManager:show(Notification:new{
                    text = task.ok and _("翻譯已完成。")
                        or T(_("翻譯失敗：%1"), tostring(task.err or "?")),
                    timeout = 6,
                })
            end
        else
            okStart = false
            errStart = why
            BUSY[busy_key] = nil
            UIManager:show(Notification:new{
                text = T(_("無法開始翻譯：%1"), tostring(why)),
                timeout = 5,
            })
        end
    else
        BUSY[busy_key] = spec.key
        BUSY_SINCE[busy_key] = os.time()
        okStart, errStart = pcall(Dialog.start, spec)
    end
    if not okStart then
        dbg("dialog failed: %s", tostring(errStart))
        logger.warn("s2t: task dialog start failed:", tostring(errStart))
        UIManager:show(InfoMessage:new{
            text = T(_("無法啟動轉換：%1"), tostring(errStart)),
            timeout = 4,
        })
    end
end

-- ── 選單 ────────────────────────────────────────────────
-- ── 清除 ────────────────────────────────────────────────

-- 列出本書現存的語言快取（EPUB 看 book.tr-*，章節看 tr-*.jsonl）
-- 這本書是否還有原文備份
function Qimao:hasOrigBackup()
    local epub = self:currentEpub()
    if epub then
        return lfs.attributes(self:epubPaths(epub).orig, "mode") == "file"
    end
    local dir = self:currentDir()
    if not dir then return false end
    local ok, iter, name = pcall(lfs.dir, dir)
    if not ok then return false end
    for entry in iter, name do
        if entry:match("^%d+%.html%.orig$") then return true end
    end
    return false
end

function Qimao:listCaches()
    local found, seen = {}, {}
    local function add(lang)
        if lang and lang ~= "" and not seen[lang] then
            seen[lang] = true
            found[#found + 1] = lang
        end
    end
    local epub = self:currentEpub()
    if epub then
        local P = self:epubPaths(epub)
        if lfs.attributes(P.s2t, "mode") == "file" then add("zh-Hant") end
        if lfs.attributes(P.t2s, "mode") == "file" then add("zh-Hans") end
        local ok, iter, name = pcall(lfs.dir, P.dir)
        if ok then
            for f in iter, name do
                add(f:match("^book%.tr%-(.+)%.stamp$"))
            end
        end
        table.sort(found)
        return found
    end
    local dir = self:currentDir()
    if not dir then return found end
    local ok, iter, name = pcall(lfs.dir, dir)
    if ok then
        for f in iter, name do
            add(f:match("^tr%-(.+)%.jsonl$"))
        end
    end
    table.sort(found)
    return found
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
    local function setToggle(key, on_text, off_text)
        local c = self:readCfg()
        c[key] = tonumber(c[key]) == 1 and 0 or 1
        self:writeCfg(c)
        UIManager:show(InfoMessage:new{
            text = c[key] == 1 and on_text or off_text,
            timeout = 3,
        })
    end

    local function isOn(key)
        return tonumber(self:readCfg()[key]) == 1
    end

    local convert_item = {
        text = _("翻譯本書（立即）"),
        callback = function()
            local ok, err = pcall(function()
                local cfg = self:readCfg()
                local epub = self:currentEpub()
                local dir = (not epub) and self:currentDir() or nil
                if not epub and not dir then
                    UIManager:show(InfoMessage:new{ text = _("找不到可以轉換的內容，請先開啟本書。"), timeout = 3 })
                    return
                end
                self:startJob(epub and "epub" or "dir", epub or dir, cfg)
            end)
            if not ok then
                logger.warn("s2t: convert menu failed:", tostring(err))
                UIManager:show(InfoMessage:new{
                    text = T(_("轉換出錯：%1"), tostring(err)),
                    timeout = 6,
                })
            end
        end,
    }

    local restore_item = {
        text = _("還原本書原文"),
        callback = function()
            local epub = self:currentEpub()
            if epub then
                local n = self:restoreEpubFile(epub)
                if n > 0 then self:reloadCurrent() end
                UIManager:show(InfoMessage:new{ text = T(_("已還原 %1 個檔案，已重新載入。"), n), timeout = 3 })
                return
            end
            local dir = self:currentDir()
            if not dir then
                UIManager:show(InfoMessage:new{ text = _("找不到章節快取。"), timeout = 3 })
                return
            end
            local n = self:restoreDir(dir)
            if n > 0 then self:reloadCurrent() end
            UIManager:show(InfoMessage:new{ text = T(_("已還原 %1 章，已重新載入。"), n), timeout = 3 })
        end,
    }

    local remove_item = {
        text = _("還原原文"),
        callback = function()
            local epub = self:currentEpub()
            if epub then
                local had_orig = lfs.attributes(self:epubPaths(epub).orig, "mode") == "file"
                if had_orig then self:restoreEpubFile(epub) end
                os.remove(self:epubPaths(epub).ctmode)
                self:reloadCurrent()
                UIManager:show(InfoMessage:new{
                    text = had_orig and _("已還原原檔並清除轉換紀錄。")
                        or _("已清除轉換紀錄（沒有備份，內容仍是轉換後的版本）。"),
                    timeout = 4,
                })
                return
            end
            local dir = self:currentDir()
            if not dir then
                UIManager:show(InfoMessage:new{ text = _("找不到章節快取。"), timeout = 3 })
                return
            end
            local n = self:restoreDir(dir)
            self:purgeConvFiles(dir)
            os.remove(dir .. "/" .. MODEFILE)
            self:reloadCurrent()
            UIManager:show(InfoMessage:new{ text = T(_("已還原 %1 章並清除備份。"), n), timeout = 4 })
        end,
    }


    -- 標點設定只適用於中文目標，其他語言不顯示

    -- callback 收到的 inst 不是 TouchMenu（沒有 item_table / closeMenu），
    -- 所以一律透過 ReaderMenu 自己來：關閉 → 找回「翻譯」所在分頁 → 重開 → 展開。
    local function build_settings()
        local items = {
            {
                text = _("自動翻譯"),
                checked_func = function() return isOn("auto") end,
                callback = function()
                    setToggle("auto", _("已開啟自動翻譯。"), _("已關閉自動翻譯。"))
                end,
            },
            {
                text_func = function()
                    local cur = self:targetLang()
                    return cur == "" and _("目標語言：原文")
                        or T(_("目標語言：%1"), LANG_NAME[cur] or cur)
                end,
                sub_item_table_func = function()
                    local langs = {
                        {
                            text = _("原文（不轉換）"), radio = true,
                            checked_func = function() return self:targetLang() == "" end,
                            callback = function() self:setLang("") end,
                        },
                    }
                    for _i, item in ipairs(LANGS) do
                        langs[#langs + 1] = {
                            text = item.name, radio = true,
                            checked_func = function() return self:targetLang() == item.code end,
                            callback = function() self:setLang(item.code) end,
                        }
                    end
                    return langs
                end,
            },
            {
                text = _("強制用 Edge 翻譯（忽略書本標明的語言）"),
                checked_func = function() return isOn("force_online") end,
                callback = function()
                    setToggle("force_online",
                        _("已強制用 Edge 翻譯。"),
                        _("已改回依書本語言判斷。"))
                end,
            },
        }
        if Trans.targetScript(self:targetLang()) then
            items[#items + 1] = {
                text = _("標點設定"),
                sub_item_table = {
                    {
                        text = _("轉換標點（引號、省略號、破折號）"),
                        checked_func = function() return isOn("quotes") end,
                        callback = function()
                            setToggle("quotes", _("已開啟標點轉換。"), _("已關閉標點轉換。"))
                        end,
                    },
                    {
                        text = _("半形標點轉全形（中文旁邊）"),
                        checked_func = function() return isOn("halfwidth") end,
                        callback = function()
                            setToggle("halfwidth", _("已開啟半形轉全形。"), _("已關閉半形轉全形。"))
                        end,
                    },
                },
            }
        end
        return items
    end

    local base_items = {
        convert_item,
        restore_item,
        {
            text = _("翻譯設定"),
            sub_item_table_func = build_settings,
        },
        {
            text = _("重新排版本書（立即）"),
            callback = function() self:cleanBookNow() end,
        },
        {
            text = _("排版設定"),
            sub_item_table = {
                {
                    text = _("翻譯時一併重新排版（清理源頭樣式）"),
                    checked_func = function() return isOn("clean") end,
                    callback = function()
                        setToggle("clean", _("翻譯時會一併重新排版。"), _("翻譯時保留原書樣式。"))
                    end,
                },
            },
        },
{
            text = _("快取與備份"),
            sub_item_table = {
                {
                    text = _("保留"),
                    sub_item_table = {
                        {
                            text = _("保留：原文備份"),
                            checked_func = function() return isOn("keep_orig") end,
                            callback = function()
                                setToggle("keep_orig", _("已保留 .orig 備份。"), _("日後不再保留備份。"))
                            end,
                        },
                        {
                            text = _("保留：其他語言快取"),
                            checked_func = function() return isOn("bidir") end,
                            callback = function()
                                setToggle("bidir",
                                    _("已保留語言快取（每種語言多佔一份空間）。"),
                                    _("已關閉語言快取（切換目標語言需重新翻譯）。"))
                            end,
                        },
                    },
                },
                {
                    text = _("清除"),
                    sub_item_table_func = function()
                        local items = {}
                        if self:hasOrigBackup() then
                            items[#items + 1] = {
                                text = _("清除：原文備份"),
                                callback = function() self:clearOrig() end,
                            }
                        end
                        for _i, lang in ipairs(self:listCaches()) do
                            items[#items + 1] = {
                                text = T(_("清除：%1 快取"), LANG_NAME[lang] or lang),
                                callback = function() self:clearLang(lang) end,
                            }
                        end
                        if #items == 0 then
                            items[1] = {
                                text = _("沒有可清除的項目"),
                                enabled_func = function() return false end,
                                callback = function() end,
                            }
                        end
                        return items
                    end,
                },
            },
        },
{
            text = _("說明"),
            callback = function()
                UIManager:show(InfoMessage:new{
                    text = _("目標語言只改內容，書名與檔名永不轉換。中文書選繁／簡會用內建詞表離線轉換；其他語言用 Edge 線上翻譯，需要聯網。若書本標明的語言有誤，可開啟「強制用 Edge 翻譯」，然後按「翻譯本書（立即）」。需要 Edge 翻譯時一定會開啟進度視窗，可按「後台運行」繼續閱讀，或按「取消」中止。「重新排版本書」只清理樣式，不會翻譯。網絡書逐章處理，本地 EPUB 逐檔重寫；原文可保存為 .orig 以便還原。"),
                    timeout = 8,
                })
            end,
        },
    }


    menu_items.s2t = {
        text = _("翻譯"),
        sub_item_table = base_items,
    }
end

-- 把「翻譯」放進月讀的閱讀快捷面板（沿用月讀內建的 translate 圖示）
function Qimao:hookPanel()
    local ok, Panel = pcall(require, "features.ime.panel")
    if not ok or type(Panel) ~= "table" or type(Panel.actions) ~= "function" then return false end
    if Panel._s2t_hooked then return true end
    local orig = Panel.actions
    local plugin = self
    Panel.actions = function()
        local list = orig()
        list[#list + 1] = {
            id = "s2t_switch",
            title = _("翻譯"),
            icon = "translate",
            scope = "reader",
            active = function() return plugin:targetLang() ~= "" end,
            run = function(ctx)
                -- 快捷面板只做三態循環：原文 → 繁體中文 → 简体中文 → 原文
                local cur = plugin:targetLang()
                local next_lang
                if cur == "" then next_lang = "zh-Hant"
                elseif cur == "zh-Hant" then next_lang = "zh-Hans"
                elseif cur == "zh-Hans" then next_lang = ""
                else next_lang = "zh-Hant" end
                plugin:setLang(next_lang)
                local c = plugin:readCfg()
                local epub = plugin:currentEpub()
                local dir = (not epub) and plugin:currentDir() or nil
                local name = (next_lang == "" and _("原文")) or LANG_NAME[next_lang] or next_lang
                if next_lang ~= "" and (epub or dir) then
                    plugin:startJob(epub and "epub" or "dir", epub or dir, c)
                else
                    UIManager:show(InfoMessage:new{
                        text = T(_("目標語言：%1"), name),
                        timeout = 3,
                    })
                end
            end,
        }
        return list
    end
    Panel._s2t_hooked = true
    return true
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
function Qimao:appliedLangFile(kind, path)
    if kind == "epub" then
        return self:epubPaths(path).dir .. "/applied_lang"
    end
    return path .. "/applied_lang"
end

function Qimao:appliedLang(kind, path)
    local f = io.open(self:appliedLangFile(kind, path), "r")
    if not f then return "" end
    local value = (f:read("*a") or ""):gsub("%s+$", "")
    f:close()
    return value
end

function Qimao:setAppliedLang(kind, path, lang)
    local file = self:appliedLangFile(kind, path)
    if lang == nil or lang == "" then
        os.remove(file)
        return
    end
    local f = io.open(file, "w")
    if f then f:write(lang, "\n"); f:close() end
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
        logger.info("s2t: applied language", applied, "target", target, same and "same" or "differs")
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
            logger.info("s2t: content already target script", tostring(target))
        end
        return same
    end

    local src = (kind == "epub") and self:bookLanguage(path) or self:sessionBookLanguage()
    local same = Trans.sameLanguage(target, src)
    if same then
        logger.info("s2t: language already matches target", tostring(target), tostring(src))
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

-- 使用 Edge 前詢問一次：說明需要聯網及所需時間，可選擇背景進行

-- 手動轉換：需要 Edge 就先問
function Qimao:startJob(kind, path, cfg)
    if self:alreadyTargetLang(kind, path, cfg) then
        UIManager:show(Notification:new{
            text = _("本書語言已與目標語言相同，毋須翻譯。"),
            timeout = 4,
        })
        return
    end
    -- 需要 Edge 時一律開進度視窗，可按「後台運行」或「取消」
    self:withNetwork(function() self:runMoonJob(kind, path, cfg, false) end)
end

-- 章節書是否仍有工作：設定變了，或有新章節（idx 大於已處理的最大值）
function Qimao:dirNeedsWork(dir, cfg)
    local stamp = self:stampOf(cfg)
    local cur_stamp, cur_max = readMarker(dir .. "/" .. MODEFILE)
    if cur_stamp ~= stamp then return true end
    local maxidx = 0
    local ok, iter, name = pcall(lfs.dir, dir)
    if ok then
        for entry in iter, name do
            local i = tonumber(entry:match("^(%d+)%.html$"))
            if i and i > maxidx then maxidx = i end
        end
    end
    local work = maxidx > (cur_max or 0)
    if not work then
        logger.info("s2t: no new chapters, skip", dir)
    end
    return work
end

function Qimao:autoConvertDir(dir, cfg)
    if type(dir) ~= "string" then return 0 end
    local target = self:targetLang(cfg)
    if target == "" then return 0 end
    if not self:dirNeedsWork(dir, cfg) then return 0 end
    local online = self:isOnlineTarget(target, self:htmlIsChinese(self:chapterSample(dir) or ""), cfg)
    if not online then
        local mode = (target == "zh-Hant") and 1 or 2
        local sample = self:chapterSample(dir)
        if sample and self:textMatchesTarget(sample, mode) then
            local stamp = self:stampOf(cfg)
            local maxidx = 0
            local okL, iterL, nameL = pcall(lfs.dir, dir)
            if okL then
                for f in iterL, nameL do
                    local i = tonumber(f:match("^(%d+)%.html$"))
                    if i and i > maxidx then maxidx = i end
                end
            end
            writeMarker(dir .. "/" .. MODEFILE, stamp, maxidx)
            logger.info("s2t: already target script, skip", dir)
            return 0
        end
    end
    -- 不論離線或 Edge，一律經背景工作執行，並顯示進度視窗
    local key = pathKey(dir)
    if STARTING[key] then return 0 end
    STARTING[key] = true
    UIManager:scheduleIn(2, function()
        STARTING[key] = nil
        local plugin = CURRENT
        if plugin then plugin:startJob("dir", key, cfg) end
    end)
    return 0
end

-- 背景監看：不論章節書或本地 EPUB，只要開啟的書不是目標語言就自動轉換
function Qimao:startAutoWatch()
    if WATCHER_STARTED then return end
    WATCHER_STARTED = true
    local function tick()
        pcall(function()
            local plugin = CURRENT
            if not plugin or not plugin.ui then return end
            local cfg = plugin:readCfg()
            if tonumber(cfg.auto) ~= 1 then return end
            local reader = require("apps/reader/readerui").instance
            local f = reader and reader.document and reader.document.file
            if type(f) ~= "string" then return end
            local key = pathKey(f)
            if BUSY[key] then
                local epub_key = pathKey(f)
                if readNum(plugin:epubPaths(f).ctmode) == plugin:stampOf(cfg) then
                    BUSY[epub_key] = nil
                else
                    return
                end
            end

            if SKIP_AUTO[pathKey(f)] then
                dbg("watcher skipped: language just changed, reopen the book")
                return
            end
            local epub_path = f
            if not epub_path:lower():match("%.epub$") then
                local okS, Session = pcall(require, "reader.session")
                local sess = okS and Session.current()
                local bp = sess and sess.identity and sess.identity.book and sess.identity.book.path
                if type(bp) == "string" then epub_path = bp end
            end
            if epub_path:lower():match("%.epub$") and not epub_path:find("/.moon/", 1, true) then
                plugin:autoPrepareEpub(epub_path, cfg)
                return
            end

            local cdir, cidx = plugin:currentChapterDir()
            if cdir then
                local target = cidx and (cdir .. "/" .. cidx .. ".html") or nil
                local before = target and lfs.attributes(target, "modification") or nil
                local n = plugin:autoConvertDir(cdir, cfg)
                local after = target and lfs.attributes(target, "modification") or nil
                if n and n > 0 and before ~= after then
                    plugin:reloadCurrent()
                end
            elseif f:find("/.moon/cache/", 1, true) and f:match("%d+%.html$") then
                plugin:autoPrepare(f)
            end
        end)
        UIManager:scheduleIn(3, tick)
    end
    UIManager:scheduleIn(3, tick)
end

function Qimao:onReaderReady()
    pcall(self.startAutoWatch, self)
end

function Qimao:init()
    CURRENT = self
    dbg("init (plugin loaded)")
    self.ui.menu:registerToMainMenu(self)
    local okp, hooked = pcall(self.hookPanel, self)
    if not okp or not hooked then
        logger.warn("s2t: panel hook skipped", hooked)
    end
    pcall(self.startAutoWatch, self)
    local ok, installed = pcall(self.installHooks, self)
    if not ok or not installed then
        logger.warn("s2t: hooks not installed", installed)
    else
        logger.info("s2t: hooks installed")
    end
end

return Qimao

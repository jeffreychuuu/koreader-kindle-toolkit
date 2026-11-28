--[[--
Cache paths and bookmarks for the translate plugin.

All functions take an explicit work directory, so they never need to know
whether the caller is handling an EPUB or a chapter book. That keeps the
layout rules in one place and makes them testable with plain LuaJIT.
]]--

local okLfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not okLfs or type(lfs) ~= "table" then
    -- 桌面環境沒有 libkoreader-lfs：讓 dir 直接失敗，交由 listDir 的 fallback 處理
    lfs = {
        attributes = function() return nil end,
        dir = function() error("libkoreader-lfs unavailable") end,
    }
end

local Cache = {}

-- 目錄列表：裝置上用 libkoreader-lfs；桌面測試時退回 ls
local function listDir(path)
    if lfs and lfs.dir then
        local ok, iter, name = pcall(lfs.dir, path)
        if ok then
            local out = {}
            for entry in iter, name do out[#out + 1] = entry end
            return out
        end
    end
    local handle = io.popen("ls -1 " .. tostring(path) .. " 2>/dev/null")
    if not handle then return {} end
    local out = {}
    for line in handle:lines() do out[#out + 1] = line end
    handle:close()
    return out
end

-- 逐段翻譯記憶：<dir>/book.tr-<lang>.jsonl
function Cache.trCacheFile(dir, target)
    return dir .. "/book.tr-" .. target .. ".jsonl"
end

-- 組裝成品：<dir>/book.tr-<lang> + .stamp
function Cache.trPaths(dir, target)
    local book = dir .. "/book.tr-" .. target
    return book, book .. ".stamp"
end

-- 上次成功套用的目標語言
function Cache.appliedLangFile(dir)
    return dir .. "/applied_lang"
end

function Cache.appliedLang(dir)
    local f = io.open(Cache.appliedLangFile(dir), "r")
    if not f then return "" end
    local value = (f:read("*a") or ""):gsub("%s+$", "")
    f:close()
    return value
end

function Cache.setAppliedLang(dir, lang)
    local file = Cache.appliedLangFile(dir)
    if lang == nil or lang == "" then
        os.remove(file)
        return
    end
    local f = io.open(file, "w")
    if f then f:write(lang, "\n"); f:close() end
end

-- 目錄內現存的語言成品（lang 清單，已排序）。
-- epub 與章節書用不同檔名，交給 kind 決定。
function Cache.listLanguages(dir, kind)
    local found, seen = {}, {}
    local function add(lang)
        if lang and lang ~= "" and not seen[lang] then
            seen[lang] = true
            found[#found + 1] = lang
        end
    end
    for _i, entry in ipairs(listDir(dir)) do
        if kind == "epub" then
            add(entry:match("^book%.tr%-(.+)%.stamp$"))
        else
            add(entry:match("^tr%-(.+)%.jsonl$"))
        end
    end
    table.sort(found)
    return found
end

return Cache

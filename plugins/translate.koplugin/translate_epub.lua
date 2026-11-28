--[[--
EPUB inspection helpers for the translate plugin.

Pure readers: open the archive, read the OPF, count or sample the content.
Nothing here rewrites a book, so they are safe to call from any path.

Functions that need plugin state (language caches, work directory) take the
plugin instance as `ctx`.
]]--

local Fs = require("translate_fsutil")
local Html = require("translate_html")

local E = {}

function E.archiver()
    local ok, mod = pcall(require, "ffi/archiver")
    if ok and mod then return mod end
    return nil
end

function E.isEpub(path)
    return type(path) == "string" and path:lower():match("%.epub$") ~= nil
end

local function stripTags(html)
    return (html:gsub("<[^>]->", " "):gsub("%s+", " "))
end

-- 本地書的備份與快取放在月讀的工作目錄，刪書時由月讀一併清走
function E.paths(ctx, path)
    local okP, Paths = pcall(require, "utils.paths")
    if okP and type(Paths) == "table" and Paths.bookWorkDir then
        local okD, dir = pcall(Paths.bookWorkDir, path, "local")
        if okD and type(dir) == "string" then
            pcall(Paths.ensureDir, dir)
            if Fs.attributes(dir, "mode") == "directory" then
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
                    if Fs.attributes(pair[1], "mode") == "file" then
                        if Fs.attributes(pair[2], "mode") ~= "file" then
                            Fs.copy(pair[1], pair[2])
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

-- 書本標明的語言（dc:language），以路徑快取
function E.language(ctx, path)
    ctx._langcache = ctx._langcache or {}
    local cached = ctx._langcache[path]
    if cached ~= nil then return cached or nil end
    local A = E.archiver()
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
    ctx._langcache[path] = lang or false
    return lang
end

-- 已開啟的書可直接問 KOReader
function E.bookLanguage(ctx, path)
    local d = ctx.ui and ctx.ui.document
    local props = ctx.ui and ctx.ui.doc_props
    if d and props and (d.file == path) and type(props.language) == "string" and props.language ~= "" then
        return props.language
    end
    return E.language(ctx, path)
end

-- 抽取開頭幾章的純文字，用來判斷語言／字形
function E.sample(path)
    local A = E.archiver()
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

-- 目前內文是否中文；以 mtime 快取避免重複掃 zip
function E.chineseContent(ctx, path)
    ctx._zh_cache = ctx._zh_cache or {}
    local mtime = Fs.attributes(path, "modification") or 0
    local key = tostring(path) .. "|" .. tostring(mtime)
    if ctx._zh_cache[key] ~= nil then return ctx._zh_cache[key] end
    local value = Html.isChinese(E.sample(path) or "")
    ctx._zh_cache[key] = value
    return value
end

function E.isChineseBySample(ctx, path)
    local A = E.archiver()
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
    return Html.isChinese(sample)
end

-- 內文檔數（只掃目錄，不解壓），用作進度分母
function E.textCount(path)
    local A = E.archiver()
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

return E

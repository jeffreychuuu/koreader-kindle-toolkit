--[[--
Chapter-directory helpers for the translate plugin.

Web novels live as a directory of `<idx>.html` files, optionally with a
`<idx>.html.orig` backup next to each. These helpers read and restore that
layout; the conversion loop itself stays in main.lua because it orchestrates
translation, caches and progress.
]]--

local Fs = require("translate_fsutil")

local Chapter = {}
local MODEFILE = ".applied_mode"

function Chapter.isChapterDir(dir)
    if type(dir) ~= "string" then return false end
    for _i, name in ipairs(Fs.listDir(dir)) do
        if name:match("^%d+%.html$") then return true end
    end
    return false
end

-- 目前開著的章節目錄；找不到就取最近修改的一個
function Chapter.currentDir(ctx, cache_root)
    local file = ctx.ui and ctx.ui.document and ctx.ui.document.file
    if type(file) == "string" then
        local dir = file:match("^(.*)/[^/]+$")
        if dir and dir:find("/.moon/cache/", 1, true) and Chapter.isChapterDir(dir) then
            return dir
        end
    end
    local newest, newest_m = nil, 0
    for _i, src in ipairs(Fs.listDir(cache_root)) do
        if src ~= "." and src ~= ".." then
            local bookdir = cache_root .. "/" .. src .. "/book"
            for _j, slug in ipairs(Fs.listDir(bookdir)) do
                if slug ~= "." and slug ~= ".." then
                    local d = bookdir .. "/" .. slug
                    for _k, name in ipairs(Fs.listDir(d)) do
                        if name:match("^%d+%.html$") then
                            local attr = Fs.attributes(d .. "/" .. name)
                            if attr and (attr.modification or 0) > newest_m then
                                newest, newest_m = d, attr.modification or 0
                            end
                        end
                    end
                end
            end
        end
    end
    return newest
end

-- 第一章的純文字，用來判斷字形
function Chapter.sample(dir)
    for _i, name in ipairs(Fs.listDir(dir)) do
        if name:match("^%d+%.html$") then
            local fd = io.open(dir .. "/" .. name, "rb")
            if fd then
                local data = fd:read(16384) or ""
                fd:close()
                return (data:gsub("<[^>]->", " "):gsub("%s+", " "))
            end
        end
    end
    return nil
end

-- 是否仍有工作：設定變了，或有新章節
function Chapter.needsWork(ctx, dir, cfg)
    local stamp = ctx:stampOf(cfg)
    local marker = dir .. "/" .. MODEFILE
    local cur_stamp, cur_max = Fs.readMarker(marker)
    if cur_stamp ~= stamp then return true end

    local marker_mtime = Fs.attributes(marker, "modification") or 0
    local maxidx = 0
    for _i, entry in ipairs(Fs.listDir(dir)) do
        local i = tonumber(entry:match("^(%d+)%.html$"))
        if i then
            if i > maxidx then maxidx = i end
            -- 月讀下載／更新章節時會改寫同一個檔案，mtime 會比標記新
            local attr = Fs.attributes(dir .. "/" .. entry, "modification")
            if attr and attr > marker_mtime then return true end
        end
    end
    return maxidx > (cur_max or 0)
end

-- 由 .orig 還原全部章節
function Chapter.restore(dir)
    local n = 0
    for _i, name in ipairs(Fs.listDir(dir)) do
        local base = name:match("^(%d+%.html)%.orig$")
        if base then
            if Fs.copy(dir .. "/" .. name, dir .. "/" .. base) then n = n + 1 end
            os.remove(dir .. "/" .. name)
        end
    end
    os.remove(dir .. "/" .. MODEFILE)
    return n
end

-- 舊式 .conv??.html 成品
function Chapter.purgeConvFiles(dir)
    local n = 0
    for _i, name in ipairs(Fs.listDir(dir)) do
        if name:match("%.conv%d%d%.html$") then
            os.remove(dir .. "/" .. name)
            n = n + 1
        end
    end
    return n
end

return Chapter

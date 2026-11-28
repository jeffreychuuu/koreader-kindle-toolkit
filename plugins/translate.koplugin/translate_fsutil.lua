--[[--
Small file helpers shared by the translate plugin.

Only plain Lua IO and libkoreader-lfs; no UI, no KOReader widgets, so these can
be exercised on a desktop.
]]--

local okLfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not okLfs or type(lfs) ~= "table" then
    lfs = {
        attributes = function() return nil end,
        dir = function() error("libkoreader-lfs unavailable") end,
    }
end

local Fs = {}

-- "v2:<stamp>:<maxIdx>" —— v1（沒有前綴）會被視為無效，觸發一次完整重做，
-- 這樣舊版標記漏掉的章節可以補回，之後又回復只看 mtime 的穩定狀態。
local MARKER_VERSION = "v2"

function Fs.readMarker(path)
    local f = io.open(path, "r")
    if not f then return nil, 0 end
    local text = f:read("*a") or ""
    f:close()
    local stamp, maxidx = text:match("^" .. MARKER_VERSION .. ":(%-?%d+):(%d+)")
    if not stamp then return nil, 0 end
    return tonumber(stamp), tonumber(maxidx) or 0
end

function Fs.writeMarker(path, stamp, maxidx)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(MARKER_VERSION, ":", tostring(stamp or 0), ":", tostring(maxidx or 0))
    f:close()
    return true
end

function Fs.readNum(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = f:read("*a")
    f:close()
    return tonumber((v or ""):match("%d+"))
end

function Fs.writeNum(path, v)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(tostring(v or 0))
    f:close()
    return true
end

function Fs.copy(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local data = fin:read("*a")
    fin:close()
    if not data then return false end
    local fout = io.open(dst, "wb")
    if not fout then return false end
    fout:write(data)
    fout:close()
    return true
end

-- 列出目錄（裝置用 lfs，桌面測試退回 ls）
function Fs.listDir(path)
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

-- 同一個檔案可能有相對與絕對兩種寫法，統一成 realpath 作 key
function Fs.key(path)
    if type(path) ~= "string" then return tostring(path) end
    local okFfi, ffiutil = pcall(require, "ffi/util")
    if not okFfi or type(ffiutil) ~= "table" or not ffiutil.realpath then return path end
    local ok, resolved = pcall(ffiutil.realpath, path)
    return (ok and resolved) or path
end

function Fs.attributes(path, field)
    return lfs.attributes(path, field)
end

return Fs

--[[--
Text conversion used by the translate plugin.

Two families of work, both purely textual (no UI, no file-system writes
beyond reading the OpenCC dictionary):

* OpenCC script conversion (simplified <-> traditional)
* typography cleanup: quote style, half-width punctuation, inline styles

Kept separate from main.lua so it can be exercised with plain LuaJIT.
]]--

local okStorage, DataStorage = pcall(require, "datastorage")
local data_dir = okStorage and DataStorage:getDataDir() or "."
local okLfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not okLfs or type(lfs) ~= "table" then
    lfs = { attributes = function() return nil end }
end

local DICT = data_dir .. "/plugins/book.koplugin/features/ime/opencc.sqlite3"

local Conv = {}

-- ── UTF-8 helpers ───────────────────────────────────────

function Conv.chars(s)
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

function Conv.convertText(text, tbl)
    local cs = Conv.chars(text)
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

-- 逐個文字節點轉換（不動標籤）
function Conv.convert(html, tbl)
    return (html:gsub(">([^<]+)<", function(text)
        if not text:find("[\128-\255]") then return nil end
        return ">" .. Conv.convertText(text, tbl) .. "<"
    end))
end

-- ── 標點 ────────────────────────────────────────────────

local function isCJK(ch)
    if not ch then return false end
    local b = ch:byte(1)
    return b ~= nil and b >= 0xE2 and b <= 0xEF
end

local function isDigit(ch)
    return ch ~= nil and ch:match("^%d$") ~= nil
end

local function convertQuotesText(text, direction)
    local cs = Conv.chars(text)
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
    local cs = Conv.chars(text)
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

function Conv.quotes(html, direction)
    return (html:gsub(">([^<]+)<", function(text)
        if not text:find("[\128-\255]") then return nil end
        return ">" .. convertQuotesText(text, direction) .. "<"
    end))
end

function Conv.halfwidth(html)
    return (html:gsub(">([^<]+)<", function(text)
        if text:find("[,%.%?!:;%(%)]") then
            return ">" .. convertHalfwidthText(text) .. "<"
        end
        return nil
    end))
end

-- ── 排版清理 ────────────────────────────────────────────

function Conv.clean(html)
    html = html:gsub('%sstyle="[^"]*"', "")
    html = html:gsub("%sstyle='[^']*'", "")
    html = html:gsub("</?font[^>]*>", "")
    -- Lua pattern 的 + 只能修飾字元類，不能修飾捕獲組，
    -- 所以連續 <br> 要用反覆替換處理
    local before
    repeat
        before = html
        html = html:gsub("<br%s*/?>%s*<br%s*/?>", "</p><p>")
        -- 3 個以上：替換後剩下的 <br> 緊貼段落標記，一併收掉
        html = html:gsub("</p><p>%s*<br%s*/?>", "</p><p>")
    until html == before
    html = html:gsub("<p[^>]*>%s*</p>", "")
    html = html:gsub("&nbsp;", " ")
    return html
end

-- ── 簡繁判斷 ────────────────────────────────────────────

function Conv.scriptCounts(text)
    local cs = Conv.chars(text)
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

-- 內容是否已經是目標字形（1=繁體 2=簡體）
function Conv.matchesScript(text, target)
    if not text or #text < 120 then return false end
    local sc, tc = Conv.scriptCounts(text)
    if not sc then return false end
    local slack = function(n) return math.max(3, math.floor(n * 0.03)) end
    if target == 1 then return tc > 0 and sc <= slack(tc) end
    if target == 2 then return sc > 0 and tc <= slack(sc) end
    return false
end

return Conv

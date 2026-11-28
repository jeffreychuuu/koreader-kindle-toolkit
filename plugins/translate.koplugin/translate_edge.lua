--[[--
Edge translation for translate.koplugin.

Turns an HTML chapter/EPUB entry into the target language by replacing each
text node with its translation. No bilingual output: the original text is
dropped, the surrounding markup (tags, classes, inline styles) is untouched.

Endpoint (no API key, same one Moon Reader uses):

    POST https://edge.microsoft.com/translate/translatetext?from=&to=&isEnterpriseClient=false
    body: ["text 1", "text 2", ...]
    reply: [{ translations = { { text = "..." } } }, ...]

Everything is batched (<= 40 items / 4000 chars per request) and cached per
book in a `text<TAB>translation` file, so an interrupted run resumes instead of
starting over.
]]--

local M = {}

M.ENDPOINT = "https://edge.microsoft.com/translate/translatetext"
M.BATCH = 40
M.MAX_CHARS = 4000
M.RETRIES = 3
M.TIMEOUT = 15

-- languages we can reach without the network
M.SCRIPT_TARGETS = {
    ["zh-Hant"] = true,
    ["zh-Hans"] = true,
}

local LANG_MAP = {
    zh = "zh-Hans",
    zh_cn = "zh-Hans",
    zh_CN = "zh-Hans",
    ["zh-CN"] = "zh-Hans",
    ["zh-Hans"] = "zh-Hans",
    zh_tw = "zh-Hant",
    zh_TW = "zh-Hant",
    ["zh-TW"] = "zh-Hant",
    ["zh-Hant"] = "zh-Hant",
    iw = "he",
    tl = "fil",
    nb = "no",
}

function M.languageCode(lang)
    if not lang or lang == "" then return nil end
    return LANG_MAP[lang] or lang
end

function M.isScriptTarget(lang)
    return M.SCRIPT_TARGETS[lang] == true
end

function M.isChineseLang(lang)
    return type(lang) == "string" and lang:lower():match("^zh") ~= nil
end

-- 由 BCP-47 標籤判斷簡／繁；單獨的 "zh" 無法判斷，回傳 nil（交由抽樣）
function M.scriptFromLang(lang)
    if type(lang) ~= "string" then return nil end
    local l = lang:lower()
    if l:match("^zh%-hant") or l:match("^zh%-tw") or l:match("^zh%-hk") or l:match("^zh%-mo") then
        return "Hant"
    end
    if l:match("^zh%-hans") or l:match("^zh%-cn") or l:match("^zh%-sg") or l:match("^zh%-my") then
        return "Hans"
    end
    return nil
end

function M.targetScript(target)
    if target == "zh-Hant" then return "Hant" end
    if target == "zh-Hans" then return "Hans" end
    return nil
end

-- 書本語言同目標語言相同就無需工作（例如英文書選 English）
function M.sameLanguage(target, source_lang)
    if not target or target == "" or not source_lang or source_lang == "" then return false end
    local a = (M.languageCode(target) or ""):lower()
    local b = (M.languageCode(source_lang) or ""):lower()
    if a == "" or b == "" then return false end
    if a == b then return true end
    -- 中文：以簡／繁字體判斷（zh-Hant vs zh-TW 相同、zh-Hant vs zh-CN 不同）
    if M.isChineseLang(a) and M.isChineseLang(b) then
        local ta, tb = M.targetScript(target), M.scriptFromLang(source_lang)
        if ta and tb then return ta == tb end
        return false
    end
    -- 其他語言：比對主要子標籤（en vs en-US）
    local pa, pb = a:match("^([%a]+)"), b:match("^([%a]+)")
    return pa ~= nil and pa == pb
end

-- 中文書配中文目標 = 離線；其餘 = Edge
function M.shouldTranslate(target, source_is_chinese)
    if not target or target == "" then return false end
    if M.isScriptTarget(target) and source_is_chinese then return false end
    return true
end

-- ── HTML text nodes ─────────────────────────────────────

local ENTITIES = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
}

-- KOReader 的 LuaJIT 沒有全域 utf8 函式庫，自己編碼碼點
local function utf8_char(code)
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
    elseif code < 0x10000 then
        return string.char(0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
    elseif code < 0x110000 then
        return string.char(0xF0 + math.floor(code / 0x40000),
            0x80 + math.floor(code / 0x1000) % 0x40,
            0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
    end
    return nil
end

function M.decode(s)
    return (s:gsub("&(#?[%w]+);", function(ent)
        if ent:sub(1, 1) == "#" then
            local num = ent:sub(2)
            local code
            if num:sub(1, 1):lower() == "x" then
                code = tonumber(num:sub(2), 16)
            else
                code = tonumber(num)
            end
            if not code or code < 1 or code > 0x10FFFF then return "&" .. ent .. ";" end
            local ch = utf8_char(code)
            return ch or ("&" .. ent .. ";")
        end
        return ENTITIES[ent] or ("&" .. ent .. ";")
    end))
end

local ESCAPES = {
    ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;",
    ['"'] = "&quot;", ["'"] = "&#39;",
}

function M.escape(s)
    return (s:gsub("[&<>\"']", ESCAPES))
end

-- `fn(from, to)` is called for every text node outside script/style/head/title.
local function eachText(html, fn)
    local n = #html
    local pos = 1
    local skip = 0
    while pos <= n do
        local s = html:find("<", pos, true)
        if not s then
            if skip == 0 then fn(pos, n) end
            return
        end
        if s > pos and skip == 0 then fn(pos, s - 1) end
        -- CDATA / comment: jump over
        if html:sub(s, s + 3) == "<!--" then
            local e = html:find("-->", s + 4, true)
            pos = e and (e + 3) or n + 1
        else
            local e = html:find(">", s, true)
            if not e then return end
            local tag = html:sub(s, e)
            local name = tag:match("^<%s*/?%s*([%w:_-]+)")
            if name then
                local lname = name:lower()
                if lname == "script" or lname == "style" or lname == "head" or lname == "title" then
                    if tag:match("^<%s*/") then
                        skip = math.max(0, skip - 1)
                    elseif not tag:match("/%s*>$") then
                        skip = skip + 1
                    end
                end
            end
            pos = e + 1
        end
    end
end

local function normalize(s)
    return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end
M.normalize = normalize

-- Returns the trimmed, whitespace-collapsed text nodes worth translating.
function M.texts(html)
    local out, seen = {}, {}
    eachText(html, function(from, to)
        local plain = normalize(M.decode(html:sub(from, to)))
        if plain ~= "" and not seen[plain] and plain:find("[%a\128-\255]") then
            seen[plain] = true
            out[#out + 1] = plain
        end
    end)
    return out
end

-- Replaces every text node whose normalized form is a key in `lookup`.
-- Returns the new html and how many nodes were replaced.
function M.rewrite(html, lookup)
    local out, pos, count = {}, 1, 0
    eachText(html, function(from, to)
        if from < pos then return end
        local raw = html:sub(from, to)
        local lead, core, trail = raw:match("^(%s*)(.-)(%s*)$")
        local key = normalize(M.decode(core))
        local translated = key ~= "" and lookup[key]
        if translated then
            out[#out + 1] = html:sub(pos, from - 1)
            out[#out + 1] = lead .. M.escape(translated) .. trail
            pos = to + 1
            count = count + 1
        end
    end)
    out[#out + 1] = html:sub(pos)
    return table.concat(out), count
end

-- ── batching ────────────────────────────────────────────

function M.batches(texts)
    local out, cur, chars = {}, {}, 0
    for _i, text in ipairs(texts) do
        local len = #text + 1
        if #cur > 0 and (#cur >= M.BATCH or chars + len > M.MAX_CHARS) then
            out[#out + 1] = cur
            cur, chars = {}, 0
        end
        cur[#cur + 1] = text
        chars = chars + len
    end
    if #cur > 0 then out[#out + 1] = cur end
    return out
end

-- ── http ────────────────────────────────────────────────

-- Overridable in tests: postJSON(url, body, cb(content, err))
local function defaultPost(url, body, cb)
    local ok, Request = pcall(require, "http.request")
    if ok and type(Request) == "table" and Request.post then
        return Request.post(url, body, {
            accept = "application/json",
            content_type = "application/json",
        }, cb)
    end
    local okHttps, https = pcall(require, "ssl.https")
    local okLtn, ltn12 = pcall(require, "ltn12")
    if not okHttps or not okLtn then
        return cb(nil, "no https support")
    end
    local sink = {}
    local req = https.request{
        url = url,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Accept"] = "application/json",
        },
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(sink),
    }
    if req == nil then return cb(nil, "network unreachable") end
    return cb(table.concat(sink))
end

M._post = defaultPost

function M.setPost(fn) M._post = fn or defaultPost end

local function decodeJSON(content)
    local okJson, JSON = pcall(require, "json")
    if okJson and JSON and JSON.decode then
        local ok, res = pcall(JSON.decode, content)
        if ok then return res end
    end
    local okUtils, utils = pcall(require, "utils.json")
    if okUtils and utils and utils.decode then
        local ok, res = pcall(utils.decode, content)
        if ok then return res end
    end
    return nil
end

M._json = decodeJSON

function M.setJson(fn) M._json = fn or decodeJSON end

function M.parseList(payload)
    if type(payload) ~= "table" or #payload == 0 then return nil end
    local out = {}
    for _i, item in ipairs(payload) do
        local text = type(item) == "table"
            and item.translations
            and item.translations[1]
            and item.translations[1].text
        if type(text) ~= "string" then return nil end
        out[#out + 1] = text
    end
    return out
end

local function encodeBatch(batch)
    local parts = {}
    for _i, text in ipairs(batch) do
        local esc = text:gsub('[\\"]', "\\%0"):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
        parts[#parts + 1] = '"' .. esc .. '"'
    end
    return "[" .. table.concat(parts, ",") .. "]"
end

local function buildUrl(target, source)
    return M.ENDPOINT
        .. "?from=" .. (M.languageCode(source) or "")
        .. "&to=" .. (M.languageCode(target) or "")
        .. "&isEnterpriseClient=false"
end

local function requestBatch(batch, target, source, attempt, cb)
    local body = encodeBatch(batch)
    local url = buildUrl(target, source)

    M._post(url, body, function(content, err)
        if content then
            local list = M.parseList(M._json(content))
            if list and #list == #batch then return cb(list) end
            err = "invalid translation response"
        end
        if attempt >= M.RETRIES then return cb(nil, err or "request failed") end
        return requestBatch(batch, target, source, attempt + 1, cb)
    end)
end

-- Translates `texts` (array) and reports `map` (text -> translation).
local function translateBatchAsync(batch, target, source, map, failed, done)
    requestBatch(batch, target, source, 1, function(list, err)
        if list then
            for i, text in ipairs(batch) do map[text] = list[i] end
            return done()
        end
        if #batch > 1 then
            local mid = math.floor(#batch / 2)
            local first, second = {}, {}
            for i = 1, mid do first[#first + 1] = batch[i] end
            for i = mid + 1, #batch do second[#second + 1] = batch[i] end
            translateBatchAsync(first, target, source, map, failed, function()
                translateBatchAsync(second, target, source, map, failed, done)
            end)
            return
        end
        failed[#failed + 1] = { text = batch[1], err = err }
        return done()
    end)
end

-- Translates `texts` and reports map (text -> translation), nil error, failed list.
function M.translateList(texts, target, source, cb)
    local queue = M.batches(texts)
    local map, failed = {}, {}
    local index = 0
    local function step()
        index = index + 1
        local batch = queue[index]
        if not batch then return cb(map, nil, failed) end
        translateBatchAsync(batch, target, source, map, failed, step)
    end
    step()
end

-- ── synchronous variant (for workers, no scheduler needed) ──

local function defaultPostSync(url, body)
    local okHttps, https = pcall(require, "ssl.https")
    local okLtn, ltn12 = pcall(require, "ltn12")
    if not okHttps or not okLtn then return nil, "no https support" end
    local sink = {}
    local ok, code = https.request{
        url = url,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Accept"] = "application/json",
        },
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(sink),
    }
    if not ok then return nil, tostring(code) end
    if tonumber(code) ~= 200 then return nil, "HTTP " .. tostring(code) end
    return table.concat(sink)
end

M._postSync = defaultPostSync

function M.setPostSync(fn) M._postSync = fn or defaultPostSync end

local function translateBatchInto(batch, target, source, map, failed)
    local list, err
    for _attempt = 1, M.RETRIES do
        local content, perr = M._postSync(buildUrl(target, source), encodeBatch(batch))
        if content then
            list = M.parseList(M._json(content))
            if list and #list == #batch then break end
        end
        err = perr or "invalid translation response"
        list = nil
    end
    if list then
        for i, text in ipairs(batch) do map[text] = list[i] end
        return
    end
    -- 整批失敗就對半再試；只剩單一段才放棄（唔好連累整本書）
    if #batch > 1 then
        local mid = math.floor(#batch / 2)
        local first, second = {}, {}
        for i = 1, mid do first[#first + 1] = batch[i] end
        for i = mid + 1, #batch do second[#second + 1] = batch[i] end
        translateBatchInto(first, target, source, map, failed)
        translateBatchInto(second, target, source, map, failed)
        return
    end
    failed[#failed + 1] = { text = batch[1], err = err }
end

-- 回傳 map, err, failed：失敗的段落只會缺席，唔會令整個呼叫失敗
function M.translateListSync(texts, target, source)
    local map, failed = {}, {}
    for _i, batch in ipairs(M.batches(texts)) do
        translateBatchInto(batch, target, source, map, failed)
    end
    if #failed > 0 then return map, nil, failed end
    return map
end

-- ── cache ───────────────────────────────────────────────

-- Cache file: one `<text>\t<translation>` per line, text escaped for newlines.
function M.cacheLoad(path)
    local map = {}
    local f = io.open(path, "r")
    if not f then return map end
    for line in f:lines() do
        local text, translated = line:match("^(.-)\t(.*)$")
        if text and translated then
            map[(text:gsub("\\n", "\n"))] = (translated:gsub("\\n", "\n"))
        end
    end
    f:close()
    return map
end

function M.cacheAppend(path, map, texts)
    local f = io.open(path, "a")
    if not f then return 0 end
    local n = 0
    for _i, text in ipairs(texts) do
        local translated = map[text]
        if type(translated) == "string" and translated ~= "" then
            f:write((text:gsub("\n", "\\n")), "\t", (translated:gsub("\n", "\\n")), "\n")
            n = n + 1
        end
    end
    f:close()
    return n
end

return M

--[[--
Google Translate (free endpoint) for the translate plugin.

Uses the same internal endpoint the Google Translate web app calls:

    GET https://translate-pa.googleapis.com/v1/translate
        ?params.client=gtx
        &query.source_language=auto
        &query.target_language=zh-TW
        &query.display_language=en-US
        &data_types=TRANSLATION
        &key=<public key baked into the page>
        &query.text=<text>

The endpoint takes a single text per request, so batching is done by joining
segments with a placeholder marker: `{{id_0}}` + text, `{{id_1}}` + text, … and
splitting the translation back apart afterwards. A response missing a marker is
treated as a failed batch and retried in halves.

No user API key is needed; the key is Google's public web key and may stop
working at any time, which is why the engine layer falls back to Edge.
]]--

local okHttps, https = pcall(require, "ssl.https")
local okLtn, ltn12 = pcall(require, "ltn12")

local M = {}

M.ENDPOINT = "https://translate-pa.googleapis.com/v1/translate"
M.PUBLIC_KEY = "AIzaSyDLEeFI5OtFBwYBIoK_jj5m32rZK5CkCXA"
M.BATCH = 20
M.MAX_CHARS = 1500
M.RETRIES = 3
M.TIMEOUT = 30

local LANG = {
    ["zh-Hant"] = "zh-TW",
    ["zh-Hans"] = "zh-CN",
    zh = "zh-CN",
}

function M.languageCode(lang)
    if not lang or lang == "" then return "auto" end
    return LANG[lang] or lang
end

function M.urlEncode(value)
    return (tostring(value or ""):gsub("[^%w%-%._~]", function(c)
        return string.format("%%02X", c:byte())
    end))
end

-- ── batching ────────────────────────────────────────────

-- 把多段合成一段，前面加 {{id_n}} 標記
function M.compose(texts)
    local parts = {}
    for i, text in ipairs(texts) do
        parts[#parts + 1] = "{{id_" .. (i - 1) .. "}}" .. text
    end
    return table.concat(parts, "\n\n")
end

-- 依標記切回；缺少任何一段就回 nil
function M.split(translated, count)
    if type(translated) ~= "string" then return nil end
    local out = {}
    local positions = {}
    for i = 0, count - 1 do
        local s, e = translated:find("{{%s*id%s*_%s*" .. i .. "%s*}}")
        if not s then return nil end
        positions[i] = { s = s, e = e }
    end
    for i = 0, count - 1 do
        local start_at = positions[i].e + 1
        local stop_at
        if i + 1 < count then
            stop_at = positions[i + 1].s - 1
        else
            stop_at = #translated
        end
        out[i + 1] = (translated:sub(start_at, stop_at):gsub("^%s+", ""):gsub("%s+$", ""))
    end
    return out
end

function M.batches(texts)
    local out, cur, chars = {}, {}, 0
    for _i, text in ipairs(texts) do
        local len = #text + 16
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

local function defaultGet(url)
    if not okHttps or not okLtn then return nil, "no https support" end
    pcall(function() https.TIMEOUT = M.TIMEOUT end)
    local sink = {}
    local ok, code = https.request{
        url = url,
        method = "GET",
        headers = {
            ["Accept"] = "application/json",
            ["Accept-Language"] = "en-US",
            ["User-Agent"] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
        },
        sink = ltn12.sink.table(sink),
    }
    if not ok then return nil, tostring(code) end
    if tonumber(code) ~= 200 then return nil, "HTTP " .. tostring(code) end
    return table.concat(sink)
end

M._get = defaultGet

function M.setGet(fn) M._get = fn or defaultGet end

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

function M.parseReply(content)
    local payload = M._json(content)
    if type(payload) ~= "table" then return nil end
    local translated = payload.translation
    if type(translated) ~= "string" then return nil end
    return translated
end

local function buildUrl(batch, target, source)
    return M.ENDPOINT
        .. "?params.client=gtx"
        .. "&query.source_language=" .. M.languageCode(source)
        .. "&query.target_language=" .. M.languageCode(target)
        .. "&query.display_language=en-US"
        .. "&data_types=TRANSLATION"
        .. "&key=" .. M.PUBLIC_KEY
        .. "&query.text=" .. M.urlEncode(M.compose(batch))
end

local function translateBatch(batch, target, source, map, failed)
    local translated, err
    for _attempt = 1, M.RETRIES do
        local content, perr = M._get(buildUrl(batch, target, source))
        if content then
            translated = M.parseReply(content)
            if translated and M.split(translated, #batch) then break end
            translated = nil
        end
        err = perr or "invalid translation response"
    end

    local parts = translated and M.split(translated, #batch)
    if parts then
        for i, text in ipairs(batch) do map[text] = parts[i] end
        return
    end
    if #batch > 1 then
        local mid = math.floor(#batch / 2)
        local first, second = {}, {}
        for i = 1, mid do first[#first + 1] = batch[i] end
        for i = mid + 1, #batch do second[#second + 1] = batch[i] end
        translateBatch(first, target, source, map, failed)
        translateBatch(second, target, source, map, failed)
        return
    end
    failed[#failed + 1] = { text = batch[1], err = err }
end

-- 回傳 map, err, failed（與 Edge 相同介面）
function M.translateListSync(texts, target, source)
    local map, failed = {}, {}
    for _i, batch in ipairs(M.batches(texts)) do
        translateBatch(batch, target, source, map, failed)
    end
    if #failed > 0 then return map, nil, failed end
    return map
end

return M

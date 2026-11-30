--[[--
LLM translation for translate.koplugin (OpenAI-compatible Chat Completions).

Same shape as the other engines:

    translateListSync(texts, target, source, cfg) -> map, err, failed

Requests go to `{llm_endpoint}/chat/completions` with a Bearer key. Segments
are joined with `{{id_n}}` markers, up to 10 segments / 2000 characters per
request, and split apart again from the reply. A reply missing a marker is
retried in halves, then the single segment is reported failed.

Thinking models often wrap their reasoning in `<think>…</think>`; that block is
dropped before parsing. Configuration lives in translate.cfg:

    engine = llm
    llm_endpoint = https://api.example.com/v1
    llm_key = sk-...
    llm_model = gpt-4o-mini
    llm_temperature = 0.2
    llm_fallback_edge = 1
]]--

local okHttps, https = pcall(require, "ssl.https")
local okLtn, ltn12 = pcall(require, "ltn12")

local M = {}

M.BATCH = 10
M.MAX_CHARS = 2000
M.RETRIES = 2
M.TIMEOUT = 60
M.MAX_TOKENS = 4096

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- 接口地址：補上 /chat/completions，容許結尾斜線
function M.endpoint(base)
    base = trim(base):gsub("/+$", "")
    if base == "" then return nil end
    if base:match("/chat/completions$") then return base end
    return base .. "/chat/completions"
end

function M.isConfigured(cfg)
    cfg = cfg or {}
    return M.endpoint(cfg.llm_endpoint) ~= nil
        and trim(cfg.llm_key) ~= ""
        and trim(cfg.llm_model) ~= ""
end

-- ── batching ────────────────────────────────────────────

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
        out[i + 1] = trim(translated:sub(start_at, stop_at))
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

-- ── reply ───────────────────────────────────────────────

-- 去掉思考過程與 Markdown code fence；只剩思考沒有正文時回 nil
function M.cleanContent(content)
    if type(content) ~= "string" then return nil end
    local answer = content:match("</think>%s*(.*)$")
    if not answer and content:match("^%s*<think>") then return nil end
    answer = answer or content
    answer = answer:gsub("^%s*```[%w_-]*%s*\n?", ""):gsub("\n?%s*```%s*$", "")
    answer = trim(answer)
    return answer ~= "" and answer or nil
end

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

local function encodeJSON(payload)
    local okJson, JSON = pcall(require, "json")
    if okJson and JSON and JSON.encode then return JSON.encode(payload) end
    local okUtils, utils = pcall(require, "utils.json")
    if okUtils and utils and utils.encode then return utils.encode(payload) end
    return nil
end

M._encode = encodeJSON

function M.setEncode(fn) M._encode = fn or encodeJSON end

function M.parseReply(body)
    local payload = M._json(body)
    if type(payload) ~= "table" then return nil, "無法解析 LLM 回覆" end
    if type(payload.error) == "table" then
        return nil, tostring(payload.error.message or payload.error.code or "LLM 錯誤")
    end
    local choice = payload.choices and payload.choices[1]
    local message = choice and choice.message
    local content = message and message.content
    if type(content) == "table" then
        local parts = {}
        for _i, part in ipairs(content) do
            local text = type(part) == "string" and part or (type(part) == "table" and (part.text or part.content))
            if type(text) == "string" and text ~= "" then parts[#parts + 1] = text end
        end
        content = table.concat(parts, "\n")
    end
    local cleaned = M.cleanContent(content)
    if not cleaned then
        if choice and choice.finish_reason == "length" then return nil, "回覆被截斷" end
        return nil, "LLM 沒有回覆內容"
    end
    return cleaned
end

-- ── payload / http ──────────────────────────────────────

local function targetName(target)
    local ok, Cfg = pcall(require, "translate_config")
    local name = ok and Cfg.LANG_NAME and Cfg.LANG_NAME[target]
    return name or tostring(target or "")
end

function M.buildPayload(batch, target, source, cfg)
    cfg = cfg or {}
    local system = "你是專業書籍翻譯。把用戶提供的每一段文字翻成" .. targetName(target)
        .. "。只輸出譯文；保留每段開頭的 {{id_n}} 標記；不要解釋、不要加 Markdown。"
    if source and source ~= "" and source ~= target then
        system = system .. "原文語言：" .. tostring(source) .. "。"
    end
    return {
        model = trim(cfg.llm_model),
        messages = {
            { role = "system", content = system },
            { role = "user", content = M.compose(batch) },
        },
        temperature = tonumber(cfg.llm_temperature) or 0.2,
        max_tokens = M.MAX_TOKENS,
    }
end

local function defaultPost(url, body, headers)
    if not okHttps or not okLtn then return nil, "no https support" end
    pcall(function() https.TIMEOUT = M.TIMEOUT end)
    local sink = {}
    local ok, code = https.request{
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(sink),
    }
    if not ok then return nil, tostring(code) end
    if tonumber(code) ~= 200 then return nil, "HTTP " .. tostring(code) end
    return table.concat(sink)
end

M._post = defaultPost

function M.setPost(fn) M._post = fn or defaultPost end

local function requestBatch(batch, target, source, cfg)
    local url = M.endpoint(cfg.llm_endpoint)
    local body = M._encode(M.buildPayload(batch, target, source, cfg))
    if not body then return nil, "無法建立 LLM 請求" end
    local content, err = M._post(url, body, {
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json",
        ["Authorization"] = "Bearer " .. trim(cfg.llm_key),
        ["User-Agent"] = "koreader-translate/1.0",
    })
    if not content then return nil, err end
    return M.parseReply(content)
end

local function translateBatch(batch, target, source, cfg, map, failed)
    local translated, err
    for _attempt = 1, M.RETRIES do
        translated, err = requestBatch(batch, target, source, cfg)
        if translated and M.split(translated, #batch) then break end
        translated = nil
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
        translateBatch(first, target, source, cfg, map, failed)
        translateBatch(second, target, source, cfg, map, failed)
        return
    end
    failed[#failed + 1] = { text = batch[1], err = err }
end

-- 回傳 map, err, failed（與 Edge 相同介面）
function M.translateListSync(texts, target, source, cfg)
    local map, failed = {}, {}
    if not M.isConfigured(cfg) then
        for _i, text in ipairs(texts) do failed[#failed + 1] = { text = text, err = "LLM 未設定" } end
        return map, "LLM 未設定（接口地址／API 密鑰／模型）", failed
    end
    for _i, batch in ipairs(M.batches(texts)) do
        translateBatch(batch, target, source, cfg, map, failed)
    end
    if #failed > 0 then return map, nil, failed end
    return map
end

return M

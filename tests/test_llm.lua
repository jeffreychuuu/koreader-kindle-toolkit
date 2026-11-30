-- Tests for translate_llm.lua (OpenAI-compatible engine)
-- Run: luajit tests/test_llm.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

local L = require("translate_llm")

local passed, failed = 0, 0
local function eq(got, want, name)
    if got == want then passed = passed + 1
    else failed = failed + 1
        print(("FAIL: %s\n  got  %s\n  want %s"):format(name, tostring(got), tostring(want)))
    end
end
local function ok(cond, name)
    if cond then passed = passed + 1 else failed = failed + 1; print("FAIL: " .. name) end
end

local CFG = {
    engine = "llm",
    llm_endpoint = "https://api.example.com/v1/",
    llm_key = "sk-test",
    llm_model = "test-model",
    llm_temperature = 0.2,
}

-- endpoint ------------------------------------------------------------------
eq(L.endpoint("https://api.example.com/v1"), "https://api.example.com/v1/chat/completions", "endpoint appends path")
eq(L.endpoint("https://api.example.com/v1/"), "https://api.example.com/v1/chat/completions", "endpoint trims slash")
eq(L.endpoint("https://api.example.com/v1/chat/completions"), "https://api.example.com/v1/chat/completions", "endpoint keeps explicit path")
eq(L.endpoint("  "), nil, "blank endpoint")

-- configured ----------------------------------------------------------------
eq(L.isConfigured(CFG), true, "configured when all set")
eq(L.isConfigured({ llm_endpoint = CFG.llm_endpoint, llm_key = "", llm_model = CFG.llm_model }), false, "missing key")
eq(L.isConfigured({ llm_endpoint = CFG.llm_endpoint, llm_key = "k", llm_model = "" }), false, "missing model")
eq(L.isConfigured({}), false, "empty cfg")

-- compose / split -----------------------------------------------------------
eq(L.compose({ "one", "two" }), "{{id_0}}one\n\n{{id_1}}two", "compose adds markers")
local parts = L.split("{{id_0}}壹\n\n{{id_1}}貳", 2)
ok(parts ~= nil, "split finds markers")
eq(parts and parts[1], "壹", "split first")
eq(parts and parts[2], "貳", "split second")
eq(L.split("no markers", 2), nil, "split fails without markers")
eq(L.split("{{id_0}}only", 2), nil, "split fails when marker missing")
local spaced = L.split("{{ id_0 }}A\n{{ id_1 }}B", 2)
eq(spaced and spaced[1], "A", "split tolerates spaces")

-- content cleanup -----------------------------------------------------------
eq(L.cleanContent("<think>thinking</think>譯文"), "譯文", "drops think block")
eq(L.cleanContent("<think>cut off"), nil, "think without answer")
eq(L.cleanContent("```\n譯文\n```"), "譯文", "drops code fence")
eq(L.cleanContent(" 譯文 "), "譯文", "trims whitespace")

-- reply parsing -------------------------------------------------------------
L.setJson(function(s) return assert(load("return " .. s))() end)
local body = '{choices={{message={content="{{id_0}}A\\n\\n{{id_1}}B"}}}}'
eq(L.parseReply(body), "{{id_0}}A\n\n{{id_1}}B", "parseReply returns content")
local emptyBody = '{choices={{message={content=""}}}}'
eq(L.parseReply(emptyBody), nil, "parseReply rejects empty content")
local errBody = '{error={message="bad key"}}'
local _, perr = L.parseReply(errBody)
eq(perr, "bad key", "parseReply surfaces API error")

-- batching ------------------------------------------------------------------
local many = {}
for i = 1, 25 do many[i] = ("s%03d"):format(i) end
local batches = L.batches(many)
eq(#batches, 3, "25 items -> 3 batches")
eq(#batches[1], L.BATCH, "first batch full")
eq(#batches[3], 25 - 2 * L.BATCH, "last batch partial")
local long = { string.rep("x", 1500), string.rep("y", 1500) }
eq(#L.batches(long), 2, "chars limit splits batch")

-- payload -------------------------------------------------------------------
local payload = L.buildPayload({ "hello" }, "zh-Hant", "en", CFG)
eq(payload.model, "test-model", "payload model")
eq(payload.temperature, 0.2, "payload temperature")
eq(payload.max_tokens, L.MAX_TOKENS, "payload max tokens")
ok(payload.messages[1].role == "system", "system message first")
ok(payload.messages[1].content:find("繁體中文", 1, true) ~= nil, "system names target language")
ok(payload.messages[2].content:find("{{id_0}}hello", 1, true) ~= nil, "user message has markers")

-- request -------------------------------------------------------------------
local calls, lastUrl, lastHeaders, lastPayload = 0, nil, nil, nil
L.setEncode(function(value) lastPayload = value; return "encoded" end)
L.setPost(function(url, _body, headers)
    calls = calls + 1
    lastUrl, lastHeaders = url, headers
    return '{choices={{message={content="{{id_0}}A\\n\\n{{id_1}}B"}}}}'
end)

local map = L.translateListSync({ "one", "two" }, "zh-Hant", "en", CFG)
eq(calls, 1, "single request for two items")
eq(map and map["one"], "A", "maps first")
eq(map and map["two"], "B", "maps second")
eq(lastUrl, "https://api.example.com/v1/chat/completions", "posts to chat endpoint")
eq(lastHeaders and lastHeaders.Authorization, "Bearer sk-test", "sends bearer key")
eq(lastPayload and lastPayload.model, "test-model", "body carries model")

-- retry then succeed --------------------------------------------------------
local attempt = 0
L.setPost(function()
    attempt = attempt + 1
    if attempt == 1 then return '{choices={{message={content="no markers"}}}}' end
    return '{choices={{message={content="{{id_0}}OK"}}}}'
end)
local map2 = L.translateListSync({ "solo" }, "zh-Hant", "en", CFG)
eq(map2 and map2["solo"], "OK", "retries then succeeds")
eq(attempt, 2, "retried once")

-- halve then succeed --------------------------------------------------------
attempt = 0
L.setPost(function(_url, _body)
    attempt = attempt + 1
    if attempt == 1 then return '{choices={{message={content="no markers"}}}}' end
    local first = lastPayload.messages[2].content:find("{{id_0}}a", 1, true) ~= nil
    return first and '{choices={{message={content="{{id_0}}X"}}}}'
        or '{choices={{message={content="{{id_0}}Y"}}}}'
end)
local map3 = L.translateListSync({ "a", "b" }, "zh-Hant", "en", CFG)
eq(map3 and map3["a"], "X", "halved batch first half")
eq(map3 and map3["b"], "Y", "halved batch second half")

-- total failure -------------------------------------------------------------
L.setPost(function() return nil, "down" end)
local map4, err4, failed4 = L.translateListSync({ "a", "b" }, "zh-Hant", "en", CFG)
ok(type(map4) == "table", "returns a map on failure")
eq(next(map4), nil, "empty map on failure")
eq(#failed4, 2, "both segments reported failed")
eq(err4, nil, "per-segment errors kept in failed list")

-- unconfigured --------------------------------------------------------------
local map5, err5, failed5 = L.translateListSync({ "a" }, "zh-Hant", "en", {})
eq(next(map5), nil, "unconfigured returns empty map")
ok(type(err5) == "string" and err5 ~= "", "unconfigured reports error")
eq(#failed5, 1, "unconfigured reports segment failed")

L.setPost(nil)
L.setJson(nil)
L.setEncode(nil)

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

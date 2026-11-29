-- Tests for translate_google.lua
-- Run: luajit tests/test_google.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

local G = require("translate_google")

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

-- language codes -----------------------------------------------------------
eq(G.languageCode("zh-Hant"), "zh-TW", "zh-Hant -> zh-TW")
eq(G.languageCode("zh-Hans"), "zh-CN", "zh-Hans -> zh-CN")
eq(G.languageCode(""), "auto", "empty -> auto")
eq(G.languageCode("ja"), "ja", "ja passthrough")

-- compose / split ----------------------------------------------------------
local composed = G.compose({ "one", "two" })
eq(composed, "{{id_0}}one\n\n{{id_1}}two", "compose adds markers")

local parts = G.split("{{id_0}}壹\n\n{{id_1}}貳", 2)
ok(parts ~= nil, "split finds both markers")
eq(parts and parts[1], "壹", "split first")
eq(parts and parts[2], "貳", "split second")

eq(G.split("missing markers", 2), nil, "split fails without markers")
eq(G.split("{{id_0}}only", 2), nil, "split fails when one marker missing")
local spaced = G.split("{{ id_0 }}A\n{{ id_1 }}B", 2)
eq(spaced and spaced[1], "A", "split tolerates spaces in marker")

-- batching ----------------------------------------------------------------
local many = {}
for i = 1, 45 do many[i] = ("s%03d"):format(i) end
local batches = G.batches(many)
eq(#batches, 3, "45 items -> 3 batches")
eq(#batches[1], G.BATCH, "first batch full")
eq(#batches[3], 45 - 2 * G.BATCH, "last batch partial")

local long = { string.rep("x", 1000), string.rep("y", 1000) }
eq(#G.batches(long), 2, "chars limit splits batch")

-- http stub ---------------------------------------------------------------
G.setJson(function(s) return assert(load("return " .. s))() end)

local calls = 0
G.setGet(function(url)
    calls = calls + 1
    ok(url:find("query.target_language=zh%-TW") ~= nil, "url carries target")
    ok(url:find("params.client=gtx", 1, true) ~= nil, "url carries client")
    ok(url:find("key=AIza", 1, true) ~= nil, "url carries public key")
    return '{translation="{{id_0}}A\\n\\n{{id_1}}B"}'
end)

local map = G.translateListSync({ "one", "two" }, "zh-Hant")
eq(calls, 1, "single request for two items")
eq(map and map["one"], "A", "maps first")
eq(map and map["two"], "B", "maps second")

-- bad payload then bisect -------------------------------------------------
local attempt = 0
G.setGet(function()
    attempt = attempt + 1
    if attempt == 1 then return '{translation="no markers"}' end
    return '{translation="{{id_0}}OK"}'
end)
local map2 = G.translateListSync({ "solo" }, "zh-Hant")
eq(map2 and map2["solo"], "OK", "retries then succeeds")
eq(attempt, 2, "retried once")

-- total failure -----------------------------------------------------------
G.setGet(function() return nil, "down" end)
local map3, err3, failed3 = G.translateListSync({ "a", "b" }, "zh-Hant")
ok(type(map3) == "table", "returns a map on failure")
eq(next(map3), nil, "empty map on failure")
eq(#failed3, 2, "both segments reported failed")
ok(err3 == nil, "no fatal error")

G.setGet(nil)
G.setJson(nil)

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

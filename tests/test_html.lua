-- Tests for translate_html.lua cache-only mode
-- Run: luajit tests/test_html.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

local api_calls = 0
local last_missing = nil
local cache = { a = "A" }

package.preload["translate_edge"] = function()
    return {
        texts = function(_html) return { "a", "b" } end,
        cacheLoad = function(_path) return cache end,
        cacheAppend = function(_path, map, _texts)
            for k, v in pairs(map) do cache[k] = v end
        end,
        translateListSync = function(missing, _target)
            api_calls = api_calls + 1
            last_missing = missing
            local map = {}
            for _i, text in ipairs(missing) do map[text] = text:upper() .. "!" end
            return map
        end,
        rewrite = function(_html, lookup)
            return (lookup.a or "?") .. "|" .. (lookup.b or "?"), 2
        end,
    }
end

local Html = require("translate_html")

local passed, failed = 0, 0
local function eq(got, want, name)
    if got == want then passed = passed + 1
    else failed = failed + 1
        print(("FAIL: %s\n  got  %s\n  want %s"):format(name, tostring(got), tostring(want)))
    end
end

-- 離線：缺一段就唔改寫、亦唔打 API
cache = { a = "A" }
api_calls = 0
local out, _n, err = Html.translate("<p>x</p>", "zh-Hant", "cache", true)
eq(out, nil, "cache-only refuses partial cache")
eq(err, "no-cache", "cache-only reports no-cache")
eq(api_calls, 0, "cache-only never calls the API")

-- 離線：全部命中可以完成
cache = { a = "A", b = "B" }
api_calls = 0
local out2 = Html.translate("<p>x</p>", "zh-Hant", "cache", true)
eq(out2, "A|B", "cache-only applies a complete cache")
eq(api_calls, 0, "complete cache needs no API")

-- 有網：只將缺少嘅段落送去翻譯
cache = { a = "A" }
api_calls = 0
local out3, _n3, failed3 = Html.translate("<p>x</p>", "zh-Hant", "cache", false)
eq(api_calls, 1, "online path calls the API once")
eq(last_missing and #last_missing, 1, "only the missing segment is sent")
eq(out3, "A|B!", "rewrite sees fetched translation")
eq(failed3, 0, "no failed segments")

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

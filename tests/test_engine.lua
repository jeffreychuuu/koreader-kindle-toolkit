-- Tests for translate_engine.lua (fallback between Edge and Google)
-- Run: luajit tests/test_engine.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

-- 用假引擎取代真實模組，避免任何網絡
local edge_state = { mode = "ok", calls = 0 }
local google_state = { mode = "ok", calls = 0 }

package.preload["translate_edge"] = function()
    return {
        translateListSync = function(texts, _target, _source)
            edge_state.calls = edge_state.calls + 1
            if edge_state.mode == "ok" then
                local map = {}
                for _i, t in ipairs(texts) do map[t] = "E:" .. t end
                return map
            elseif edge_state.mode == "partial" then
                local map, failed = {}, {}
                for i, t in ipairs(texts) do
                    if i % 2 == 1 then map[t] = "E:" .. t else failed[#failed + 1] = { text = t } end
                end
                return map, nil, failed
            end
            local failed = {}
            for _i, t in ipairs(texts) do failed[#failed + 1] = { text = t } end
            return {}, nil, failed
        end,
    }
end

package.preload["translate_google"] = function()
    return {
        translateListSync = function(texts, _target, _source)
            google_state.calls = google_state.calls + 1
            if google_state.mode == "ok" then
                local map = {}
                for _i, t in ipairs(texts) do map[t] = "G:" .. t end
                return map
            end
            local failed = {}
            for _i, t in ipairs(texts) do failed[#failed + 1] = { text = t } end
            return {}, nil, failed
        end,
    }
end

local Engine = require("translate_engine")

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

local function reset()
    Engine.reset()
    edge_state.mode, google_state.mode = "ok", "ok"
    edge_state.calls, google_state.calls = 0, 0
end

-- 主引擎成功：不應呼叫備用
reset()
local map, _err, fails, info = Engine.translateListSync({ "a", "b" }, "zh-Hant", nil, { engine = "edge" })
eq(map and map["a"], "E:a", "edge primary used")
eq(google_state.calls, 0, "google not called when edge works")
eq(#fails, 0, "no failures")
eq(info.fallback, nil, "no fallback flag")

-- 主引擎全失敗：備用補上
reset()
edge_state.mode = "fail"
local map2, _e2, fails2, info2 = Engine.translateListSync({ "a", "b" }, "zh-Hant", nil, { engine = "edge" })
eq(map2 and map2["a"], "G:a", "google fills in for failed segments")
eq(#fails2, 0, "nothing left failed")
eq(info2.fallback, "google", "fallback reported")

-- 部分失敗：只補失敗的那些
reset()
edge_state.mode = "partial"
local map3, _e3, fails3, info3 = Engine.translateListSync({ "a", "b" }, "zh-Hant", nil, { engine = "edge" })
eq(map3 and map3["a"], "E:a", "edge keeps its own result")
eq(map3 and map3["b"], "G:b", "google only for the failed one")
eq(#fails3, 0, "no leftovers")
eq(info3.fallback, "google", "fallback reported for partial")

-- 冷卻：主引擎失敗後，下一次直接改用備用
reset()
edge_state.mode = "fail"
Engine.translateListSync({ "a" }, "zh-Hant", nil, { engine = "edge" })
eq(Engine.isDown("edge"), true, "failed engine marked down")
edge_state.calls, google_state.calls = 0, 0
local map4 = Engine.translateListSync({ "b" }, "zh-Hant", nil, { engine = "edge" })
eq(map4 and map4["b"], "G:b", "down engine skipped")
eq(edge_state.calls, 0, "edge not called while down")

-- 兩個都失敗：保留原狀態、回報失敗
reset()
edge_state.mode, google_state.mode = "fail", "fail"
local map5, _e5, fails5 = Engine.translateListSync({ "a" }, "zh-Hant", nil, { engine = "edge" })
eq(next(map5), nil, "no translations when both fail")
eq(#fails5, 1, "segment reported failed")

-- 選 google 時以 google 為主
reset()
local map6 = Engine.translateListSync({ "a" }, "zh-Hant", nil, { engine = "google" })
eq(map6 and map6["a"], "G:a", "google primary used")
eq(edge_state.calls, 0, "edge untouched")

-- 未知引擎退回 edge
reset()
local map7 = Engine.translateListSync({ "a" }, "zh-Hant", nil, { engine = "nonsense" })
eq(map7 and map7["a"], "E:a", "unknown engine falls back to edge")

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

-- Tests for translate_engine.lua (LLM primary, optional Edge fallback)
-- Run: luajit tests/test_engine.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

local edge_state = { mode = "ok", calls = 0 }
local llm_state = { mode = "ok", calls = 0 }

package.preload["translate_edge"] = function()
    return {
        translateListSync = function(texts, _target, _source)
            edge_state.calls = edge_state.calls + 1
            if edge_state.mode == "ok" then
                local map = {}
                for _i, t in ipairs(texts) do map[t] = "E:" .. t end
                return map
            end
            local failed = {}
            for _i, t in ipairs(texts) do failed[#failed + 1] = { text = t } end
            return {}, nil, failed
        end,
    }
end

package.preload["translate_llm"] = function()
    return {
        translateListSync = function(texts, _target, _source, _cfg)
            llm_state.calls = llm_state.calls + 1
            if llm_state.mode == "ok" then
                local map = {}
                for _i, t in ipairs(texts) do map[t] = "L:" .. t end
                return map
            elseif llm_state.mode == "partial" then
                local map, failed = {}, {}
                for i, t in ipairs(texts) do
                    if i % 2 == 1 then map[t] = "L:" .. t else failed[#failed + 1] = { text = t } end
                end
                return map, nil, failed
            end
            local failed = {}
            for _i, t in ipairs(texts) do failed[#failed + 1] = { text = t } end
            return {}, "llm down", failed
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
    edge_state.mode, llm_state.mode = "ok", "ok"
    edge_state.calls, llm_state.calls = 0, 0
end

-- LLM 主引擎成功：不應呼叫 Edge
reset()
local map = Engine.translateListSync({ "a", "b" }, "zh-Hant", nil, { engine = "llm", llm_fallback_edge = 1 })
eq(map and map["a"], "L:a", "llm primary used")
eq(edge_state.calls, 0, "edge untouched when llm works")

-- 部分失敗：只補失敗段落
reset()
llm_state.mode = "partial"
local map2, _e2, fails2, info2 = Engine.translateListSync({ "a", "b" }, "zh-Hant", nil, { engine = "llm", llm_fallback_edge = 1 })
eq(map2 and map2["a"], "L:a", "llm keeps its own result")
eq(map2 and map2["b"], "E:b", "edge fills the failed one")
eq(#fails2, 0, "no leftovers after fallback")
eq(info2.fallback, "edge", "fallback reported")

-- 全失敗：整批交 Edge，LLM 冷卻
reset()
llm_state.mode = "fail"
local map3, _e3, fails3, info3 = Engine.translateListSync({ "a", "b" }, "zh-Hant", nil, { engine = "llm", llm_fallback_edge = 1 })
eq(map3 and map3["a"], "E:a", "edge takes over the whole batch")
eq(#fails3, 0, "nothing failed")
eq(info3.fallback, "edge", "full fallback reported")
eq(Engine.isDown("llm"), true, "failed llm marked down")
llm_state.calls = 0
Engine.translateListSync({ "c" }, "zh-Hant", nil, { engine = "llm", llm_fallback_edge = 1 })
eq(llm_state.calls, 0, "llm skipped while down")

-- 用戶關閉 fallback：失敗段落保留原文
reset()
llm_state.mode = "fail"
local map4, _e4, fails4, info4 = Engine.translateListSync({ "a" }, "zh-Hant", nil, { engine = "llm", llm_fallback_edge = 0 })
eq(next(map4), nil, "no translation when fallback disabled")
eq(#fails4, 1, "segment reported failed")
eq(info4.fallback, nil, "no fallback reported")
eq(edge_state.calls, 0, "edge never called when fallback disabled")

-- Edge 主引擎失敗：不應花錢叫 LLM
reset()
edge_state.mode = "fail"
local map5, _e5, fails5 = Engine.translateListSync({ "a" }, "zh-Hant", nil, { engine = "edge", llm_fallback_edge = 1 })
eq(next(map5), nil, "edge failure stays failed")
eq(#fails5, 1, "no silent llm cost")
eq(llm_state.calls, 0, "llm untouched from edge path")

-- 未知引擎退回 Edge
reset()
local map6 = Engine.translateListSync({ "a" }, "zh-Hant", nil, { engine = "nonsense" })
eq(map6 and map6["a"], "E:a", "unknown engine falls back to edge")

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

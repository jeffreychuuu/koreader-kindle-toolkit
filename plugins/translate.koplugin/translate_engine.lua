--[[--
Engine dispatch for the translate plugin.

`engine` selects the primary translator. Edge is free and fast; LLM gives
better prose. Only the LLM path has a fallback: segments it fails are retried
on Edge, and an LLM that fails outright is skipped for ten minutes so the next
run does not wait for it again. Edge failures never call the LLM, so a network
hiccup cannot quietly spend API credit.

Both engines expose the same contract:

    translateListSync(texts, target, source, cfg) -> map, err, failed
]]--

local Edge = require("translate_edge")
local LLM = require("translate_llm")

local Engine = {}

local COOLDOWN_SECONDS = 600
local DOWN = {}   -- engine -> os.time()

function Engine.modules()
    return { edge = Edge, llm = LLM }
end

function Engine.reset()
    for k in pairs(DOWN) do DOWN[k] = nil end
end

function Engine.isDown(name, now)
    local at = DOWN[name]
    if not at then return false end
    if ((now or os.time()) - at) >= COOLDOWN_SECONDS then
        DOWN[name] = nil
        return false
    end
    return true
end

local function run(name, texts, target, source, cfg)
    local module = Engine.modules()[name]
    if not module then return nil, "unknown engine", nil end
    return module.translateListSync(texts, target, source, cfg)
end

-- 回傳 map, err, failed, info
-- info.fallback = 實際補上的引擎名稱（沒有 fallback 則為 nil）
function Engine.translateListSync(texts, target, source, cfg)
    cfg = cfg or {}
    local primary = cfg.engine == "llm" and "llm" or "edge"

    -- 只有 LLM 有備援，而且用戶可以關掉
    local secondary
    if primary == "llm" and tonumber(cfg.llm_fallback_edge or 1) == 1 then
        secondary = "edge"
    end

    -- 主引擎冷卻中就直接用備用（Edge 沒有備用）
    if secondary and Engine.isDown(primary) and not Engine.isDown(secondary) then
        primary, secondary = secondary, nil
    end

    local map, err, failed = run(primary, texts, target, source, cfg)
    failed = failed or {}
    map = map or {}
    local total = #texts
    if total > 0 and #failed >= total then DOWN[primary] = os.time() end

    local fallback
    if #failed > 0 and secondary and not Engine.isDown(secondary) then
        local retry = {}
        for _i, item in ipairs(failed) do retry[#retry + 1] = item.text end
        local map2, _err2, failed2 = run(secondary, retry, target, source, cfg)
        if map2 then
            for text, translated in pairs(map2) do map[text] = translated end
            fallback = secondary
            failed = failed2 or {}
        else
            DOWN[secondary] = os.time()
        end
    end

    return map, err, failed, { fallback = fallback }
end

return Engine

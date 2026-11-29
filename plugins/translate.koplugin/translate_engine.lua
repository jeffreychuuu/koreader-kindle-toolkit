--[[--
Engine dispatch for the translate plugin.

`engine` selects the primary translator (Edge or Google). If some segments fail
there, only those are retried with the other engine, so a segment is lost only
when both refuse. An engine that fails outright is skipped for a while so the
next run does not pay the same latency again.

Both engines expose the same contract:

    translateListSync(texts, target, source) -> map, err, failed
]]--

local Edge = require("translate_edge")
local Google = require("translate_google")

local Engine = {}

local COOLDOWN_SECONDS = 600
local DOWN = {}   -- engine -> os.time()

function Engine.modules()
    return { edge = Edge, google = Google }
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

local function other(name)
    return name == "google" and "edge" or "google"
end

local function run(name, texts, target, source)
    local module = Engine.modules()[name]
    if not module then return nil, "unknown engine", nil end
    local map, err, failed = module.translateListSync(texts, target, source)
    return map, err, failed
end

-- 回傳 map, err, failed, info
-- info.fallback = 實際補上的引擎名稱（沒有 fallback 則為 nil）
function Engine.translateListSync(texts, target, source, cfg)
    local primary = (cfg and cfg.engine) or "edge"
    if not Engine.modules()[primary] then primary = "edge" end
    local secondary = other(primary)

    -- 主引擎冷卻中就直接用備用
    if Engine.isDown(primary) and not Engine.isDown(secondary) then
        primary, secondary = secondary, primary
    end

    local map, err, failed = run(primary, texts, target, source)
    failed = failed or {}
    map = map or {}
    local total = #texts
    local hard_failure = (total > 0 and #failed >= total)
    if hard_failure then DOWN[primary] = os.time() end

    local fallback
    if #failed > 0 and secondary and not Engine.isDown(secondary) then
        local retry = {}
        for _i, item in ipairs(failed) do retry[#retry + 1] = item.text end
        local map2, _err2, failed2 = run(secondary, retry, target, source)
        if map2 then
            for text, translated in pairs(map2) do map[text] = translated end
            fallback = secondary
            local still = {}
            for _i, item in ipairs(failed2 or {}) do still[#still + 1] = item end
            failed = still
        else
            DOWN[secondary] = os.time()
        end
    end

    return map, err, failed, { fallback = fallback }
end

return Engine

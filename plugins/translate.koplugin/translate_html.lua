--[[--
One HTML chunk: translate every text node and keep the markup intact.

Depends on translate.lua (Edge engine, batching, caches) and convert.lua (script
detection). No UI, no file-system layout knowledge.
]]--

local Trans = require("translate_edge")
local Engine = require("translate_engine")
local Conv = require("translate_convert")

local Html = {}

-- 一段 HTML 是否含有足夠中文字
function Html.isChinese(html)
    if type(html) ~= "string" then return false end
    local sc, tc = Conv.scriptCounts(html:sub(1, 4000))
    if not sc or not tc then return false end
    return (sc + tc) > 10
end

-- 翻譯一段 HTML，回傳 out, 段數, 失敗段數（0 表示全部成功）
function Html.translate(html, target, cache_file, cfg)
    local texts = Trans.texts(html)
    if #texts == 0 then return html, 0, 0 end

    local lookup = Trans.cacheLoad(cache_file)
    local missing, seen = {}, {}
    for _i, text in ipairs(texts) do
        if not lookup[text] and not seen[text] then
            seen[text] = true
            missing[#missing + 1] = text
        end
    end

    local failed = 0
    if #missing > 0 then
        local map, _err, failures, info = Engine.translateListSync(missing, target, nil, cfg)
        if info and info.fallback then
            require("translate_dbg").write("engine fallback: %s", tostring(info.fallback))
        end
        if map then
            Trans.cacheAppend(cache_file, map, missing)
            for k, v in pairs(map) do lookup[k] = v end
        end
        failed = (failures and #failures) or 0
    end

    local out, n = Trans.rewrite(html, lookup)
    -- 完全譯唔到（例如離線）才算失敗；部分失敗就照寫，保留原文
    if next(lookup) == nil then return nil, 0, "translate failed" end
    return out, n, failed
end

return Html

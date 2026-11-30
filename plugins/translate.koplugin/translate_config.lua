--[[--
Settings for the translate plugin: file format, language list and stamps.

Kept free of UI and file-system side effects beyond reading/writing
`koreader/translate.cfg`, so it can be unit tested with plain LuaJIT.
]]--

local okStorage, DataStorage = pcall(require, "datastorage")
local data_dir = okStorage and DataStorage:getDataDir() or "."

local C = {}

C.CONFIG = data_dir .. "/translate.cfg"
C.CONFIG_OLD = data_dir .. "/s2t.cfg"

C.DEFAULTS = {
    s2t = 1,
    engine = "edge",
    llm_endpoint = "",
    llm_key = "",
    llm_model = "",
    llm_temperature = 0.2,
    llm_fallback_edge = 1,
    lang = "",
    force_online = 0,
    clean = 1,
    debug = 0,
    auto = 0,
    quotes = 1,
    halfwidth = 0,
    keep_orig = 1,
    bidir = 1,
}

-- 目標語言選單：code -> 顯示名
C.LANGS = {
    { code = "zh-Hant", name = "繁體中文" },
    { code = "zh-Hans", name = "简体中文" },
    { code = "en", name = "English" },
    { code = "ja", name = "日本語" },
    { code = "ko", name = "한국어" },
    { code = "fr", name = "Français" },
    { code = "de", name = "Deutsch" },
    { code = "es", name = "Español" },
    { code = "ru", name = "Русский" },
}

C.LANG_NAME = {}
for _i, item in ipairs(C.LANGS) do C.LANG_NAME[item.code] = item.name end

function C.parseKv(path)
    local out = {}
    local f = io.open(path, "r")
    if not f then return nil end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k and v then out[k] = tonumber(v) or v end
    end
    f:close()
    return out
end

function C.write(cfg)
    local f = io.open(C.CONFIG, "w")
    if not f then return false end
    local lang = type(cfg.lang) == "string" and cfg.lang or ""
    f:write(string.format(
        "# 翻譯 設定\nauto = %d\ns2t = %d\nengine = %s\nlang = %s\nforce_online = %d\nclean = %d\nquotes = %d\nhalfwidth = %d\nkeep_orig = %d\nbidir = %d\ndebug = %d\nllm_endpoint = %s\nllm_key = %s\nllm_model = %s\nllm_temperature = %s\nllm_fallback_edge = %d\n",
        cfg.auto or 0, cfg.s2t or 0, tostring(cfg.engine or "edge"), lang, cfg.force_online or 0,
        cfg.clean or 0, cfg.quotes or 0, cfg.halfwidth or 0, cfg.keep_orig or 0, cfg.bidir or 0, cfg.debug or 0,
        tostring(cfg.llm_endpoint or ""), tostring(cfg.llm_key or ""), tostring(cfg.llm_model or ""),
        tostring(cfg.llm_temperature or 0.2), tonumber(cfg.llm_fallback_edge or 1) or 1))
    f:close()
    return true
end

-- 讀設定；沒有新檔時由舊版 s2t.cfg 遷移一次
function C.read()
    local cfg = {}
    for k, v in pairs(C.DEFAULTS) do cfg[k] = v end
    local got = C.parseKv(C.CONFIG)
    if not got and C.CONFIG_OLD ~= C.CONFIG then
        got = C.parseKv(C.CONFIG_OLD)
        if got then
            for k, v in pairs(got) do if cfg[k] ~= nil then cfg[k] = v end end
            pcall(C.write, cfg)
            return cfg
        end
    end
    if got then
        for k, v in pairs(got) do if cfg[k] ~= nil then cfg[k] = v end end
    end
    return cfg
end

-- 目標語言：新欄位 lang 優先，未設定時沿用舊 s2t（1=繁 2=簡）
function C.targetLang(cfg)
    cfg = cfg or C.DEFAULTS
    local lang = cfg.lang
    if type(lang) == "string" and lang ~= "" then return lang end
    local n = tonumber(cfg.s2t) or 0
    if n == 1 then return "zh-Hant" end
    if n == 2 then return "zh-Hans" end
    return ""
end

function C.setLang(lang)
    local cfg = C.read()
    cfg.lang = lang or ""
    if cfg.lang == "zh-Hant" then cfg.s2t = 1
    elseif cfg.lang == "zh-Hans" then cfg.s2t = 2
    else cfg.s2t = 0 end
    C.write(cfg)
    return cfg
end

-- 影響輸出的所有設定都要入 stamp，否則切換後會誤用舊快取
function C.stampOf(cfg)
    local flags = (tonumber(cfg.s2t) or 0) * 16
        + (tonumber(cfg.quotes) or 0) * 8
        + (tonumber(cfg.halfwidth) or 0) * 4
        + (tonumber(cfg.clean) or 0) * 2
        + (tonumber(cfg.force_online) or 0)
    local h = 0
    local lang = tostring(cfg.lang or "")
    for i = 1, #lang do h = (h * 37 + lang:byte(i)) % 100000 end
    local base = h * 1000 + flags
    local engine = tostring(cfg.engine or "edge")
    if engine == "edge" then return base end
    -- 非預設引擎要令舊快取失效，但不影響 Edge 使用者的既有 stamp
    local eh = 0
    for i = 1, #engine do eh = (eh * 37 + engine:byte(i)) % 1000 end
    return base * 1000 + eh
end

return C

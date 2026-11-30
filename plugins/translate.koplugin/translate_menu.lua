--[[--
Menus for the translate plugin.

The menu items need the plugin instance for their callbacks, so every function
here takes it as `self`; nothing else in this module holds state.
]]--

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local _ = require("gettext")
local T = require("ffi/util").template

local Cfg = require("translate_config")
local Trans = require("translate_edge")

local LANGS = Cfg.LANGS
local LANG_NAME = Cfg.LANG_NAME

local Menu = {}

function Menu.build(self, menu_items)
    local function setToggle(key, on_text, off_text)
        local c = self:readCfg()
        c[key] = tonumber(c[key]) == 1 and 0 or 1
        self:writeCfg(c)
        UIManager:show(InfoMessage:new{
            text = c[key] == 1 and on_text or off_text,
            timeout = 3,
        })
    end

    local function isOn(key)
        return tonumber(self:readCfg()[key]) == 1
    end

    -- 靜默切換：唔彈提示，狀態由選單勾選反映
    local function toggleSilent(key)
        local c = self:readCfg()
        c[key] = tonumber(c[key]) == 1 and 0 or 1
        self:writeCfg(c)
    end

    -- 清除類動作要再確認一次，避免手誤
    local function confirmClear(text, on_ok)
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = text,
            ok_text = _("清除"),
            cancel_text = _("取消"),
            ok_callback = on_ok,
        })
    end

    local convert_item = {
        text = _("翻譯本書（立即）"),
        callback = function()
            local ok, err = pcall(function()
                local cfg = self:readCfg()
                local epub = self:currentEpub()
                local dir = (not epub) and self:currentDir() or nil
                if not epub and not dir then
                    UIManager:show(InfoMessage:new{ text = _("找不到可以轉換的內容，請先開啟本書。"), timeout = 3 })
                    return
                end
                self:startJob(epub and "epub" or "dir", epub or dir, cfg)
            end)
            if not ok then
                logger.warn("translate: convert menu failed:", tostring(err))
                UIManager:show(InfoMessage:new{
                    text = T(_("轉換出錯：%1"), tostring(err)),
                    timeout = 6,
                })
            end
        end,
    }

    local restore_item = {
        text = _("還原本書原文"),
        callback = function()
            local epub = self:currentEpub()
            if epub then
                local n = self:restoreEpubFile(epub)
                if n > 0 then self:reloadCurrent() end
                UIManager:show(InfoMessage:new{ text = T(_("已還原 %1 個檔案，已重新載入。"), n), timeout = 3 })
                return
            end
            local dir = self:currentDir()
            if not dir then
                UIManager:show(InfoMessage:new{ text = _("找不到章節快取。"), timeout = 3 })
                return
            end
            local n = self:restoreDir(dir)
            if n > 0 then self:reloadCurrent() end
            UIManager:show(InfoMessage:new{ text = T(_("已還原 %1 章，已重新載入。"), n), timeout = 3 })
        end,
    }

    local remove_item = {
        text = _("還原原文"),
        callback = function()
            local epub = self:currentEpub()
            if epub then
                local had_orig = lfs.attributes(self:epubPaths(epub).orig, "mode") == "file"
                if had_orig then self:restoreEpubFile(epub) end
                os.remove(self:epubPaths(epub).ctmode)
                self:reloadCurrent()
                UIManager:show(InfoMessage:new{
                    text = had_orig and _("已還原原檔並清除轉換紀錄。")
                        or _("已清除轉換紀錄（沒有備份，內容仍是轉換後的版本）。"),
                    timeout = 4,
                })
                return
            end
            local dir = self:currentDir()
            if not dir then
                UIManager:show(InfoMessage:new{ text = _("找不到章節快取。"), timeout = 3 })
                return
            end
            local n = self:restoreDir(dir)
            self:purgeConvFiles(dir)
            os.remove(dir .. "/" .. MODEFILE)
            self:reloadCurrent()
            UIManager:show(InfoMessage:new{ text = T(_("已還原 %1 章並清除備份。"), n), timeout = 4 })
        end,
    }


    -- 標點設定只適用於中文目標，其他語言不顯示

    -- callback 收到的 inst 不是 TouchMenu（沒有 item_table / closeMenu），
    -- 所以一律透過 ReaderMenu 自己來：關閉 → 找回「翻譯」所在分頁 → 重開 → 展開。
    local function build_settings()
        local items = {
            {
                text = _("自動翻譯"),
                checked_func = function() return isOn("auto") end,
                callback = function()
                    setToggle("auto", _("已開啟自動翻譯。"), _("已關閉自動翻譯。"))
                end,
            },
            {
                text_func = function()
                    local cur = self:targetLang()
                    return cur == "" and _("目標語言：原文")
                        or T(_("目標語言：%1"), LANG_NAME[cur] or cur)
                end,
                sub_item_table_func = function()
                    local langs = {
                        {
                            text = _("原文（不轉換）"), radio = true,
                            checked_func = function() return self:targetLang() == "" end,
                            callback = function() self:setLang("") end,
                        },
                    }
                    for _i, item in ipairs(LANGS) do
                        langs[#langs + 1] = {
                            text = item.name, radio = true,
                            checked_func = function() return self:targetLang() == item.code end,
                            callback = function() self:setLang(item.code) end,
                        }
                    end
                    return langs
                end,
            },
            {
                text_func = function()
                    local cur = self:readCfg().engine or "edge"
                    return T(_("翻譯引擎：%1"), cur == "llm" and "LLM" or _("Edge（免費）"))
                end,
                sub_item_table_func = function()
                    local items = {}
                    for _i, item in ipairs({
                        { code = "edge", name = _("Edge（免費）") },
                        { code = "llm", name = "LLM" },
                    }) do
                        items[#items + 1] = {
                            text = item.name, radio = true,
                            checked_func = function()
                                return (self:readCfg().engine or "edge") == item.code
                            end,
                            callback = function()
                                local c = self:readCfg()
                                c.engine = item.code
                                self:writeCfg(c)
                            end,
                        }
                    end
                    return items
                end,
            },
            {
                text = _("LLM 設定"),
                sub_item_table_func = function()
                    local function current(key)
                        return tostring(self:readCfg()[key] or "")
                    end
                    local function edit(key, title, hint, password, numeric)
                        return {
                            text_func = function()
                                local value = current(key)
                                if password and value ~= "" then value = "******" end
                                return T("%1：%2", title, value ~= "" and value or _("未設定"))
                            end,
                            callback = function()
                                local InputDialog = require("ui/widget/inputdialog")
                                local dialog
                                dialog = InputDialog:new{
                                    title = title,
                                    input = current(key),
                                    input_hint = hint,
                                    text_type = password and "password" or nil,
                                    buttons = {
                                        {
                                            {
                                                text = _("取消"),
                                                id = "close",
                                                callback = function() UIManager:close(dialog) end,
                                            },
                                            {
                                                text = _("儲存"),
                                                is_enter_default = true,
                                                callback = function()
                                                    local text = dialog:getInputText()
                                                    if numeric then text = tonumber(text) or 0.2 end
                                                    local c = self:readCfg()
                                                    c[key] = text
                                                    self:writeCfg(c)
                                                    UIManager:close(dialog)
                                                    UIManager:show(InfoMessage:new{
                                                        text = T(_("已儲存 %1"), title),
                                                        timeout = 2,
                                                    })
                                                end,
                                            },
                                        },
                                    },
                                }
                                UIManager:show(dialog)
                                dialog:onShowKeyboard()
                            end,
                        }
                    end
                    return {
                        edit("llm_endpoint", _("接口地址"), "https://api.example.com/v1", false, false),
                        edit("llm_key", _("API 密鑰"), _("輸入 API 密鑰"), true, false),
                        edit("llm_model", _("模型"), "gpt-4o-mini", false, false),
                        edit("llm_temperature", _("溫度"), "0.2", false, true),
                        {
                            text = _("LLM 失敗時改用 Edge"),
                            checked_func = function()
                                return tonumber(self:readCfg().llm_fallback_edge or 1) == 1
                            end,
                            callback = function()
                                setToggle("llm_fallback_edge",
                                    _("已開啟 LLM → Edge 備援。"),
                                    _("已關閉 LLM → Edge 備援。"))
                            end,
                        },
                        {
                            text = _("接口地址填到 /v1 即可，會自動接上 /chat/completions。API 密鑰以明文存於 translate.cfg。"),
                            enabled_func = function() return false end,
                            callback = function() end,
                        },
                    }
                end,
            },
            {
                text = _("強制線上翻譯（忽略書本標明的語言）"),
                checked_func = function() return isOn("force_online") end,
                callback = function()
                    setToggle("force_online",
                        _("已強制線上翻譯。"),
                        _("已改回依書本語言判斷。"))
                end,
            },
        }
        -- LLM 設定只喺選用 LLM 引擎時出現
        if (self:readCfg().engine or "edge") ~= "llm" then
            for i = #items, 1, -1 do
                if items[i].text == _("LLM 設定") then table.remove(items, i) end
            end
        end
        if Trans.targetScript(self:targetLang()) then
            items[#items + 1] = {
                text = _("標點設定"),
                sub_item_table = {
                    {
                        text = _("轉換標點（引號、省略號、破折號）"),
                        checked_func = function() return isOn("quotes") end,
                        callback = function()
                            setToggle("quotes", _("已開啟標點轉換。"), _("已關閉標點轉換。"))
                        end,
                    },
                    {
                        text = _("半形標點轉全形（中文旁邊）"),
                        checked_func = function() return isOn("halfwidth") end,
                        callback = function()
                            setToggle("halfwidth", _("已開啟半形轉全形。"), _("已關閉半形轉全形。"))
                        end,
                    },
                },
            }
        end
        return items
    end

    local base_items = {
        convert_item,
        restore_item,
        {
            text = _("翻譯設定"),
            sub_item_table_func = build_settings,
        },
        {
            text = _("重新排版本書（立即）"),
            callback = function() self:cleanBookNow() end,
        },
        {
            text = _("排版設定"),
            sub_item_table = {
                {
                    text = _("翻譯時一併重新排版（清理源頭樣式）"),
                    checked_func = function() return isOn("clean") end,
                    callback = function()
                        setToggle("clean", _("翻譯時會一併重新排版。"), _("翻譯時保留原書樣式。"))
                    end,
                },
            },
        },
{
            text = _("快取與備份"),
            sub_item_table = {
                {
                    text = _("保留"),
                    sub_item_table = {
                        {
                            text = _("保留：原文備份"),
                            checked_func = function() return isOn("keep_orig") end,
                            callback = function()
                                toggleSilent("keep_orig")
                            end,
                        },
                        {
                            text = _("保留：其他語言快取"),
                            checked_func = function() return isOn("bidir") end,
                            callback = function()
                                toggleSilent("bidir")
                            end,
                        },
                    },
                },
                {
                    text = _("清除"),
                    sub_item_table_func = function()
                        local items = {}
                        if self:hasOrigBackup() then
                            items[#items + 1] = {
                                text = _("清除：原文備份"),
                                callback = function()
                                    confirmClear(
                                        _("確定清除本書的原文備份（.orig）？清除後將無法還原原文。"),
                                        function() self:clearOrig() end)
                                end,
                            }
                        end
                        for _i, lang in ipairs(self:listCaches()) do
                            items[#items + 1] = {
                                text = T(_("清除：%1 快取"), LANG_NAME[lang] or lang),
                                callback = function()
                                    confirmClear(
                                        T(_("確定清除「%1」的翻譯快取？之後切換到該語言需要重新翻譯。"),
                                            LANG_NAME[lang] or lang),
                                        function() self:clearLang(lang) end)
                                end,
                            }
                        end
                        if #items == 0 then
                            items[1] = {
                                text = _("沒有可清除的項目"),
                                enabled_func = function() return false end,
                                callback = function() end,
                            }
                        end
                        return items
                    end,
                },
            },
        },
{
            text = _("說明"),
            callback = function()
                UIManager:show(InfoMessage:new{
                    text = _("目標語言只改內容，書名與檔名永不轉換。中文書選繁／簡會用內建詞表離線轉換；其他語言用 Edge（免費）或 LLM 線上翻譯，需要聯網。若書本標明的語言有誤，可開啟「強制線上翻譯」，然後按「翻譯本書（立即）」。需要線上翻譯時一定會開啟進度視窗，可按「後台運行」繼續閱讀，或按「取消」中止。「重新排版本書」只清理樣式，不會翻譯。網絡書逐章處理，本地 EPUB 逐檔重寫；原文可保存為 .orig 以便還原。"),
                    timeout = 8,
                })
            end,
        },
    }


    menu_items.translate = {
        text = _("翻譯"),
        sub_item_table = base_items,
    }
end

-- 把「翻譯」放進月讀的閱讀快捷面板（沿用月讀內建的 translate 圖示）

function Menu.hookPanel(self)
    local ok, Panel = pcall(require, "features.ime.panel")
    if not ok or type(Panel) ~= "table" or type(Panel.actions) ~= "function" then return false end
    if Panel._translate_hooked then return true end
    local orig = Panel.actions
    local plugin = self
    Panel.actions = function()
        local list = orig()
        list[#list + 1] = {
            id = "translate_switch",
            title = _("翻譯"),
            icon = "translate",
            scope = "reader",
            active = function() return plugin:targetLang() ~= "" end,
            run = function(ctx)
                -- 快捷面板只做三態循環：原文 → 繁體中文 → 简体中文 → 原文
                local cur = plugin:targetLang()
                local next_lang
                if cur == "" then next_lang = "zh-Hant"
                elseif cur == "zh-Hant" then next_lang = "zh-Hans"
                elseif cur == "zh-Hans" then next_lang = ""
                else next_lang = "zh-Hant" end
                plugin:setLang(next_lang)
                local c = plugin:readCfg()
                local epub = plugin:currentEpub()
                local dir = (not epub) and plugin:currentDir() or nil
                local name = (next_lang == "" and _("原文")) or LANG_NAME[next_lang] or next_lang
                if next_lang ~= "" and (epub or dir) then
                    plugin:startJob(epub and "epub" or "dir", epub or dir, c)
                else
                    UIManager:show(InfoMessage:new{
                        text = T(_("目標語言：%1"), name),
                        timeout = 3,
                    })
                end
            end,
        }
        return list
    end
    Panel._translate_hooked = true
    return true
end


return Menu

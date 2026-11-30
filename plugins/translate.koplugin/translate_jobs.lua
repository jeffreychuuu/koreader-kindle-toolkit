--[[--
Starting translation jobs.

Wraps 月讀's workers so a job shows up in the background task list, optionally
with a progress dialog, and keeps one job per book at a time.

State is module level on purpose: KOReader builds a new plugin instance for
every opened document, but there must still be a single queue entry per book.
]]--

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local _ = require("gettext")
local T = require("ffi/util").template

local Fs = require("translate_fsutil")
local Dbg = require("translate_dbg")

local Jobs = {}

local BUSY = {}         -- key -> task key
local BUSY_SINCE = {}   -- key -> os.time()
local STARTING = {}     -- key -> true（延後啟動中）
local LAST_ZERO = {}    -- key -> os.time()（上次跑完但沒有實際工作）
local DECLINED = {}     -- key -> os.time()（用戶按過取消，暫停自動翻譯）
local DECLINED_SECONDS = 1800

function Jobs.isStarting(key)
    return STARTING[key] == true
end

function Jobs.markStarting(key)
    STARTING[key] = true
end

function Jobs.clearStarting(key)
    STARTING[key] = nil
end

function Jobs.clearBusy(key)
    BUSY[key] = nil
    BUSY_SINCE[key] = nil
end

-- 用戶按「取消」後，一段時間內不再自動彈窗（手動翻譯不受限）
function Jobs.markDeclined(key)
    DECLINED[key] = os.time()
end

function Jobs.isDeclined(key)
    local at = DECLINED[key]
    if not at then return false end
    if (os.time() - at) >= DECLINED_SECONDS then
        DECLINED[key] = nil
        return false
    end
    return true
end

function Jobs.clearDeclined(key)
    if key then DECLINED[key] = nil else
        for k in pairs(DECLINED) do DECLINED[k] = nil end
    end
end

function Jobs.reset()
    for k in pairs(BUSY) do BUSY[k] = nil end
    for k in pairs(BUSY_SINCE) do BUSY_SINCE[k] = nil end
end

-- 需要聯網的操作先確認連線（未連線時 KOReader 會引導開 Wi-Fi）
-- 現時有冇網絡；模組不存在時當作有（桌面測試）
function Jobs.networkConnected()
    local okN, NetworkMgr = pcall(require, "ui/network/manager")
    if not okN or type(NetworkMgr) ~= "table" or type(NetworkMgr.isConnected) ~= "function" then
        return true
    end
    return NetworkMgr:isConnected() == true
end

function Jobs.withNetwork(fn)
    local okN, NetworkMgr = pcall(require, "ui/network/manager")
    if not okN or type(NetworkMgr) ~= "table" then return fn() end
    if NetworkMgr:isConnected() then return fn() end
    Dbg.write("network not connected, asking")
    if NetworkMgr:willRerunWhenConnected(fn) then return end
    return fn()
end

-- 忙碌標記可能因任務被取消／worker 死亡而殘留，先向任務表查證
local function stillRunning(key)
    local task_key = BUSY[key]
    if not task_key then return false end
    local okT, Tasks = pcall(require, "workers.tasks")
    if okT and type(Tasks) == "table" and Tasks.get then
        local okG, task = pcall(Tasks.get, task_key)
        return okG and task ~= nil and task.state ~= "finished"
    end
    return (os.time() - (BUSY_SINCE[key] or 0)) < 600
end

function Jobs.isBusy(key)
    if not BUSY[key] then return false end
    if stillRunning(key) then return true end
    Dbg.write("busy marker was stale, cleared")
    BUSY[key] = nil
    BUSY_SINCE[key] = nil
    return false
end

local function notify(text, timeout)
    UIManager:show(Notification:new{ text = text, timeout = timeout or 4 })
end

function Jobs.run(ctx, kind, path, cfg, quiet, only, offline)
    local busy_key = Fs.key(path)
    if Jobs.isBusy(busy_key) then
        notify(_("這本書已在翻譯中，請稍候。"), 3)
        return
    end

    local online = ctx:needsOnline(kind, path, cfg)
    if kind == "epub" then
        local cur = Fs.readNum(ctx:epubPaths(path).ctmode)
        local want = ctx:stampOf(cfg)
        Dbg.write("manual convert ctmode=%s stamp=%s", tostring(cur), tostring(want))
        if cur == want then
            notify(_("這本書已用相同設定轉換過，毋須重做。若要重譯，請先清除快取。"), 4)
            return
        end
    end

    local okW, Dialog = pcall(require, "workers.ui.task_dialog")
    local okJ, Job = pcall(require, "workers.job")
    if not (okW and okJ) then
        local n, err
        if kind == "epub" then n, err = ctx:convertEpubBlocking(path, cfg, nil, offline)
        else n, err = ctx:convertDirBlocking(path, cfg, nil, nil, offline) end
        if n then ctx:reloadCurrent() end
        UIManager:show(InfoMessage:new{
            text = n and T(_("已轉換 %1。"), n) or T(_("無法翻譯：%1"), tostring(err or "?")),
            timeout = 5,
        })
        return
    end

    local last_notice = 0
    local function notify_progress(count, total)
        if not quiet then return end
        if kind == "dir" then return end  -- 章節書靜默處理，不彈提示
        local now = os.time()
        if now - last_notice < 3 then return end
        last_notice = now
        if total and total > 0 then
            notify(T(_("翻譯中 %1/%2"), tostring(count or 0), tostring(total)), 2)
        else
            notify(T(_("翻譯中 %1"), tostring(count or 0)), 2)
        end
    end

    Dbg.write("runMoonJob kind=%s quiet=%s online=%s", tostring(kind), tostring(quiet), tostring(online))

    local target = ctx:targetLang(cfg)
    local lang_name = require("translate_config").LANG_NAME[target] or target
    local heading = (target ~= "" and lang_name ~= "")
        and T(_("%1 → %2"), ctx:bookTitle(), lang_name)
        or ctx:bookTitle()

    local spec = {
        key = "translate\0" .. kind .. "\0" .. path .. "\0" .. tostring(os.time()),
        kind = "convert",
        label = _("翻譯"),
        title = heading,
        text = online
            and _("使用 Edge（免費）線上翻譯（需聯網），可轉到背景繼續閱讀")
            or _("離線簡繁轉換，可轉到背景繼續閱讀"),
        restartable = false,
        cancellable = true,
        run = function(report, finish)
            report(_("正在轉換…"), 0, 0)
            local job = Job.run(function(progress)
                local function cb(cur, total)
                    pcall(progress, { count = cur, total = total or 0 })
                end
                if kind == "epub" then
                    local n, title = ctx:convertEpubBlocking(path, cfg, cb, offline)
                    if n == nil then return { err = title or "translate failed" } end
                    return { n = n, title = title or "" }
                end
                local n, err = ctx:convertDirBlocking(path, cfg, cb, only, offline)
                if n == nil then return { err = err or "translate failed" } end
                return { n = n, title = "" }
            end, {
                name = "translate.convert",
                kind = "heavy",
                on_progress = function(v)
                    if type(v) == "table" then
                        report(nil, v.count, v.total)
                        notify_progress(v.count, v.total)
                    end
                end,
                on_done = function(res)
                    Dbg.write("job done n=%s err=%s", tostring(res and res.n), tostring(res and res.err))
                    if res and res.err then
                        finish({ ok = false, err = res.err })
                    else
                        finish({ ok = true, n = res and res.n or 0, title = res and res.title or "" })
                    end
                end,
                on_failed = function(err)
                    Dbg.write("job failed: %s", tostring(err))
                    finish({ ok = false, err = err })
                end,
            })
            return { cancel = function() job:cancel() end }
        end,
        on_done = function(result)
            BUSY[busy_key] = nil
            BUSY_SINCE[busy_key] = nil
            if result and result.ok and (result.n or 0) == 0 then
                LAST_ZERO[busy_key] = os.time()
            else
                LAST_ZERO[busy_key] = nil
            end
            if result and result.ok then
                ctx:reloadCurrent()
                if (result.n or 0) == 0 then
                    notify(_("已套用快取版本，已重新載入。"), 3)
                else
                    notify(T(_("已轉換 %1，已重新載入。"), result.n), 3)
                end
            else
                notify(T(_("轉換失敗：%1"), tostring(result and result.err or "?")), 4)
            end
        end,
    }

    if quiet then
        local okT, Tasks = pcall(require, "workers.tasks")
        if okT and type(Tasks) == "table" and Tasks.enqueue then
            local task, why = Tasks.enqueue(spec)
            if task then
                BUSY[busy_key] = spec.key
                BUSY_SINCE[busy_key] = os.time()
            else
                Dbg.write("enqueue failed: %s", tostring(why))
                notify(T(_("無法加入背景工作：%1"), tostring(why)), 4)
            end
            return
        end
    end

    local okE, Tasks = pcall(require, "workers.tasks")
    local okStart, errStart, task, why
    if okE and type(Tasks) == "table" and Tasks.enqueue then
        task, why = Tasks.enqueue(spec)
        Dbg.write("enqueue result=%s", tostring(task and "ok" or tostring(why)))
        if task then
            BUSY[busy_key] = spec.key
            BUSY_SINCE[busy_key] = os.time()
            -- 記住「用戶取消」，否則下一個 tick 又會彈同一個視窗
            local cancel_task = task.cancel
            task.cancel = function()
                Jobs.markDeclined(busy_key)
                Dbg.write("user cancelled, pausing auto-translate: %s", busy_key)
                return cancel_task()
            end
            okStart, errStart = pcall(Dialog.follow, task)
            if task.done then
                Dbg.write("task finished before dialog: ok=%s err=%s", tostring(task.ok), tostring(task.err))
                notify(task.ok and _("翻譯已完成。")
                    or T(_("翻譯失敗：%1"), tostring(task.err or "?")), 6)
            end
        else
            okStart = false
            errStart = why
            notify(T(_("無法開始翻譯：%1"), tostring(why)), 5)
        end
    else
        BUSY[busy_key] = spec.key
        BUSY_SINCE[busy_key] = os.time()
        okStart, errStart = pcall(Dialog.start, spec)
    end

    if not okStart then
        Dbg.write("dialog failed: %s", tostring(errStart))
        UIManager:show(InfoMessage:new{
            text = T(_("無法啟動轉換：%1"), tostring(errStart)),
            timeout = 4,
        })
    end
end

-- 上次是同一個檔案且沒有實際工作 → 短時間內改為靜默，避免彈窗重複
local QUIET_SECONDS = 300

function Jobs.start(ctx, kind, path, cfg, only)
    Dbg.write("Jobs.start kind=%s path=%s only=%s", tostring(kind), tostring(path), tostring(only))
    if ctx:alreadyTargetLang(kind, path, cfg) then
        notify(_("本書語言已與目標語言相同，毋須翻譯。"), 4)
        return
    end
    local key = Fs.key(path)
    local online = ctx:needsOnline(kind, path, cfg)
    -- 冇網絡時唔好召喚連線對話框：直接行快取模式，缺快取就明確報錯
    local offline = online and not Jobs.networkConnected()
    Dbg.write("Jobs.start online=%s offline=%s kind=%s", tostring(online), tostring(offline), tostring(kind))
    -- 章節書的離線簡繁一律靜默（只登記背景工作）；只有 Edge 才開進度視窗
    local quiet = (kind == "dir" and not online)
    local last = LAST_ZERO[key]
    if not quiet and last and (os.time() - last) < QUIET_SECONDS then
        quiet = true
        Dbg.write("recent run had no work, staying quiet: %s", key)
    end

    -- 只有 Edge 需要聯網；章節書離線已是靜默
    local function run() Jobs.run(ctx, kind, path, cfg, quiet, only, offline) end
    if online and not offline then
        Jobs.withNetwork(run)
    else
        run()
    end
end

return Jobs

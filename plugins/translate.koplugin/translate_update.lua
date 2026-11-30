--[[--
In-place plugin updates from GitHub Releases.

A release is identified by its tag (`v0.3.0`). The updater compares that tag
with `version` in _meta.lua, lists the plugin's Lua files from the tag's git
tree, downloads each one from raw.githubusercontent.com, checks that it compiles,
and only then swaps the plugin directory. The old directory is kept as
`translate.koplugin.bak` during the swap so a failure leaves a working plugin.

No zip extraction is involved: Kindle images do not always ship an unzip tool,
and a half-written module is exactly what breaks plugin loading.
]]--

local okHttps, https = pcall(require, "ssl.https")
local okLtn, ltn12 = pcall(require, "ltn12")
local okLfs, lfs = pcall(require, "libs/libkoreader-lfs")

-- 桌面測試冇 libkoreader-lfs：用 POSIX 指令頂上，只影響測試
if not okLfs or type(lfs) ~= "table" then
    local function quote(path)
        return "'" .. tostring(path):gsub("'", "'\\''") .. "'"
    end
    lfs = {
        attributes = function(path, field)
            if field == "mode" and os.execute("test -d " .. quote(path)) == 0 then
                return "directory"
            end
            local file = io.open(path, "rb")
            if file then
                if field == "mode" then file:close(); return "file" end
                if field == "size" then local size = file:seek("end"); file:close(); return size end
                file:close()
            end
            return nil
        end,
        mkdir = function(path) return os.execute("mkdir -p " .. quote(path)) == 0 end,
        rmdir = function(path) return os.execute("rmdir " .. quote(path) .. " 2>/dev/null") == 0 end,
        dir = function(path)
            local handle = io.popen("ls -1A " .. quote(path) .. " 2>/dev/null")
            local names = {}
            if handle then
                for line in handle:lines() do names[#names + 1] = line end
                handle:close()
            end
            local index = 0
            return function()
                index = index + 1
                return names[index]
            end
        end,
    }
    okLfs = true
end

local U = {}

U.REPO = "jeffreychuuu/koreader-kindle-toolkit"
U.PLUGIN = "plugins/translate.koplugin"
U.API_LATEST = "https://api.github.com/repos/" .. U.REPO .. "/releases/latest"
U.RELEASES_ATOM = "https://github.com/" .. U.REPO .. "/releases.atom"
U.TIMEOUT = 30
U.DEV_BRANCH = "main"

-- ── version ─────────────────────────────────────────────

function U.parseVersion(value)
    local major, minor, patch = tostring(value or ""):match("^v?(%d+)%.(%d+)%.(%d+)$")
    if not major then return nil end
    return { tonumber(major), tonumber(minor), tonumber(patch) }
end

function U.newer(latest, current)
    local a = U.parseVersion(latest)
    local b = U.parseVersion(current)
    if not a or not b then return false end
    for i = 1, 3 do
        if a[i] ~= b[i] then return a[i] > b[i] end
    end
    return false
end

-- 目前插件版本：由本檔位置找回 _meta.lua
function U.pluginDir()
    -- 標準安裝位置：<koreader>/plugins/translate.koplugin（絕對路徑）
    local okStorage, DataStorage = pcall(require, "datastorage")
    if okStorage and type(DataStorage) == "table" and type(DataStorage.getDataDir) == "function" then
        local ok, base = pcall(DataStorage.getDataDir, DataStorage)
        if ok and type(base) == "string" and base ~= "" then
            return base .. "/plugins/translate.koplugin"
        end
    end
    local source = debug.getinfo(1, "S").source or ""
    source = source:gsub("^@", "")
    local dir = source:match("^(.*)/[^/]+$")
    if dir and dir:sub(1, 1) ~= "/" then
        local ok, cwd = pcall(function() return lfs.currentdir() end)
        if ok and type(cwd) == "string" then
            dir = cwd .. "/" .. dir
        end
    end
    return dir
end

function U.commitFile(dir)
    return (dir or U.pluginDir()) .. "/commit.txt"
end

-- 已安裝 build 的標示，例如 main@1eda94b 或 v0.3.16
function U.installedRef(dir)
    local file = io.open(U.commitFile(dir), "r")
    if not file then return nil end
    local text = (file:read("*a") or ""):gsub("^%s+", ""):gsub("%s+$", "")
    file:close()
    return text ~= "" and text or nil
end

function U.writeInstalledRef(ref, dir)
    if type(ref) ~= "string" or ref == "" then return false end
    local file = io.open(U.commitFile(dir), "w")
    if not file then return false end
    file:write(ref, "\n")
    file:close()
    return true
end

function U.currentVersion()
    local dir = U.pluginDir()
    if dir then
        local file = io.open(dir .. "/_meta.lua", "r")
        if file then
            local text = file:read("*a") or ""
            file:close()
            local version = text:match('version%s*=%s*"([^"]+)"')
            if version and version ~= "" then return version end
        end
    end
    -- 後備：KOReader 已載入的 _meta
    local ok, meta = pcall(require, "_meta")
    if ok and type(meta) == "table" and meta.version then return meta.version end
    return nil
end

-- ── json / http ─────────────────────────────────────────

local function decodeJSON(body)
    local okJson, JSON = pcall(require, "json")
    if okJson and JSON and JSON.decode then
        local ok, res = pcall(JSON.decode, body)
        if ok then return res end
    end
    local okUtils, utils = pcall(require, "utils.json")
    if okUtils and utils and utils.decode then
        local ok, res = pcall(utils.decode, body)
        if ok then return res end
    end
    return nil
end

U._json = decodeJSON

function U.setJson(fn) U._json = fn or decodeJSON end

local function defaultGet(url)
    if not okHttps or not okLtn then return nil, "no https support" end
    pcall(function() https.TIMEOUT = U.TIMEOUT end)
    local sink = {}
    local ok, code = https.request{
        url = url,
        method = "GET",
        headers = {
            ["Accept"] = "application/vnd.github+json",
            ["User-Agent"] = "koreader-translate-updater",
        },
        sink = ltn12.sink.table(sink),
    }
    if not ok then return nil, tostring(code) end
    if tonumber(code) ~= 200 then return nil, "HTTP " .. tostring(code) end
    return table.concat(sink)
end

U._get = defaultGet

function U.setGet(fn) U._get = fn or defaultGet end

-- ── release / tree ──────────────────────────────────────

function U.parseRelease(body)
    local payload = U._json(body)
    if type(payload) ~= "table" then return nil end
    local tag = payload.tag_name
    if type(tag) ~= "string" or tag == "" then return nil end
    return {
        tag = tag,
        name = payload.name,
        notes = payload.body,
        url = payload.html_url,
    }
end

function U.treeUrl(tag)
    return "https://api.github.com/repos/" .. U.REPO .. "/git/trees/" .. tostring(tag) .. "?recursive=1"
end

function U.rawUrl(tag, name)
    return "https://raw.githubusercontent.com/" .. U.REPO .. "/" .. tostring(tag)
        .. "/" .. U.PLUGIN .. "/" .. tostring(name)
end

-- 只接受插件根目錄的 .lua，拒絕子目錄與路徑穿越
function U.parseTree(body)
    local payload = U._json(body)
    if type(payload) ~= "table" or type(payload.tree) ~= "table" then return nil end
    local prefix = U.PLUGIN .. "/"
    local seen, out = {}, {}
    for _i, entry in ipairs(payload.tree) do
        local path = entry and entry.path
        if type(path) == "string" and path:sub(1, #prefix) == prefix then
            local name = path:sub(#prefix + 1)
            if name:match("^[%w_%-%.]+%.lua$") and name:sub(1, 1) ~= "." and not seen[name] then
                seen[name] = true
                out[#out + 1] = name
            end
        end
    end
    table.sort(out)
    if #out == 0 then return nil end
    return out
end

-- 回傳 {tag=..., notes=...}, err
function U.latest()
    local body, err = U._get(U.API_LATEST)
    if body then
        local release = U.parseRelease(body)
        if release then return release end
    end
    -- API 限流（403）→ 用 Atom feed，無配額
    local feed = U._get(U.RELEASES_ATOM)
    if feed then
        local release = U.parseReleaseAtom(feed)
        if release then return release end
    end
    return nil, err or "network error"
end

-- 回傳 files, err
function U.files(ref)
    -- 首選 files.txt：唔用 API，亦唔怕 rate limit
    local manifest = U._get(U.manifestUrl(ref))
    if manifest then
        local files = U.parseManifest(manifest)
        if files then return files end
    end
    -- 舊 release 冇 manifest → 才查 git tree
    local body, err = U._get(U.treeUrl(ref))
    if not body then return nil, err or "network error" end
    local files = U.parseTree(body)
    if not files then return nil, "release 內找不到插件檔案" end
    return files
end

-- ── Atom feed（無 API 配額）─────────────────────────────

function U.commitsAtomUrl(branch)
    return "https://github.com/" .. U.REPO .. "/commits/" .. tostring(branch or U.DEV_BRANCH) .. ".atom"
end

local function unescapeXml(text)
    return (text or "")
        :gsub("&lt;", "<"):gsub("&gt;", ">")
        :gsub("&quot;", '"'):gsub("&apos;", "'"):gsub("&amp;", "&")
end

-- releases.atom → 第一個 release tag
function U.parseReleaseAtom(xml)
    if type(xml) ~= "string" then return nil end
    local entry = xml:match("<entry>(.-)</entry>")
    local tag = entry and entry:match("releases/tag/([^\"<]+)")
    if not tag or tag == "" then return nil end
    local title = entry:match("<title>(.-)</title>")
    return { tag = tag, name = unescapeXml(title), notes = nil }
end

-- commits/<branch>.atom → 第一個 commit
function U.parseCommitAtom(xml)
    if type(xml) ~= "string" then return nil end
    local entry = xml:match("<entry>(.-)</entry>") or xml
    local sha = entry:match("ommit/([0-9a-f]+)") or entry:match("([0-9a-f]{40})")
    if not sha or #sha < 7 then return nil end
    local title = unescapeXml(entry:match("<title>(.-)</title>") or "")
        :gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s*\n%s*", " ")
    return {
        sha = sha,
        short = sha:sub(1, 7),
        message = title,
    }
end

-- manifest：release 內 plugins/translate.koplugin/files.txt
function U.manifestUrl(ref)
    return "https://raw.githubusercontent.com/" .. U.REPO .. "/" .. tostring(ref)
        .. "/" .. U.PLUGIN .. "/files.txt"
end

-- jsDelivr 鏡像（raw 被 403／限流時後備）
function U.cdnUrl(ref, name)
    return "https://cdn.jsdelivr.net/gh/" .. U.REPO .. "@" .. tostring(ref)
        .. "/" .. U.PLUGIN .. "/" .. tostring(name)
end

function U.parseManifest(text)
    if type(text) ~= "string" then return nil end
    local seen, out = {}, {}
    for line in text:gmatch("[^\r\n]+") do
        local name = line:gsub("^%s+", ""):gsub("%s+$", "")
        if name:match("^[%w_%-%.]+%.lua$") and name:sub(1, 1) ~= "." and not seen[name] then
            seen[name] = true
            out[#out + 1] = name
        end
    end
    table.sort(out)
    if #out == 0 then return nil end
    return out
end

-- 開發版：分支最新 commit（唔需要 release / bump version）
function U.commitUrl(branch)
    return "https://api.github.com/repos/" .. U.REPO .. "/commits/" .. tostring(branch or U.DEV_BRANCH)
end

function U.parseCommit(body)
    local payload = U._json(body)
    if type(payload) ~= "table" then return nil end
    local sha = payload.sha
    if type(sha) ~= "string" or #sha < 7 then return nil end
    local message = ""
    if type(payload.commit) == "table" and type(payload.commit.message) == "string" then
        message = payload.commit.message:match("^[^\n]*") or ""
    elseif type(payload.message) == "string" then
        message = payload.message:match("^[^\n]*") or ""
    end
    return { sha = sha, short = sha:sub(1, 7), message = message }
end

-- 回傳 {sha, short, message}, err
function U.devHead(branch)
    branch = branch or U.DEV_BRANCH
    local body, err = U._get(U.commitUrl(branch))
    if body then
        local head = U.parseCommit(body)
        if head then return head end
    end
    local feed = U._get(U.commitsAtomUrl(branch))
    if feed then
        local head = U.parseCommitAtom(feed)
        if head then return head end
    end
    return nil, err or "network error"
end

-- ── install ─────────────────────────────────────────────

local function removeDir(path)
    local ok, iter, name = pcall(lfs.dir, path)
    if not ok then return end
    for entry in iter, name do
        if entry ~= "." and entry ~= ".." then
            local child = path .. "/" .. entry
            if lfs.attributes(child, "mode") == "directory" then
                removeDir(child)
            else
                os.remove(child)
            end
        end
    end
    pcall(lfs.rmdir, path)
end

local function writeFile(path, text)
    local file = io.open(path, "wb")
    if not file then return false end
    file:write(text)
    file:close()
    return true
end

local function safeName(name)
    return type(name) == "string" and name:match("^[%w_%-%.]+%.lua$") ~= nil
        and name:sub(1, 1) ~= "."
end

-- 下載全部檔案到 <plugin>.new，逐檔編譯驗證，成功才換入
-- 回傳 true 或 nil, err
function U.install(tag, files, plugin_dir)
    if type(files) ~= "table" or #files == 0 then return nil, "沒有可下載的檔案" end
    plugin_dir = plugin_dir or U.pluginDir()
    if not plugin_dir then return nil, "找不到插件目錄" end

    local temp = plugin_dir .. ".new"
    local backup = plugin_dir .. ".bak"
    removeDir(temp)
    pcall(lfs.mkdir, temp)
    if lfs.attributes(temp, "mode") ~= "directory" then
        return nil, "無法建立暫存目錄"
    end

    for _i, name in ipairs(files) do
        if not safeName(name) then
            removeDir(temp)
            return nil, "不安全的檔名：" .. tostring(name)
        end
        local body, err = U._get(U.rawUrl(tag, name))
        if not body then
            -- raw.githubusercontent 被限流時改用 jsDelivr
            body, err = U._get(U.cdnUrl(tag, name))
        end
        if not body then
            removeDir(temp)
            return nil, name .. "：" .. tostring(err)
        end
        if not writeFile(temp .. "/" .. name, body) then
            removeDir(temp)
            return nil, "無法寫入 " .. name
        end
        local loader = loadstring or load
        local chunk, compile_err = loader(body, "@" .. name)
        if not chunk then
            removeDir(temp)
            return nil, name .. " 編譯失敗：" .. tostring(compile_err)
        end
    end

    -- os.rename 失敗時回傳 nil, err（唔會 throw），一定要檢查回傳值
    local function rename(from, to)
        local ok, err = os.rename(from, to)
        if ok then return true end
        return nil, tostring(err or "rename failed")
    end

    removeDir(backup)
    local ok_backup, backup_err = rename(plugin_dir, backup)
    if not ok_backup then
        removeDir(temp)
        return nil, "無法備份舊版：" .. backup_err
    end
    local ok_swap, swap_err = rename(temp, plugin_dir)
    if not ok_swap then
        rename(backup, plugin_dir)
        removeDir(temp)
        return nil, "無法換入新版：" .. swap_err
    end
    -- 新目錄最起碼要有 main.lua；否則即刻還原
    if lfs.attributes(plugin_dir .. "/main.lua", "mode") ~= "file" then
        removeDir(plugin_dir)
        rename(backup, plugin_dir)
        return nil, "新版檔案不完整，已還原舊版"
    end
    -- 保留 .bak：新版「編譯得過」唔代表載入得過；
    -- 下次更新會先刪舊 .bak，再建立新備份。
    return true
end

return U

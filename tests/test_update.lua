-- Tests for translate_update.lua
-- Run: luajit tests/test_update.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

local U = require("translate_update")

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

-- version parsing / comparison
local a = U.parseVersion("v0.3.1")
eq(a and a[1], 0, "parse major")
eq(a and a[2], 3, "parse minor")
eq(a and a[3], 1, "parse patch")
local plain = U.parseVersion("0.2.6")
local prefixed = U.parseVersion("v0.2.6")
ok(plain and prefixed and plain[1] == prefixed[1] and plain[2] == prefixed[2] and plain[3] == prefixed[3],
    "v prefix ignored")
eq(U.parseVersion("nonsense"), nil, "invalid version")
eq(U.newer("v0.3.1", "0.3.0"), true, "patch newer")
eq(U.newer("v0.4.0", "0.3.9"), true, "minor newer")
eq(U.newer("v1.0.0", "0.9.9"), true, "major newer")
eq(U.newer("v0.3.0", "0.3.0"), false, "same is not newer")
eq(U.newer("v0.2.9", "0.3.0"), false, "older is not newer")

-- release payload
U.setJson(function(s) return assert(load("return " .. s))() end)
local release = U.parseRelease('{tag_name="v0.4.2", name="0.4.2", body="notes"}')
eq(release and release.tag, "v0.4.2", "release tag")
eq(release and release.notes, "notes", "release notes")
eq(U.parseRelease('{tag_name=""}'), nil, "empty tag rejected")
eq(U.parseRelease("not json"), nil, "bad json rejected")

-- tree parsing
local tree = U.parseTree('{tree={{path="plugins/translate.koplugin/main.lua"},{path="plugins/translate.koplugin/_meta.lua"},{path="README.md"},{path="plugins/translate.koplugin/sub/x.lua"}}}')
ok(tree ~= nil, "tree parsed")
eq(tree and #tree, 2, "only plugin lua files kept")
eq(tree and tree[1], "_meta.lua", "meta first (sorted)")
eq(tree and tree[2], "main.lua", "main second")

-- urls
eq(U.rawUrl("v0.4.2", "main.lua"),
    "https://raw.githubusercontent.com/" .. U.REPO .. "/v0.4.2/plugins/translate.koplugin/main.lua",
    "raw url")
eq(U.treeUrl("v0.4.2"),
    "https://api.github.com/repos/" .. U.REPO .. "/git/trees/v0.4.2?recursive=1",
    "tree url")

-- dev channel (commit SHA)
eq(U.commitUrl("main"),
    "https://api.github.com/repos/" .. U.REPO .. "/commits/main",
    "commit url")
local head = U.parseCommit('{sha="abcdef1234567890", commit={message="fix stuff"}}')
eq(head and head.short, "abcdef1", "short sha")
eq(head and head.message, "fix stuff", "first line of commit message")
eq(U.parseCommit('{sha="abc"}'), nil, "short sha rejected")
eq(U.parseCommit("{}"), nil, "missing sha rejected")
U.setGet(function(url)
    if url:find("/commits/main", 1, true) then
        return '{sha="1234567890abcdef", commit={message="dev build"}}'
    end
end)
local devHead, devErr = U.devHead("main")
eq(devHead and devHead.sha, "1234567890abcdef", "devHead returns sha")
eq(devHead and devHead.message, "dev build", "devHead returns message")
eq(devErr, nil, "devHead has no error")

-- install: success replaces plugin and removes backup
local base = os.tmpname()
os.remove(base)
os.execute("mkdir -p '" .. base .. "/plugin'")
local function write(path, text)
    local f = assert(io.open(path, "wb")); f:write(text); f:close()
end
write(base .. "/plugin/old.lua", "return 1")
write(base .. "/plugin/_meta.lua", "return {version='0.1.0'}")

local files = { "_meta.lua", "main.lua", "translate_update.lua" }
U.setGet(function(url)
    if url:find("main.lua", 1, true) then return "return 1" end
    if url:find("_meta.lua", 1, true) then return "return {version='0.4.2'}" end
    return "return 2"
end)
local okInstall, errInstall = U.install("v0.4.2", files, base .. "/plugin")
if not okInstall then print("install error:", tostring(errInstall)) end
eq(okInstall, true, "install succeeds")
ok(errInstall == nil, "install has no error")
ok(io.open(base .. "/plugin/main.lua", "r") ~= nil, "main.lua installed")
ok(io.open(base .. "/plugin/old.lua", "r") == nil, "old file removed")
ok(io.open(base .. "/plugin.bak/old.lua", "r") ~= nil, "backup kept for rollback")

-- install: invalid lua aborts and keeps the old plugin
write(base .. "/plugin/keep.lua", "return 'keep'")
U.setGet(function(url)
    if url:find("main.lua", 1, true) then return "this is not lua !!!" end
    return "return 1"
end)
local okBad, errBad = U.install("v0.4.3", files, base .. "/plugin")
eq(okBad, nil, "invalid lua rejected")
ok(type(errBad) == "string" and errBad ~= "", "invalid lua reports error")
ok(io.open(base .. "/plugin/keep.lua", "r") ~= nil, "old plugin untouched")

os.execute("rm -rf '" .. base .. "'")
U.setGet(nil)
U.setJson(nil)

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

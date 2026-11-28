-- Tests for config.lua and convert.lua (no KOReader required).
-- Run: luajit tests/test_modules.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

local Cfg = require("translate_config")
local Conv = require("translate_convert")
local Cache = require("translate_cache")
local Fs = require("translate_fsutil")
local Chapter = require("translate_chapter")

local passed, failed = 0, 0
local function eq(got, want, name)
    if got == want then
        passed = passed + 1
    else
        failed = failed + 1
        print(("FAIL: %s\n  got  %s\n  want %s"):format(name, tostring(got), tostring(want)))
    end
end
local function ok(cond, name)
    if cond then passed = passed + 1 else failed = failed + 1; print("FAIL: " .. name) end
end

-- config ------------------------------------------------------------------
eq(Cfg.targetLang({ lang = "zh-Hant", s2t = 1 }), "zh-Hant", "targetLang from lang")
eq(Cfg.targetLang({ lang = "", s2t = 1 }), "zh-Hant", "targetLang legacy s2t=1")
eq(Cfg.targetLang({ lang = "", s2t = 2 }), "zh-Hans", "targetLang legacy s2t=2")
eq(Cfg.targetLang({ lang = "", s2t = 0 }), "", "targetLang none")

local a = Cfg.stampOf({ lang = "zh-Hant", s2t = 1, quotes = 1, halfwidth = 1, clean = 1 })
local b = Cfg.stampOf({ lang = "zh-Hant", s2t = 1, quotes = 1, halfwidth = 1, clean = 1 })
eq(a, b, "stamp is deterministic")
local c = Cfg.stampOf({ lang = "zh-Hant", s2t = 1, quotes = 1, halfwidth = 1, clean = 0 })
ok(a ~= c, "stamp changes with clean")
local d = Cfg.stampOf({ lang = "en", s2t = 0, quotes = 1, halfwidth = 1, clean = 1 })
ok(a ~= d, "stamp changes with language")

-- round-trip through a temp file ------------------------------------------
local tmp = os.tmpname()
os.remove(tmp)
local saved = Cfg.CONFIG
Cfg.CONFIG = tmp
ok(Cfg.write({ auto = 1, s2t = 2, lang = "zh-Hans", force_online = 1, clean = 0,
               quotes = 1, halfwidth = 0, keep_orig = 1, bidir = 0, debug = 0 }), "write ok")
local back = Cfg.read()
Cfg.CONFIG = saved
os.remove(tmp)
eq(back.lang, "zh-Hans", "read lang")
eq(back.s2t, 2, "read s2t as number")
eq(back.force_online, 1, "read flag")
eq(back.bidir, 0, "read bidir")
eq(back.keep_orig, 1, "read keep_orig")

-- cache --------------------------------------------------------------------
local dir = "/tmp/s2t-cache-test"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)
eq(Cache.trCacheFile(dir, "en"), dir .. "/book.tr-en.jsonl", "trCacheFile name")
local book, stamp = Cache.trPaths(dir, "en")
eq(book, dir .. "/book.tr-en", "trPaths book")
eq(stamp, dir .. "/book.tr-en.stamp", "trPaths stamp")

eq(Cache.appliedLang(dir), "", "appliedLang empty")
Cache.setAppliedLang(dir, "zh-Hant")
eq(Cache.appliedLang(dir), "zh-Hant", "appliedLang round-trip")
Cache.setAppliedLang(dir, nil)
eq(Cache.appliedLang(dir), "", "appliedLang cleared")

for _, name in ipairs({ "book.tr-en.stamp", "book.tr-zh-Hant.stamp", "tr-ja.jsonl" }) do
    local f = io.open(dir .. "/" .. name, "w"); f:write("x"); f:close()
end
local langs = Cache.listLanguages(dir, "epub")
eq(#langs, 2, "listLanguages epub count")
eq(langs[1], "en", "listLanguages sorted first")
eq(langs[2], "zh-Hant", "listLanguages sorted second")
local chap = Cache.listLanguages(dir, "dir")
eq(#chap, 1, "listLanguages dir count")
eq(chap[1], "ja", "listLanguages dir entry")
os.execute("rm -rf " .. dir)

-- fsutil -------------------------------------------------------------------
local dir2 = "/tmp/s2t-fs-test"
os.execute("rm -rf " .. dir2 .. " && mkdir -p " .. dir2)
Fs.writeMarker(dir2 .. "/m", 12345, 67)
local st, mx = Fs.readMarker(dir2 .. "/m")
eq(st, 12345, "marker stamp round-trip")
eq(mx, 67, "marker maxidx round-trip")
eq(Fs.readMarker(dir2 .. "/missing"), nil, "missing marker returns nil")

Fs.writeNum(dir2 .. "/n", 987)
eq(Fs.readNum(dir2 .. "/n"), 987, "number round-trip")
eq(Fs.readNum(dir2 .. "/missing"), nil, "missing number returns nil")

local srcf = dir2 .. "/a.txt"
local fh = io.open(srcf, "w"); fh:write("hello"); fh:close()
ok(Fs.copy(srcf, dir2 .. "/b.txt"), "copy returns true")
local rd = io.open(dir2 .. "/b.txt"); eq(rd:read("*a"), "hello", "copy content"); rd:close()
eq(Fs.copy(dir2 .. "/nope", dir2 .. "/x"), false, "copy missing returns false")

local listed = Fs.listDir(dir2)
ok(#listed >= 3, "listDir sees files")
os.execute("rm -rf " .. dir2)

-- chapter ------------------------------------------------------------------
local cdir = "/tmp/s2t-chapter-test"
os.execute("rm -rf " .. cdir .. " && mkdir -p " .. cdir)
local function writeFile(name, text)
    local f = io.open(cdir .. "/" .. name, "w"); f:write(text); f:close()
end
eq(Chapter.isChapterDir(cdir), false, "empty dir is not a chapter dir")
writeFile("1.html", "<p>第一章 測試內容</p>")
writeFile("2.html", "<p>第二章 測試內容</p>")
eq(Chapter.isChapterDir(cdir), true, "chapter dir detected")
eq(Chapter.sample(cdir) ~= nil, true, "sample reads first chapter")

local fakeCtx = { stampOf = function(_, cfg) return cfg and cfg._stamp or 1 end }
eq(Chapter.needsWork(fakeCtx, cdir, { _stamp = 1 }), true, "needs work without marker")
Fs.writeMarker(cdir .. "/.applied_mode", 1, 2)
eq(Chapter.needsWork(fakeCtx, cdir, { _stamp = 1 }), false, "no work when marker covers all")
writeFile("3.html", "<p>第三章</p>")
eq(Chapter.needsWork(fakeCtx, cdir, { _stamp = 1 }), true, "new chapter needs work")
eq(Chapter.needsWork(fakeCtx, cdir, { _stamp = 2 }), true, "changed stamp needs work")

-- 月讀改寫同一章（檔名不變、mtime 變新）也要重做
os.execute("sleep 1")
writeFile("2.html", "<p>第二章 更新後的內容</p>")
eq(Chapter.needsWork(fakeCtx, cdir, { _stamp = 1 }), true, "rewritten chapter needs work")

-- 舊格式標記（沒有 v2 前綴）要觸發一次完整重做
local fm = io.open(cdir .. "/.applied_mode", "w"); fm:write("111:2"); fm:close()
eq(Chapter.needsWork(fakeCtx, cdir, { _stamp = 111 }), true, "v1 marker forces refresh")

Filename = nil
local f2 = io.open(cdir .. "/1.html.orig", "w"); f2:write("<p>orig</p>"); f2:close()
eq(Chapter.restore(cdir), 1, "restore counts chapters")
local rf = io.open(cdir .. "/1.html"); eq(rf:read("*a"), "<p>orig</p>", "restore copied orig"); rf:close()
os.execute("rm -rf " .. cdir)

-- convert: typography ------------------------------------------------------
local html = '<p style="font-family:x">A</p><font color="red">B</font><p> </p><br><br>x&nbsp;y'
local cleaned = Conv.clean(html)
eq(cleaned:find("style=", 1, true), nil, "clean drops style")
eq(cleaned:find("<font", 1, true), nil, "clean drops font")
eq(cleaned:find("<p> </p>", 1, true), nil, "clean drops empty paragraph")
ok(cleaned:find("x y", 1, true) ~= nil, "clean turns nbsp into space")
ok(cleaned:find("</p><p>", 1, true) ~= nil, "clean turns double br into paragraphs")

-- convert: <br> runs collapse into one paragraph break ---------------------
eq(Conv.clean("a<br><br>b"), "a</p><p>b", "two br collapse")
eq(Conv.clean("a<br/><br/><br/>b"), "a</p><p>b", "three br collapse")
eq(Conv.clean("a<br><br><br><br>b"), "a</p><p>b", "four br collapse")
eq(Conv.clean("a<br>b"), "a<br>b", "single br is kept")

-- convert: quotes ----------------------------------------------------------
local q = Conv.quotes("<p>“你好”</p>", 1)
ok(q:find("「你好」", 1, true) ~= nil, "quotes to traditional")
local q2 = Conv.quotes("<p>「你好」</p>", 2)
ok(q2:find("“你好”", 1, true) ~= nil, "quotes to simplified")

-- convert: half-width punctuation only beside CJK --------------------------
local h = Conv.halfwidth("<p>你好,世界</p>")
ok(h:find("你好，世界", 1, true) ~= nil, "halfwidth converts next to CJK")
local h2 = Conv.halfwidth("<p>3.14 and 1,000</p>")
ok(h2:find("3.14", 1, true) ~= nil and h2:find("1,000", 1, true) ~= nil,
    "halfwidth leaves numbers alone")

-- convert: script detection without the dictionary -------------------------
local sc, tc = Conv.scriptCounts("測試")
ok(sc == nil or (sc == 0 and tc == 0), "scriptCounts works without dictionary")
eq(Conv.matchesScript("short", 1), false, "matchesScript rejects short text")
eq(Conv.matchesScript(string.rep("測試", 80), 1), false, "matchesScript false without dictionary")

-- convert: chars splits UTF-8 correctly ------------------------------------
eq(#Conv.chars("測試"), 2, "chars splits CJK")
eq(#Conv.chars("abc"), 3, "chars splits ASCII")
eq(#Conv.chars("😀"), 1, "chars handles astral plane")

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

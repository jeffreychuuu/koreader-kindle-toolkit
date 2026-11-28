-- Tests for plugins/translate.koplugin/translate.lua
-- Run: luajit tests/test_translate.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path
local Trans = require("translate_edge")

local passed, failed = 0, 0

local function ok(cond, name)
    if cond then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: " .. name)
    end
end

local function eq(got, want, name)
    if got == want then
        passed = passed + 1
    else
        failed = failed + 1
        print(("FAIL: %s\n  got  %s\n  want %s"):format(name, tostring(got), tostring(want)))
    end
end

-- language mapping -------------------------------------------------------
eq(Trans.languageCode("zh"), "zh-Hans", "languageCode zh")
eq(Trans.languageCode("zh_TW"), "zh-Hant", "languageCode zh_TW")
eq(Trans.languageCode("zh-Hant"), "zh-Hant", "languageCode zh-Hant")
eq(Trans.languageCode("ja"), "ja", "languageCode ja")
eq(Trans.languageCode(""), nil, "languageCode empty")
eq(Trans.languageCode(nil), nil, "languageCode nil")

ok(Trans.isScriptTarget("zh-Hant"), "isScriptTarget Hant")
ok(Trans.isScriptTarget("zh-Hans"), "isScriptTarget Hans")
ok(not Trans.isScriptTarget("ja"), "isScriptTarget ja false")
ok(not Trans.isScriptTarget(""), "isScriptTarget empty false")

-- language decision ------------------------------------------------------
ok(Trans.isChineseLang("zh"), "chineseLang zh")
ok(Trans.isChineseLang("zh-Hant-hk"), "chineseLang zh-Hant-hk")
ok(Trans.isChineseLang("zh-TW"), "chineseLang zh-TW")
ok(not Trans.isChineseLang("en"), "chineseLang en")
ok(not Trans.isChineseLang("ja-JP"), "chineseLang ja-JP")
ok(not Trans.isChineseLang(nil), "chineseLang nil")
ok(not Trans.isChineseLang(""), "chineseLang empty")

eq(Trans.shouldTranslate("", true), false, "no target = no work")
eq(Trans.shouldTranslate("zh-Hant", true), false, "chinese book to chinese = offline")
eq(Trans.shouldTranslate("zh-Hant", false), true, "english book to chinese = edge")
eq(Trans.shouldTranslate("en", true), true, "chinese book to english = edge")
eq(Trans.shouldTranslate("ja", true), true, "chinese book to japanese = edge")

eq(Trans.scriptFromLang("zh-Hant-hk"), "Hant", "script zh-Hant-hk")
eq(Trans.scriptFromLang("zh-TW"), "Hant", "script zh-TW")
eq(Trans.scriptFromLang("zh-Hans"), "Hans", "script zh-Hans")
eq(Trans.scriptFromLang("zh-CN"), "Hans", "script zh-CN")
eq(Trans.scriptFromLang("zh"), nil, "script bare zh unknown")
eq(Trans.scriptFromLang("en"), nil, "script en unknown")
eq(Trans.scriptFromLang(nil), nil, "script nil")

eq(Trans.targetScript("zh-Hant"), "Hant", "targetScript hant")
eq(Trans.targetScript("zh-Hans"), "Hans", "targetScript hans")
eq(Trans.targetScript("ja"), nil, "targetScript ja nil")

-- html text nodes --------------------------------------------------------
local html = [[
<html><head><title>Do not translate</title><style>p{color:red}</style></head>
<body>
  <p class="a">Hello world.</p>
  <p>Hello world.</p>
  <script>var x = "nope";</script>
  <!-- a comment -->
  <div><span>Second line</span></div>
  <p> </p>
</body></html>]]

local texts = Trans.texts(html)
eq(#texts, 2, "texts counts deduped nodes")
eq(texts[1], "Hello world.", "texts first")
eq(texts[2], "Second line", "texts second")

local out, n = Trans.rewrite(html, {
    ["Hello world."] = "你好世界。",
    ["Second line"] = "第二行",
})
eq(n, 3, "rewrite replaced all occurrences")
ok(out:find("你好世界。", 1, true) ~= nil, "rewrite inserted chinese")
ok(out:find("第二行", 1, true) ~= nil, "rewrite second node")
ok(out:find("Do not translate", 1, true) ~= nil, "rewrite left head untouched")
ok(out:find('var x = "nope"', 1, true) ~= nil, "rewrite left script untouched")
ok(out:find('<p class="a">', 1, true) ~= nil, "rewrite kept markup")
ok(out:find("a comment", 1, true) ~= nil, "rewrite kept comment")
ok(out:find("Hello world.", 1, true) == nil, "rewrite removed original")

-- escaping ---------------------------------------------------------------
local esc = Trans.rewrite("<p>a &amp; b</p>", { ["a & b"] = 'x < y "z"' })
ok(esc:find("x &lt; y &quot;z&quot;", 1, true) ~= nil, "rewrite escapes translation")

-- entities: numeric references must decode without the utf8 library --------
eq(Trans.decode("caf&#233;"), "café", "decode decimal entity")
eq(Trans.decode("&#x4F60;&#x597D;"), "你好", "decode hex entity")
eq(Trans.decode("a &amp; b &lt;c&gt;"), "a & b <c>", "decode named entities")
eq(Trans.decode("&#128512;"), "\240\159\152\128", "decode emoji codepoint")
eq(Trans.decode("&#999999999;"), "&#999999999;", "keep out-of-range entity")

eq(Trans.sameLanguage("en", "en-US"), true, "sameLanguage en/en-US")
eq(Trans.sameLanguage("en", "en"), true, "sameLanguage en/en")
eq(Trans.sameLanguage("zh-Hant", "zh-TW"), true, "sameLanguage zh-Hant/zh-TW")
eq(Trans.sameLanguage("zh-Hant", "zh-CN"), false, "sameLanguage zh-Hant/zh-CN")
eq(Trans.sameLanguage("ja", "en"), false, "sameLanguage ja/en")
eq(Trans.sameLanguage("", "en"), false, "sameLanguage empty target")
eq(Trans.sameLanguage("en", nil), false, "sameLanguage nil source")

-- batching ---------------------------------------------------------------
local many = {}
for i = 1, 95 do many[i] = ("t%03d"):format(i) end
local batches = Trans.batches(many)
eq(#batches, 3, "batches count for 95 items")
eq(#batches[1], Trans.BATCH, "batches first full")
eq(#batches[3], 95 - 2 * Trans.BATCH, "batches last partial")

local long = { string.rep("x", 3000), string.rep("y", 3000) }
eq(#Trans.batches(long), 2, "batches split on MAX_CHARS")

-- http stub + translation flow -------------------------------------------
-- the stub speaks Lua table literals so the test needs no JSON library
Trans.setJson(function(s) return assert(load("return " .. s))() end)

local calls = 0
Trans.setPost(function(url, body, cb)
    calls = calls + 1
    ok(url:find("to=ja", 1, true) ~= nil, "url carries target")
    ok(url:find("from=en", 1, true) ~= nil, "url carries source")
    local items = {}
    for text in body:gmatch('"(.-)"') do
        items[#items + 1] = '{translations={{text="JA-' .. text .. '"}}}'
    end
    cb('{' .. table.concat(items, ",") .. "}")
end)

local got
Trans.translateList({ "one", "two" }, "ja", "en", function(map, err)
    got = map or { err = err }
end)
eq(got and got["one"], "JA-one", "translateList maps first")
eq(got and got["two"], "JA-two", "translateList maps second")
eq(calls, 1, "translateList single batch")

-- retry on garbage response ----------------------------------------------
local attempt = 0
Trans.setPost(function(_url, _body, cb)
    attempt = attempt + 1
    if attempt < 3 then return cb('{nope=true}') end
    cb('{{translations={{text="OK"}}}}')
end)
local got2
Trans.translateList({ "solo" }, "ja", "en", function(map, err) got2 = map or { err = err } end)
eq(got2 and got2["solo"], "OK", "translateList retries then succeeds")
eq(attempt, 3, "translateList retried 3 times")

-- give up: failed segments are reported, not fatal ------------------------
Trans.setPost(function(_url, _body, cb) cb(nil, "boom") end)
local got3, err3, failed3
Trans.translateList({ "solo" }, "ja", "en", function(map, err, failed)
    got3, err3, failed3 = map, err, failed
end)
ok(type(got3) == "table", "translateList returns a map when everything fails")
eq(next(got3), nil, "translateList map is empty")
eq(err3, nil, "translateList has no fatal error")
eq(#failed3, 1, "translateList reports failed segments")
eq(failed3[1].err, "boom", "translateList keeps the reason")

Trans.setPost(nil) -- restore default

-- bisect: a bad batch is retried in halves ----------------------------------
local attempts = 0
Trans.setPost(function(_url, body, cb)
    attempts = attempts + 1
    -- 第一次整批失敗，之後逐個成功
    if attempts == 1 then return cb('{bad=true}') end
    local items = {}
    for text in body:gmatch('"(.-)"') do
        items[#items + 1] = '{translations={{text="B-' .. text .. '"}}}'
    end
    cb('{' .. table.concat(items, ",") .. "}")
end)
local half
Trans.translateList({ "x", "y" }, "ja", "en", function(map) half = map end)
eq(half and half["x"], "B-x", "bisect recovers first half")
eq(half and half["y"], "B-y", "bisect recovers second half")

-- sync variant -----------------------------------------------------------
Trans.setPostSync(function(url, body)
    local items = {}
    for text in body:gmatch('"(.-)"') do
        items[#items + 1] = '{translations={{text="S-' .. text .. '"}}}'
    end
    return '{' .. table.concat(items, ",") .. "}"
end)
local smap = Trans.translateListSync({ "a", "b" }, "zh-Hant", "en")
eq(smap and smap["a"], "S-a", "sync maps first")
eq(smap and smap["b"], "S-b", "sync maps second")

Trans.setPostSync(function() return nil, "down" end)
local smap2, serr2, sfailed = Trans.translateListSync({ "a" }, "zh-Hant", "en")
ok(type(smap2) == "table", "sync returns a map when everything fails")
eq(next(smap2), nil, "sync map is empty")
eq(serr2, nil, "sync has no fatal error")
eq(#sfailed, 1, "sync reports failed segments")
eq(sfailed[1].err, "down", "sync keeps the reason")
Trans.setPostSync(nil)
Trans.setJson(nil)

-- cache ------------------------------------------------------------------
local tmp = os.tmpname()
os.remove(tmp)
local map = { ["line one"] = "第一行", ["two\nlines"] = "兩\n行" }
eq(Trans.cacheAppend(tmp, map, { "line one", "two\nlines" }), 2, "cacheAppend count")
local loaded = Trans.cacheLoad(tmp)
eq(loaded["line one"], "第一行", "cacheLoad plain")
eq(loaded["two\nlines"], "兩\n行", "cacheLoad keeps newlines")
eq(Trans.cacheAppend(tmp, { ["x"] = "y" }, { "missing" }), 0, "cacheAppend skips missing")
os.remove(tmp)

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

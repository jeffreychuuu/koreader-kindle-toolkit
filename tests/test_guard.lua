-- Tests for translate_guard.lua
-- Run: luajit tests/test_guard.lua

package.path = "plugins/translate.koplugin/?.lua;" .. package.path

local G = require("translate_guard")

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

G.reset()

-- consume once
G.suppress("/books/a.epub", 100)
eq(G.consume("/books/a.epub", 101), true, "suppressed key consumed")
eq(G.consume("/books/a.epub", 102), false, "only consumed once")

-- unrelated key
G.suppress("/books/a.epub", 100)
eq(G.consume("/books/b.epub", 101), false, "other key unaffected")

-- expiry
G.suppress("/books/a.epub", 100)
eq(G.consume("/books/a.epub", 100 + G.WINDOW + 1), false, "expired suppression ignored")
eq(G.consume("/books/a.epub", 200), false, "expired entry removed")

-- dirOf
eq(G.dirOf("/a/b/c.html"), "/a/b", "dirOf file")
eq(G.dirOf("/a/b"), "/a", "dirOf strips last segment")
eq(G.dirOf("c.html"), nil, "dirOf plain name")

-- reset
G.suppress("/books/a.epub", 100)
G.reset()
eq(G.consume("/books/a.epub", 101), false, "reset clears entries")

print(("passed %d, failed %d"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)

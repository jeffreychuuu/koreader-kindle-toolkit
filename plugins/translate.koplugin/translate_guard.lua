--[[--
One-shot "do not auto-translate this book on the next reload" guard.

Restoring the original, clearing a cache, changing the target language or
re-typesetting all reload the document. Auto translation only runs on book open
or chapter switch, so those reloads must not immediately translate the book
again. A suppression is consumed by the first matching autoPrepare and expires
after a short window in case no reload happens.
]]--

local Guard = {}

Guard.WINDOW = 120

local entries = {}

function Guard.suppress(path, now)
    if type(path) ~= "string" or path == "" then return end
    entries[path] = now or os.time()
end

function Guard.consume(path, now)
    if type(path) ~= "string" then return false end
    local at = entries[path]
    if not at then return false end
    entries[path] = nil
    return ((now or os.time()) - at) <= Guard.WINDOW
end

function Guard.reset()
    for key in pairs(entries) do entries[key] = nil end
end

function Guard.dirOf(path)
    if type(path) ~= "string" then return nil end
    return path:match("^(.*)/[^/]+$")
end

return Guard
